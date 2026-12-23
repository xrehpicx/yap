import XCTest
@testable import YapCore

/// People & Voices on the iPhone: Quick Sort's rules, naming a voice across meetings and taking it
/// back, what may teach a voiceprint, Sync History, and what Privacy Lock leaves of all of it.
final class YapPeopleVoicesTests: XCTestCase {
    private var folder: URL!
    private var store: YapSharedStore!
    private var defaults: UserDefaults!
    private var suite = ""
    private var isLocked = false
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-people-\(UUID().uuidString)", isDirectory: true)
        suite = "yap.people.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = YapSharedStore(
            customContainerURL: folder.appendingPathComponent("shared", isDirectory: true), customDefaults: defaults, enableDarwinNotifications: false
        )
        isLocked = false
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func library(optedIn: Bool = true) throws -> YapPeopleLibrary {
        let library = YapPeopleLibrary(
            store: store, voiceprints: YapVoiceprintStore(directory: folder.appendingPathComponent("voices")),
            memory: YapPeopleStore(directory: folder.appendingPathComponent("people")), isLocked: { self.isLocked }
        )
        if optedIn { try library.setRemembersVoices(true) }
        return library
    }

    private func axis(_ i: Int, leaning j: Int = 0, by amount: Float = 0) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[j] = amount
        vector[i] = 1
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return vector.map { $0 / length }
    }

    /// A saved meeting. Each speaker says `words` words in two turns, and is heard when they have a voice.
    @discardableResult
    private func meeting(
        _ title: String, day: Double, _ speakers: [(label: String, words: Int, voice: [Float]?)], into library: YapPeopleLibrary? = nil,
        engine: YapSpeakerEngine = .neural
    ) throws -> UUID {
        let start = now.addingTimeInterval(-day * 86_400)
        let session = YapMeetingSession(title: title, startedAt: start, endedAt: start.addingTimeInterval(600), isActive: false)
        var turns = store.loadTurns()
        var heard: [YapHeardVoice] = []
        for (n, speaker) in speakers.enumerated() {
            let ids = [UUID(), UUID()]
            for (k, id) in ids.enumerated() {
                let count = k == 0 ? speaker.words - speaker.words / 3 : speaker.words / 3
                turns.append(YapTranscriptTurn(
                    id: id, speaker: speaker.label, text: Array(repeating: "secret", count: count).joined(separator: " "),
                    timestamp: start.addingTimeInterval(Double(n * 60 + k * 30)), source: .meeting, sessionId: session.id
                ))
            }
            if let voice = speaker.voice {
                heard.append(YapHeardVoice(
                    conversationID: session.id, turnIDs: ids, engine: engine, vector: voice, speechSeconds: Double(speaker.words) / 2.5, heardAt: start
                ))
            }
        }
        store.saveMeetings(store.loadMeetings() + [session])
        store.saveTurns(turns)
        try library?.remember(heard, now: now)
        return session.id
    }

    private func names(_ meeting: UUID) -> [String] {
        store.loadTurns().filter { $0.sessionId == meeting }.map(\.speaker)
    }

    private func voice(
        _ id: String, _ conversation: String, _ seconds: Double, _ vector: [Float]? = nil, skips: Int = 0, notAPerson: Bool = false, score: Double? = nil
    ) -> YapUnsortedVoice {
        YapUnsortedVoice(
            id: id, conversationID: conversation, heardAt: now, speechSeconds: seconds, turnCount: 2, vector: vector,
            space: vector == nil ? nil : "a", candidates: score.map { [YapVoiceCandidate(personID: "m", name: "Maya", score: $0)] } ?? [],
            skips: skips, isNotAPerson: notAPerson
        )
    }

    // MARK: Rules

    func testCardsGroupAcrossConversationsAndNeverWithinOne() {
        let cards = YapQuickSort.cards([
            voice("a1", "a", 20, axis(1)), voice("b1", "b", 9, axis(1, leaning: 2, by: 0.3)), voice("c1", "c", 8, axis(1, leaning: 3, by: 0.3)),
            voice("a2", "a", 7, axis(1)), voice("d1", "d", 9, axis(5)),
        ])
        XCTAssertEqual(cards.map { $0.voices.map(\.id) }, [["a1", "b1", "c1"], ["d1"], ["a2"]])
        XCTAssertEqual(cards[0].extent, "6 turns in 3 conversations")
    }

    func testSixSecondsTwoSkipsAndNotAPerson() {
        XCTAssertEqual(YapQuickSort.cards([
            voice("short", "a", 5.99), voice("just", "a", 6), voice("tv", "a", 60, notAPerson: true), voice("parked", "a", 60, skips: 2),
            voice("once", "a", 60, skips: 1),
        ]).map(\.id), ["just", "once"])
    }

    func testBiggestFirstThenTheSurestInEights() {
        let voices = (0..<7).map { voice("u\($0)", "u", 10 + Double($0)) }
            + [voice("low", "g", 500, score: 0.6), voice("high", "g", 7, score: 0.85)]
        let cards = YapQuickSort.cards(voices)
        XCTAssertEqual(cards.map(\.id), ["u6", "u5", "u4", "u3", "u2", "u1", "u0", "high", "low"])
        XCTAssertEqual(YapQuickSort.batch(cards).count, 8)
        XCTAssertEqual(YapQuickSort.bannerTitle(cards: 12), "12 unnamed voices · about 48 sec")
        XCTAssertEqual(cards[7].suggestion?.percent, 98)
    }

    func testRemindersKeepTheirDistance() {
        func shows(_ state: YapSortReminderState, _ sortable: Int, _ turns: Int = 0, recording: Bool = false, day: Double = 0) -> Bool {
            YapSortReminder.shouldShow(
                state, sortable: sortable, unnamedTurns: turns, isRecording: recording, isLocked: false, now: now.addingTimeInterval(day * 86_400)
            )
        }
        var state = YapSortReminderState()
        XCTAssertFalse(shows(state, 7, 39))
        XCTAssertTrue(shows(state, 8))
        XCTAssertTrue(shows(state, 2, 40))
        XCTAssertFalse(shows(state, 8, recording: true))
        XCTAssertFalse(shows(YapSortReminder.shown(state, now: now), 8, day: 0.9))
        for quiet in [3.0, 7, 30] {
            state = YapSortReminder.dismissed(state, now: now)
            XCTAssertFalse(shows(state, 8, day: quiet - 0.1))
            XCTAssertTrue(shows(state, 8, day: quiet + 0.1))
        }
        XCTAssertFalse(shows(YapSortReminder.dismissed(state, now: now), 8, day: 400))
        XCTAssertFalse(shows(YapSortReminder.setOff(YapSortReminderState(), true), 8))
        XCTAssertEqual(YapSortReminder.meetingLine(newVoices: 3), "3 new voices in this meeting · name them")
    }

    // MARK: Sorting

    func testOneAnswerNamesTwoMeetingsAndUndoIsExact() throws {
        let library = try library()
        let one = try meeting("Budget", day: 2, [("Speaker 1", 60, axis(1)), ("You", 30, nil)], into: library)
        let two = try meeting("Launch", day: 1, [("Speaker 1", 40, axis(1, leaning: 2, by: 0.3))], into: library)
        let before = store.loadTurns()
        let contents = library.contents(now: now)
        XCTAssertEqual(contents.cards.count, 1)
        let card = try XCTUnwrap(contents.cards.first)
        XCTAssertEqual(card.conversationCount, 2)
        XCTAssertEqual(contents.recentUnnamedTurns, 4)
        XCTAssertEqual(contents.details(of: card).map(\.conversationTitle), ["Budget", "Launch"])

        // Only the first was listened to, so only the first teaches.
        let receipt = try library.name(card, " maya ", heard: [card.voices[0].id], now: now)
        XCTAssertEqual(names(one), ["maya", "maya", "You", "You"])
        XCTAssertEqual(names(two), ["maya", "maya"])
        let maya = try XCTUnwrap(library.contents(now: now).people.first)
        XCTAssertEqual(maya.strength, .learning)
        XCTAssertEqual(maya.conversations.map(\.id), [two, one])
        XCTAssertEqual(library.voiceprints.profiles(privacyLockEnabled: false).map(\.sampleCount), [1])

        try library.undo(receipt, now: now)
        XCTAssertEqual(store.loadTurns(), before)
        XCTAssertTrue(library.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
        XCTAssertEqual(library.contents(now: now).cards.count, 1)
    }

    func testAWholeBatchIsTakenBackToTheLastBit() throws {
        let library = try library()
        // Maya was learned in a meeting that is gone by now.
        let old = try meeting("Old", day: 9, [("Speaker 1", 60, axis(1))], into: library)
        let first = library.contents(now: now).cards[0]
        _ = try library.name(first, "Maya", heard: [first.id], now: now)
        try library.forget(meeting: old)
        let known = try XCTUnwrap(library.voiceprints.profiles(privacyLockEnabled: false).first)

        try meeting("A", day: 2, [("Speaker 1", 60, axis(1, leaning: 2, by: 1.1))], into: library)
        try meeting("B", day: 1, [("Speaker 1", 50, axis(1, leaning: 3, by: 1.1))], into: library)
        let cards = library.contents(now: now).cards
        XCTAssertEqual(cards.count, 2)
        let receipts = try cards.map { try library.name($0, "Maya", heard: [$0.id], now: now) }
        XCTAssertEqual(library.voiceprints.profiles(privacyLockEnabled: false).first?.sampleCount, 3)
        for receipt in receipts.reversed() { try library.undo(receipt, now: now) }
        let back = try XCTUnwrap(library.voiceprints.profiles(privacyLockEnabled: false).first)
        XCTAssertEqual(back.centroid, known.centroid)
        XCTAssertEqual(back.sampleCount, 1)
        XCTAssertEqual(library.contents(now: now).cards.count, 2)
    }

    func testNothingIsLearnedWithoutBeingAskedOrFromWhatWasNotHeard() throws {
        // Not opted in: sorted by what was said, one meeting at a time, and no voice is kept.
        let quiet = try library(optedIn: false)
        try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1)), ("Speaker 2", 14, axis(2))], into: quiet)
        XCTAssertTrue(try quiet.memory.load().voices.isEmpty)
        let contents = quiet.contents(now: now)
        XCTAssertEqual(contents.cards.count, 1, "fourteen words are under six seconds")
        _ = try quiet.name(contents.cards[0], "Maya", heard: [contents.cards[0].id], now: now)
        XCTAssertTrue(quiet.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
        XCTAssertEqual(quiet.contents(now: now).people.map(\.strength), [YapVoiceStrength.none])

        try quiet.setRemembersVoices(true)
        try meeting("Launch", day: 1, [("Speaker 1", 60, axis(4))], into: quiet)
        let card = quiet.contents(now: now).cards[0]
        _ = try quiet.name(card, "Ben", heard: [], now: now)
        XCTAssertTrue(quiet.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
        // Pitch and timbre are no voiceprint, and are not held against another meeting.
        try meeting("Sync", day: 1, [("Speaker 1", 60, [1, 2, 3])], into: quiet, engine: .acoustic)
        let coarse = quiet.contents(now: now).cards[0]
        XCTAssertNil(coarse.voices[0].vector)
        _ = try quiet.name(coarse, "Cy", heard: [coarse.id], now: now)
        XCTAssertTrue(quiet.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
    }

    func testMeNeedsTheUsersOwnRecordingFirst() throws {
        let library = try library()
        let one = try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1))], into: library)
        let receipt = try library.name(library.contents(now: now).cards[0], "me", heard: [YapPeopleLibrary.voiceID(one, "Speaker 1")], now: now)
        XCTAssertEqual(names(one), ["You", "You"])
        XCTAssertTrue(library.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
        try library.undo(receipt, now: now)
        _ = try library.boost(axis(1), speechSeconds: 10, now: now)
        XCTAssertEqual(library.contents(now: now).you?.strength, .learning)
        XCTAssertEqual(library.contents(now: now).cards.first?.suggestion?.isSelf, true)
        _ = try library.name(library.contents(now: now).cards[0], "You", heard: [YapPeopleLibrary.voiceID(one, "Speaker 1")], now: now)
        XCTAssertEqual(library.voiceprints.profiles(privacyLockEnabled: false).map(\.sampleCount), [2])
    }

    func testNotAPersonAndTwiceNotSureAreGoneUntilTheyAreTakenBack() throws {
        let library = try library()
        try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1))], into: library)
        func card() -> YapVoiceGroup? { library.contents(now: now).cards.first }
        let gone = try library.markNotAPerson(XCTUnwrap(card()), now: now)
        XCTAssertNil(card())
        try library.undo(gone, now: now)
        _ = try library.skip(XCTUnwrap(card()), now: now)
        XCTAssertEqual(card()?.skips, 1)
        let parked = try library.skip(XCTUnwrap(card()), now: now)
        XCTAssertNil(card())
        try library.undo(parked, now: now)
        XCTAssertEqual(card()?.skips, 1)
    }

    func testAnEmptyNameAndAStaleCardAreRefused() throws {
        let library = try library()
        let one = try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1))], into: library)
        let card = library.contents(now: now).cards[0]
        for name in ["", "  \n", "Speaker 4"] {
            XCTAssertThrowsError(try library.name(card, name, heard: [], now: now)) { XCTAssertEqual($0 as? YapPeopleError, .emptyName) }
        }
        store.renameSpeaker(inMeetingID: YapMeetingLibrary.localID(one), from: "Speaker 1", to: "Ben")
        XCTAssertThrowsError(try library.name(card, "Maya", heard: [], now: now)) { XCTAssertEqual($0 as? YapPeopleError, .changed) }
        XCTAssertEqual(names(one), ["Ben", "Ben"])
    }

    // MARK: Recognising

    func testAKnownVoiceIsNamedInTheNextMeetingAndTheRecordIsTrue() throws {
        let library = try library()
        try meeting("First", day: 5, [("Speaker 1", 60, axis(1))], into: library)
        let first = library.contents(now: now).cards[0]
        _ = try library.name(first, "Maya", heard: [first.id], now: now)
        let two = try meeting("Second", day: 4, [("Speaker 1", 60, axis(1, leaning: 2, by: 0.2)), ("Speaker 2", 60, axis(7))], into: library)
        XCTAssertEqual(names(two), ["Maya", "Maya", "Speaker 2", "Speaker 2"])
        // Two voices of one meeting that both sound like Maya: neither is.
        let three = try meeting("Third", day: 3, [("Speaker 1", 60, axis(1)), ("Speaker 2", 60, axis(1))], into: library)
        XCTAssertEqual(Set(names(three)), ["Speaker 1", "Speaker 2"])
        // A name the user gave while it was recorded is the name.
        let four = try meeting("Fourth", day: 2, [("Ben", 60, axis(1))], into: library)
        XCTAssertEqual(Set(names(four)), ["Ben"])

        XCTAssertNil(library.contents(now: now).people.first { $0.name == "Maya" }?.record.line)
        store.renameSpeaker(inMeetingID: YapMeetingLibrary.localID(two), from: "Maya", to: "Cleo")
        try library.noteNamed(meeting: two, from: "Maya", to: "Cleo", now: now)
        XCTAssertEqual(library.contents(now: now).people.first { $0.name == "Maya" }?.record, .init(answers: [false]))
    }

    func testMergeSplitAndForget() throws {
        let library = try library()
        let one = try meeting("One", day: 3, [("Speaker 1", 60, axis(1))], into: library)
        let two = try meeting("Two", day: 2, [("Speaker 1", 60, axis(2))], into: library)
        for card in library.contents(now: now).cards {
            _ = try library.name(card, card.voices[0].conversationID == one.uuidString ? "Maya" : "M.", heard: [card.id], now: now)
        }
        var people = library.contents(now: now).people
        try library.merge(XCTUnwrap(people.first { $0.name == "M." }), into: XCTUnwrap(people.first { $0.name == "Maya" }))
        people = library.contents(now: now).people
        XCTAssertEqual(people.map(\.name), ["Maya"])
        XCTAssertEqual(people[0].conversations.map(\.id), [two, one])
        XCTAssertEqual(library.voiceprints.profiles(privacyLockEnabled: false).map(\.sampleCount), [2])

        try library.split(people[0], conversations: [two], now: now)
        XCTAssertEqual(names(two), ["Speaker 1", "Speaker 1"])
        XCTAssertEqual(names(one), ["Maya", "Maya"])
        XCTAssertEqual(library.contents(now: now).cards.count, 1)

        try library.forget(XCTUnwrap(library.contents(now: now).people.first))
        XCTAssertTrue(library.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
        XCTAssertEqual(names(one), ["Maya", "Maya"])
        XCTAssertTrue(try library.memory.load().voices.allSatisfy { $0.taughtTo == nil })
    }

    func testClearingTheTimelineTakesTheVoicesWithIt() throws {
        let library = try library()
        try meeting("One", day: 3, [("Speaker 1", 60, axis(1)), ("Speaker 2", 50, axis(2))], into: library)
        let card = library.contents(now: now).cards[0]
        _ = try library.name(card, "Maya", heard: [card.id], now: now)
        try library.removeOrphans()
        XCTAssertEqual(try library.memory.load().voices.count, 2)
        store.clearTurns()
        try library.removeOrphans()
        XCTAssertEqual(try library.memory.load().voices.map { $0.taughtTo != nil }, [true])
    }

    func testOptingOutDeletesEveryVoiceAndTheFilesArePrivate() throws {
        let library = try library()
        try meeting("One", day: 3, [("Speaker 1", 60, axis(1))], into: library)
        let file = folder.appendingPathComponent("people/\(YapPeopleStore.fileName)")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("secret"))
        let reread = try YapPeopleStore(directory: folder.appendingPathComponent("people")).load()
        XCTAssertEqual(reread, try library.memory.load())
        XCTAssertEqual(reread.voices.first?.vector, axis(1))
        try library.setRemembersVoices(false)
        XCTAssertTrue(try library.memory.load().voices.isEmpty)
        try Data("not json".utf8).write(to: file)
        library.releaseMemory()
        XCTAssertThrowsError(try library.changeReminder { $0 })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "not json")
    }

    // MARK: Privacy Lock

    func testPrivacyLockLeavesNothingToSeeOrDo() throws {
        let library = try library()
        let one = try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1))], into: library)
        let card = library.contents(now: now).cards[0]
        let receipt = try library.skip(card, now: now)
        let turns = store.loadTurns(), memory = try library.memory.load()
        isLocked = true
        XCTAssertEqual(library.contents(now: now), YapPeopleContents())
        for attempt in [
            { _ = try library.name(card, "Maya", heard: [card.id]) }, { _ = try library.markNotAPerson(card) }, { _ = try library.skip(card) },
            { try library.undo(receipt) }, { _ = try library.boost(self.axis(3), speechSeconds: 10) },
        ] { XCTAssertThrowsError(try attempt()) { XCTAssertEqual($0 as? YapPeopleError, .locked) } }
        XCTAssertEqual(store.loadTurns(), turns)
        XCTAssertEqual(try library.memory.load(), memory)
        XCTAssertEqual(names(one), ["Speaker 1", "Speaker 1"])
        // None of it can end up in a log by being printed.
        isLocked = false
        let shown = library.contents(now: now)
        XCTAssertFalse("\(shown) \(shown.details.values) \(receipt)".contains("secret"))
    }

    // MARK: Sync History

    private func journal() -> YapSyncJournal {
        YapSyncJournal(
            directory: folder.appendingPathComponent("sync"), store: store,
            voiceprints: YapVoiceprintStore(directory: folder.appendingPathComponent("voices")), isLocked: { self.isLocked }
        )
    }

    private var snapshot: YapSyncSnapshot {
        let settings = store.loadSettings()
        return YapSyncSnapshot(
            history: store.loadHistory(), vocabulary: settings.vocabulary, snippets: settings.snippets, turns: store.loadTurns(),
            learned: store.loadLearnedCorrections()
        )
    }

    private func save(_ snapshot: YapSyncSnapshot) {
        var settings = store.loadSettings()
        settings.vocabulary = snapshot.vocabulary
        settings.snippets = snapshot.snippets
        XCTAssertTrue(store.saveSettings(settings))
        store.saveHistory(snapshot.history)
        store.saveTurns(snapshot.turns)
        store.saveLearnedCorrections(snapshot.learned)
    }

    @discardableResult
    private func sync(_ next: YapSyncSnapshot, _ journal: YapSyncJournal, trust: YapSyncTrust = .ownDevice, at date: Date? = nil) throws -> UUID? {
        let before = snapshot
        let id = try journal.record(
            YapSyncJournal.changes(from: before, to: next), deviceID: "mac", deviceName: "Raj’s Mac", deviceSymbol: "laptopcomputer", trust: trust,
            now: date ?? now
        )
        save(YapSyncJournal.allowed(next, over: before, from: trust))
        return id
    }

    private func entry(_ word: String, id: UUID = UUID(), at date: Date? = nil) -> YapVocabularyEntry {
        YapVocabularyEntry(id: id, spokenForm: "", replacement: word, updatedAt: date ?? now.addingTimeInterval(-5_000))
    }

    func testAnOwnDevicesSyncIsAppliedCountedAndTakenBackToWhatWasThere() throws {
        let kept = entry("Kubernetes"), changed = entry("Supabase")
        var base = YapSyncSnapshot(vocabulary: [kept, changed])
        save(base)
        base.vocabulary[1] = entry("Super base", id: changed.id, at: now)
        base.vocabulary.append(entry("Yap"))
        base.history = [YapDictationItem(rawText: "secret plan", formattedText: "Secret plan.", createdAt: now)]
        base.turns = [YapTranscriptTurn(speaker: "Maya", text: "secret turn", timestamp: now), YapTranscriptTurn(speaker: "Ben", text: "yes", timestamp: now.addingTimeInterval(5))]
        base.learned = [YapLearnedCorrection(heard: "cloud", intended: "Claude", updatedAt: now)]
        let journal = journal()
        let id = try XCTUnwrap(sync(base, journal))
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        XCTAssertEqual(receipt.countsLine, "1 transcript · 3 words · 1 moment")
        XCTAssertEqual(receipt.status, .added)
        XCTAssertEqual(Set(receipt.items.compactMap(\.title)), ["Super base", "Yap", "cloud → Claude"])
        // The words of a transcript are not in the journal.
        let file = folder.appendingPathComponent("sync/\(YapSyncJournal.fileName)")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).lowercased().contains("secret"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        let outcome = try journal.revert(id, items: Set(receipt.items.map(\.id)), now: now)
        XCTAssertTrue(outcome.edited.isEmpty)
        XCTAssertEqual(store.loadSettings().vocabulary.filter { !$0.isDeleted }.map(\.replacement), ["Kubernetes", "Supabase"])
        XCTAssertTrue(store.loadHistory().isEmpty)
        XCTAssertTrue(store.loadTurns().isEmpty)
        XCTAssertTrue(store.loadActiveLearnedCorrections().isEmpty)
        XCTAssertEqual(try journal.receipts(now: now).first?.status, .reverted)
        // The next sync sends the revert on, and does not bring any of it back.
        let state = store.loadSyncState()
        let again = YapSyncMerger.merge(
            local: snapshot,
            remote: YapSyncResponse(
                dictations: base.history.map(YapSyncDictation.init), vocabulary: base.vocabulary.map(YapSyncVocabularyEntry.init), snippets: [],
                ambientTurns: base.turns.map(YapSyncAmbientTurn.init), serverTime: 1, macName: "Mac"
            ),
            deletedDictationIds: Set(state.deletedDictationIds), deletedTurnIds: Set(state.deletedTurnIds ?? [])
        )
        XCTAssertEqual(again, snapshot)
        // A word can be brought back. A transcript is gone.
        let reverted = try XCTUnwrap(journal.receipts(now: now).first)
        XCTAssertEqual(Set(reverted.items.filter(\.canBeKept).map(\.kind)), [.word])
        try journal.keep(id, items: Set(reverted.items.map(\.id)), now: now)
        XCTAssertEqual(Set(store.loadSettings().vocabulary.filter { !$0.isDeleted }.map(\.replacement)), ["Kubernetes", "Super base", "Yap"])
    }

    func testAnEditMadeSinceIsAskedAboutFirst() throws {
        let word = entry("Supabase")
        save(YapSyncSnapshot(vocabulary: [word]))
        let journal = journal()
        let id = try XCTUnwrap(sync(YapSyncSnapshot(vocabulary: [entry("Super base", id: word.id, at: now)]), journal))
        save(YapSyncSnapshot(vocabulary: [entry("Superbase", id: word.id, at: now.addingTimeInterval(60))]))
        let item = "word-\(word.id.uuidString)"
        let outcome = try journal.revert(id, items: [item], now: now)
        XCTAssertEqual(outcome.edited, [item])
        XCTAssertEqual(store.loadSettings().vocabulary.map(\.replacement), ["Superbase"])
        XCTAssertEqual(try journal.receipts(now: now).first?.status, .added)
        XCTAssertEqual(try journal.revert(id, items: [item], overwritingEdits: true, now: now).done, [item])
        XCTAssertEqual(store.loadSettings().vocabulary.map(\.replacement), ["Supabase"])
        XCTAssertGreaterThan(store.loadSettings().vocabulary[0].updatedAt, now.addingTimeInterval(60))
    }

    func testThirtyDays() throws {
        let journal = journal()
        let id = try XCTUnwrap(sync(YapSyncSnapshot(vocabulary: [entry("Yap")]), journal))
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        let items = Set(receipt.items.map(\.id))
        XCTAssertTrue(journal.canRevert(receipt, now: now.addingTimeInterval(30 * 86_400)))
        let late = now.addingTimeInterval(30 * 86_400 + 1)
        XCTAssertThrowsError(try journal.revert(id, items: items, now: late)) { XCTAssertEqual($0 as? YapSyncJournalError, .expired) }
        XCTAssertTrue(try journal.receipts(now: late).isEmpty)
        try sync(YapSyncSnapshot(vocabulary: snapshot.vocabulary + [entry("New")]), journal, at: late)
        XCTAssertFalse(try String(contentsOf: folder.appendingPathComponent("sync/\(YapSyncJournal.fileName)"), encoding: .utf8).contains("Yap"))
    }

    func testSomebodyElsesDeviceAddsButChangesNothingUntilItIsAccepted() throws {
        let word = entry("Supabase"), gone = entry("Kubernetes")
        save(YapSyncSnapshot(vocabulary: [word, gone]))
        var theirs = snapshot
        theirs.vocabulary = [
            entry("Super base", id: word.id, at: now), YapVocabularyEntry(id: gone.id, spokenForm: "", replacement: "Kubernetes", updatedAt: now, isDeleted: true),
            entry("Yap"),
        ]
        theirs.history = [YapDictationItem(rawText: "hi", formattedText: "Hi.", createdAt: now)]
        let journal = journal()
        let id = try XCTUnwrap(sync(theirs, journal, trust: .otherPerson))
        XCTAssertEqual(store.loadSettings().vocabulary.filter { !$0.isDeleted }.map(\.replacement), ["Supabase", "Kubernetes", "Yap"])
        XCTAssertEqual(store.loadHistory().count, 1)
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        XCTAssertEqual(receipt.status, .needsReview)
        XCTAssertEqual(receipt.items.filter { $0.status == .needsReview }.count, 2)
        // Offered again with the next sync, it is not asked about again.
        XCTAssertNil(try journal.record(
            YapSyncJournal.changes(from: snapshot, to: theirs).filter { YapSyncJournal.isHeld($0, from: .otherPerson) }, deviceID: "mac",
            deviceName: "", deviceSymbol: "", trust: .otherPerson, now: now
        ))
        // A held change waits for longer than thirty days.
        XCTAssertEqual(try journal.receipts(now: now.addingTimeInterval(90 * 86_400)).count, 1)
        try journal.keep(id, items: ["word-\(word.id.uuidString)"], now: now)
        try journal.revert(id, items: ["word-\(gone.id.uuidString)"], now: now)
        XCTAssertEqual(store.loadSettings().vocabulary.filter { !$0.isDeleted }.map(\.replacement), ["Super base", "Kubernetes", "Yap"])
        XCTAssertEqual(try journal.receipts(now: now).first?.status, .added)
    }

    func testAPersonFromSomebodyElseIsHeldAndFromAnOwnDeviceIsNot() throws {
        let person = try XCTUnwrap(YapVoiceprintProfile(displayName: "Maya", centroid: axis(1), updatedAt: now))
        let item = try XCTUnwrap(YapSyncJournal.changes(from: [], to: [person]).first)
        XCTAssertTrue(YapSyncJournal.isHeld(item, from: .otherPerson))
        XCTAssertFalse(YapSyncJournal.isHeld(item, from: .ownDevice))
        let voices = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
        try voices.optIn()
        let journal = journal()
        let id = try XCTUnwrap(journal.record([item], deviceID: "x", deviceName: "X", deviceSymbol: "x", trust: .otherPerson, now: now))
        XCTAssertTrue(voices.profiles(privacyLockEnabled: false).isEmpty)
        XCTAssertEqual(try journal.keep(id, items: [item.id], now: now).done, [item.id])
        XCTAssertEqual(YapVoiceprintStore(directory: folder.appendingPathComponent("voices")).profiles(privacyLockEnabled: false).map(\.displayName), ["Maya"])
        XCTAssertEqual(try journal.revert(id, items: [item.id], now: now).done, [item.id])
        XCTAssertTrue(YapVoiceprintStore(directory: folder.appendingPathComponent("voices")).profiles(privacyLockEnabled: false).isEmpty)
    }

    func testSyncsCloseTogetherAreOneLineAndTheJournalIsBounded() throws {
        let journal = journal()
        try sync(YapSyncSnapshot(vocabulary: [entry("a")]), journal)
        try sync(YapSyncSnapshot(vocabulary: snapshot.vocabulary + [entry("b")]), journal, at: now.addingTimeInterval(600))
        XCTAssertEqual(try journal.receipts(now: now).map(\.countsLine), ["2 words"])
        // The same word again: each change can be taken back by itself.
        var again = snapshot
        again.vocabulary[0] = entry("c", id: again.vocabulary[0].id, at: now.addingTimeInterval(700))
        try sync(again, journal, at: now.addingTimeInterval(700))
        XCTAssertEqual(try journal.receipts(now: now).count, 2)
        XCTAssertNil(try sync(snapshot, journal))
        for n in 0..<(YapSyncJournal.receiptLimit + 5) {
            _ = try journal.record(
                [YapSyncReceiptItem(id: "t\(n)", kind: .transcript, change: .add, status: .added, after: .dictation(UUID()))], deviceID: "d\(n)",
                deviceName: "", deviceSymbol: "", trust: .ownDevice, now: now
            )
        }
        XCTAssertEqual(try journal.receipts(now: now).count, YapSyncJournal.receiptLimit)
    }

    func testPrivacyLockShowsHowMuchAndNothingElse() throws {
        let journal = journal()
        let id = try XCTUnwrap(sync(YapSyncSnapshot(vocabulary: [entry("Supabase")]), journal))
        isLocked = true
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        XCTAssertEqual(receipt.countsLine, "1 word")
        XCTAssertEqual(receipt.deviceName, "Device")
        XCTAssertNil(receipt.items[0].title)
        XCTAssertThrowsError(try journal.revert(id, items: Set(receipt.items.map(\.id)), now: now)) {
            XCTAssertEqual($0 as? YapSyncJournalError, .locked)
        }
        // A sync goes on while it is locked, and is there afterwards.
        try sync(YapSyncSnapshot(vocabulary: snapshot.vocabulary + [entry("Yap")]), journal, at: now.addingTimeInterval(7_200))
        isLocked = false
        XCTAssertEqual(try journal.receipts(now: now).count, 2)
    }

    // MARK: In the App

    func testTheAppLocksAndWritesDownBeforeItChangesAnything() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String { try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8) }
        let app = try source("Yap/Services/YapDictationBridge.swift")
        let effects = try XCTUnwrap(app.range(of: "private func applyPrivacyLockEffects("))
        XCTAssertTrue(app[effects.upperBound...].prefix(1_200).contains("people.setPrivacyLocked(settings.privacyLockEnabled)"))
        // The receipt comes before every save of a sync.
        let sync = try source("Yap/Services/YapSyncManager.swift")
        let receipt = try XCTUnwrap(sync.range(of: "try journal.record("))
        XCTAssertLessThan(receipt.lowerBound, try XCTUnwrap(sync.range(of: "store.saveHistory(merged.history)")).lowerBound)
        // The voices are in the app's own container, and nowhere the keyboard can reach.
        let model = try source("Yap/Services/YapPeopleModel.swift")
        XCTAssertTrue(model.contains(".applicationSupportDirectory"))
        XCTAssertFalse(model.contains("containerURL"))
        XCTAssertFalse(model.contains("applicationIconBadgeNumber"))
        XCTAssertFalse(model.contains("UNUserNotificationCenter"))
        // Not a name, a word or a number of a voice in the log.
        for line in model.components(separatedBy: .newlines) where line.contains("yapLog(") {
            XCTAssertTrue(line.contains("YapDiagnosticLog.code(for: error)"), line)
        }
    }

    /// The Mac's rules are these, word for word.
    func testTheMacSortsByTheSameRules() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func rules(_ path: String) throws -> [String] {
            try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8).replacingOccurrences(of: "public ", with: "")
                .components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        }
        XCTAssertEqual(
            try rules("ios/YapCore/Sources/YapCore/People/YapQuickSort.swift"), try rules("native/Sources/yap-helper/People/QuickSort.swift")
        )
    }
}
