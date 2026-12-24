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

    /// `completeUnlessOpen`, or none on a disk without classes.
    private func assertShutWhileLocked(_ path: String, line: UInt = #line) {
        let file = open(folder.appendingPathComponent(path).path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(file, 0, path, line: line)
        defer { close(file) }
        let protection = fcntl(file, F_GETPROTECTIONCLASS)
        XCTAssertTrue(protection == 2 || protection == -1, "\(path): \(protection)", line: line)
    }

    func testVoicesAndSyncHistoryCannotBeOpenedWhileTheIPhoneIsLocked() throws {
        let library = try library()
        try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1))], into: library)
        _ = try library.boost(axis(4), speechSeconds: 10, now: now)
        try sync(YapSyncSnapshot(vocabulary: [entry("Yap")]), journal())
        assertShutWhileLocked("voices/\(YapVoiceprintStore.fileName)")
        assertShutWhileLocked("people/\(YapPeopleStore.fileName)")
        assertShutWhileLocked("sync/\(YapSyncJournal.fileName)")
        // Whoever writes a file says which it is, so no voice gets the weaker one by default.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore")
        for path in ["OnDeviceModels/YapVoiceprintStore.swift", "People/YapPeopleStore.swift", "People/YapSyncJournal.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains("protection: .unlessOpen"), path)
            XCTAssertFalse(source.contains(".untilFirstUnlock"), path)
        }
    }

    private func protection(of url: URL) -> Int32 {
        let file = open(url.path, O_RDONLY | O_NOFOLLOW)
        defer { close(file) }
        return fcntl(file, F_GETPROTECTIONCLASS)
    }

    private func setProtection(_ level: Int32, of url: URL) throws {
        let file = open(url.path, O_RDONLY | O_NOFOLLOW)
        defer { close(file) }
        try XCTSkipUnless(
            fcntl(file, F_SETPROTECTIONCLASS, level) == 0 && fcntl(file, F_GETPROTECTIONCLASS) == level, "this disk has no protection classes"
        )
    }

    func testFilesAnEarlierYapWroteGetTheProtectionOfNewOnes() throws {
        let first = try library()
        try meeting("Budget", day: 1, [("Speaker 1", 60, axis(1))], into: first)
        _ = try first.boost(axis(4), speechSeconds: 10, now: now)
        try sync(YapSyncSnapshot(vocabulary: [entry("Yap")]), journal())
        let files = ["voices/\(YapVoiceprintStore.fileName)", "people/\(YapPeopleStore.fileName)", "sync/\(YapSyncJournal.fileName)"]
            .map { folder.appendingPathComponent($0) }
        let voices = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
        let people = YapPeopleStore(directory: folder.appendingPathComponent("people"))
        // Only looking at them is enough, and what is in them is still there.
        let contents = try files.map { try Data(contentsOf: $0) }
        for file in files { try setProtection(3, of: file) }
        XCTAssertEqual(voices.profiles(privacyLockEnabled: false).count, 1)
        XCTAssertEqual(try people.load().voices.count, 2)
        XCTAssertEqual(try journal().receipts(now: now).count, 1)
        XCTAssertEqual(files.map(protection), [2, 2, 2])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, contents)

        // With Privacy Lock on nobody looks, and it is done when Yap is opened.
        for file in files { try setProtection(3, of: file) }
        isLocked = true
        let library = YapPeopleLibrary(store: store, voiceprints: voices, memory: people, isLocked: { self.isLocked })
        library.protectFiles()
        try journal().removeExpired(now: now)
        XCTAssertEqual(files.map(protection), [2, 2, 2])

        // One with more is left alone.
        try setProtection(1, of: files[0])
        library.protectFiles()
        voices.releaseMemory()
        XCTAssertTrue(voices.isOptedIn)
        XCTAssertEqual(protection(of: files[0]), 1)

        // What a link leads to is not Yap's to change, or to read.
        let outside = folder.appendingPathComponent("outside.json")
        try contents[0].write(to: outside)
        try setProtection(3, of: outside)
        try FileManager.default.removeItem(at: files[0])
        try FileManager.default.createSymbolicLink(at: files[0], withDestinationURL: outside)
        library.protectFiles()
        voices.releaseMemory()
        XCTAssertEqual(voices.storageProblem, .storageCorrupt)
        XCTAssertEqual(protection(of: outside), 3)
    }

    // MARK: Remember Voices

    func testOnlyARecordingThatIsKeptTurnsRememberVoicesOn() throws {
        let library = try library(optedIn: false)
        // Not a voice: nothing is kept, so nothing was agreed to.
        XCTAssertThrowsError(try library.boost([Float](repeating: 0, count: 256), speechSeconds: 10, now: now))
        XCTAssertFalse(library.voiceprints.isOptedIn)
        // Learned, and then not all of it could be written: as before.
        let people = folder.appendingPathComponent("people")
        try FileManager.default.createDirectory(at: people.appendingPathComponent(YapPeopleStore.fileName), withIntermediateDirectories: true)
        XCTAssertThrowsError(try library.boost(axis(1), speechSeconds: 10, now: now))
        XCTAssertFalse(library.voiceprints.isOptedIn)
        XCTAssertTrue(library.voiceprints.profiles(privacyLockEnabled: false).isEmpty)
        try FileManager.default.removeItem(at: people)
        try meeting("Budget", day: 1, [("Speaker 1", 60, axis(2))], into: library)
        XCTAssertTrue(try library.memory.load().voices.isEmpty, "still off for the next meeting")

        _ = try library.boost(axis(1), speechSeconds: 10, now: now)
        XCTAssertTrue(library.voiceprints.isOptedIn)
        XCTAssertEqual(library.contents(now: now).you?.strength, .learning)
        // One that does not sound like the user leaves all of it alone.
        _ = try library.boost(axis(1), speechSeconds: 10, now: now)
        let before = library.voiceprints.profiles(privacyLockEnabled: false)
        guard case .keptOut = try library.boost(axis(9), speechSeconds: 10, now: now) else { return XCTFail("it is another voice") }
        XCTAssertEqual(library.voiceprints.profiles(privacyLockEnabled: false), before)
    }

    func testARecordingEndsWhenYapIsNotInFrontOrLocks() {
        for step in YapVoiceBoostStep.allCases {
            XCTAssertFalse(step.mustStop(scene: .active, isPrivacyLocked: false))
            XCTAssertTrue(step.mustStop(scene: .background, isPrivacyLocked: false))
            for scene in YapVoiceBoostStep.Scene.allCases { XCTAssertTrue(step.mustStop(scene: scene, isPrivacyLocked: true)) }
        }
        XCTAssertTrue(YapVoiceBoostStep.recording.mustStop(scene: .inactive, isPrivacyLocked: false))
        XCTAssertTrue(YapVoiceBoostStep.learning.mustStop(scene: .inactive, isPrivacyLocked: false))
        XCTAssertFalse(YapVoiceBoostStep.asking.mustStop(scene: .inactive, isPrivacyLocked: false), "iOS's own question makes Yap inactive")
        XCTAssertTrue(YapVoiceBoostStep.mayRecord(scene: .active, isPrivacyLocked: false))
        for scene in [YapVoiceBoostStep.Scene.inactive, .background] { XCTAssertFalse(YapVoiceBoostStep.mayRecord(scene: scene, isPrivacyLocked: false)) }
        XCTAssertFalse(YapVoiceBoostStep.mayRecord(scene: .active, isPrivacyLocked: true))
    }

    func testTheVoicesGoBeforeTheSwitchAndLeftoversAreNeverUsed() throws {
        let library = try library()
        try meeting("One", day: 2, [("Speaker 1", 60, axis(1))], into: library)
        try meeting("Two", day: 1, [("Speaker 1", 60, axis(1))], into: library)
        XCTAssertEqual(library.contents(now: now).cards.count, 1)
        let file = folder.appendingPathComponent("people/\(YapPeopleStore.fileName)"), kept = try Data(contentsOf: file)

        // The voices cannot be deleted: the switch does not say that they were.
        let people = file.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: people.path)
        XCTAssertThrowsError(try library.setRemembersVoices(false))
        XCTAssertTrue(library.voiceprints.isOptedIn)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: people.path)
        try library.setRemembersVoices(false)
        XCTAssertFalse(library.voiceprints.isOptedIn)
        XCTAssertTrue(try library.memory.load().voices.isEmpty)

        // Voices are there although the switch is off, and cannot be deleted just now: not one is
        // held against another.
        try kept.write(to: file)
        library.releaseMemory()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: people.path)
        let off = library.contents(now: now)
        XCTAssertEqual(off.cards.count, 2)
        XCTAssertTrue(off.cards.flatMap(\.voices).allSatisfy { $0.vector == nil })
        XCTAssertFalse(try YapPeopleStore(directory: people).load().voices.isEmpty)
        // The next look deletes them.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: people.path)
        _ = library.contents(now: now)
        XCTAssertTrue(try YapPeopleStore(directory: people).load().voices.isEmpty)

        // Nor do they come back when it is turned on again, and a damaged file does not keep it on.
        try kept.write(to: file)
        library.releaseMemory()
        try library.setRemembersVoices(true)
        XCTAssertTrue(try library.memory.load().voices.isEmpty)
        try Data("not json".utf8).write(to: file)
        library.releaseMemory()
        try library.setRemembersVoices(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(library.voiceprints.isOptedIn)
    }

    func testAMeetingThatEndsUnderPrivacyLockLeavesNoVoice() throws {
        let library = try library()
        try meeting("First", day: 3, [("Speaker 1", 60, axis(1))], into: library)
        let first = library.contents(now: now).cards[0]
        _ = try library.name(first, "Maya", heard: [first.id], now: now)
        let file = folder.appendingPathComponent("people/\(YapPeopleStore.fileName)"), before = try Data(contentsOf: file)
        library.releaseMemory()
        isLocked = true
        // Not even opened: this would throw.
        try Data("not json".utf8).write(to: file)
        let two = try meeting("Second", day: 1, [("Speaker 1", 60, axis(1)), ("Speaker 2", 60, axis(3))], into: library)
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8))
        XCTAssertEqual(Set(names(two)), ["Speaker 1", "Speaker 2"])
        try before.write(to: file)
        isLocked = false
        XCTAssertEqual(try library.rememberWaiting(now: now), 0, "and it is not kept in memory until the lock is off")
        XCTAssertEqual(try library.memory.load().voices.count, 1)
    }

    func testAMeetingThatEndsWhileTheIPhoneIsLockedIsRememberedOnceItIsNot() throws {
        let first = try library()
        try meeting("First", day: 3, [("Speaker 1", 60, axis(1))], into: first)
        let card = first.contents(now: now).cards[0]
        _ = try first.name(card, "Maya", heard: [card.id], now: now)
        let voices = folder.appendingPathComponent("voices/\(YapVoiceprintStore.fileName)")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: voices.path)
        let library = YapPeopleLibrary(
            store: store, voiceprints: YapVoiceprintStore(directory: folder.appendingPathComponent("voices")),
            memory: YapPeopleStore(directory: folder.appendingPathComponent("people")), isLocked: { self.isLocked }
        )
        let two = try meeting("Second", day: 1, [("Speaker 1", 60, axis(1))])
        let heard = YapHeardVoice(
            conversationID: two, turnIDs: store.loadTurns().filter { $0.sessionId == two }.map(\.id), engine: .neural, vector: axis(1),
            speechSeconds: 24, heardAt: now
        )
        XCTAssertThrowsError(try library.remember([heard], now: now))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: voices.path)
        XCTAssertEqual(try library.rememberWaiting(now: now), 2)
        XCTAssertEqual(names(two), ["Maya", "Maya"])
    }

    func testAMergedPersonCanBeSplitAgainAndTheFileStaysWhole() throws {
        func reread() -> [YapVoiceprintProfile] {
            let store = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
            XCTAssertNil(store.storageProblem)
            return store.profiles(privacyLockEnabled: false)
        }
        // Which of the two is kept, and which of the two is split off, makes no difference.
        for (n, (kept, dropped)) in [("Maya", "M."), ("M.", "Maya")].enumerated() {
            for splitsBoth in [false, true] {
                for splitsKept in [false, true] {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent("voices"))
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent("people"))
                    store.saveTurns([])
                    let library = try library()
                    let other = try meeting("Ben", day: 5, [("Speaker 1", 60, axis(20))], into: library)
                    let one = try meeting("One", day: 3, [("Speaker 1", 60, axis(1))], into: library)
                    let two = try meeting("Two", day: 2, [("Speaker 1", 60, axis(2))], into: library)
                    let called = [other: "Ben", one: "Maya", two: "M."]
                    for card in library.contents(now: now).cards {
                        let id = try XCTUnwrap(UUID(uuidString: card.voices[0].conversationID))
                        _ = try library.name(card, XCTUnwrap(called[id]), heard: [card.id], now: now)
                    }
                    let people = library.contents(now: now).people
                    try library.merge(XCTUnwrap(people.first { $0.name == dropped }), into: XCTUnwrap(people.first { $0.name == kept }))
                    XCTAssertEqual(reread().first { $0.displayName == kept }?.sampleCount, 2)

                    let merged = try XCTUnwrap(library.contents(now: now).people.first { $0.name == kept })
                    let keptMeeting = kept == "Maya" ? one : two, droppedMeeting = kept == "Maya" ? two : one
                    let gone: Set<UUID> = splitsBoth ? [one, two] : [splitsKept ? keptMeeting : droppedMeeting]
                    try library.split(merged, conversations: gone, now: now)
                    let after = reread(), label = "\(n) \(splitsBoth) \(splitsKept)"
                    XCTAssertEqual(Set(after.map(\.displayName)), splitsBoth ? ["Ben"] : ["Ben", kept], label)
                    if !splitsBoth {
                        // Nothing of the voice that was split off is left in it.
                        let left = splitsKept ? droppedMeeting : keptMeeting
                        XCTAssertEqual(after.first { $0.displayName == kept }?.centroid, axis(left == one ? 1 : 2), label)
                        XCTAssertEqual(after.first { $0.displayName == kept }?.sampleCount, 1, label)
                    }
                    XCTAssertEqual(after.first { $0.displayName == "Ben" }?.centroid, axis(20), label)
                }
            }
        }
    }

    /// Two people as an earlier Yap merged them: what was learned of each under their own id.
    private func writeMergedByAnEarlierYap(_ library: YapPeopleLibrary, _ dropped: String, into kept: String) throws -> URL {
        let file = folder.appendingPathComponent("voices/\(YapVoiceprintStore.fileName)")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var profiles = try XCTUnwrap(state["profiles"] as? [[String: Any]])
        let from = try XCTUnwrap(profiles.firstIndex { $0["name"] as? String == dropped })
        let into = try XCTUnwrap(profiles.firstIndex { $0["name"] as? String == kept })
        let known = library.voiceprints.profiles(privacyLockEnabled: false)
        let parts = [dropped, kept].compactMap { name in known.first { $0.displayName == name } }
        profiles[into]["contributions"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            Dictionary(uniqueKeysWithValues: parts.map { ($0.id, $0.contributions[$0.id]) })
        ))
        profiles[into]["absorbed"] = nil
        profiles.remove(at: from)
        state["profiles"] = profiles
        state["format"] = nil
        try JSONSerialization.data(withJSONObject: state).write(to: file)
        library.voiceprints.releaseMemory()
        return file
    }

    func testAPersonAnEarlierYapMergedCanBeSplitWithoutKeepingTheVoice() throws {
        for splitsKept in [false, true] {
            for part in ["voices", "people"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(part)) }
            store.saveTurns([])
            let library = try library()
            let one = try meeting("One", day: 3, [("Speaker 1", 60, axis(1))], into: library)
            let two = try meeting("Two", day: 2, [("Speaker 1", 60, axis(2))], into: library)
            let three = try meeting("Three", day: 1, [("Speaker 1", 60, axis(3))], into: library)
            for card in library.contents(now: now).cards {
                let id = card.voices[0].conversationID
                _ = try library.name(card, id == one.uuidString ? "Maya" : id == two.uuidString ? "M." : "Em", heard: [card.id], now: now)
            }
            let known = library.voiceprints.profiles(privacyLockEnabled: false)
            func id(_ name: String) throws -> String { try XCTUnwrap(known.first { $0.displayName == name }).id }
            let (maya, m, em) = try (id("Maya"), id("M."), id("Em"))
            _ = try writeMergedByAnEarlierYap(library, "M.", into: "Maya")
            // Yap ended before it noted whose the clip is now.
            XCTAssertTrue(library.voiceprints.identities(of: maya).contains(m))
            let person = try XCTUnwrap(library.contents(now: now).people.first { $0.name == "Maya" })
            XCTAssertEqual(library.voiceprints.profile(id: maya)?.sampleCount, 2, "nothing is lost by reading it")
            // And one more, as it is done now.
            try library.merge(XCTUnwrap(library.contents(now: now).people.first { $0.name == "Em" }), into: person)
            XCTAssertEqual(library.voiceprints.profile(id: maya)?.sampleCount, 3)

            let merged = try XCTUnwrap(library.contents(now: now).people.first { $0.name == "Maya" })
            try library.split(merged, conversations: splitsKept ? [one, three] : [two, three], now: now)
            let reread = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
            XCTAssertNil(reread.storageProblem)
            let left = try XCTUnwrap(reread.profile(id: maya))
            XCTAssertEqual(Array(left.contributions.keys), [maya])
            XCTAssertEqual(left.centroid, axis(splitsKept ? 2 : 1), "\(splitsKept)")
            XCTAssertEqual(left.sampleCount, 1)
            XCTAssertEqual(left.absorbed, [m, em])
            // The last of them takes the person along.
            try library.split(merged, conversations: [one, two, three], now: now)
            XCTAssertTrue(YapVoiceprintStore(directory: folder.appendingPathComponent("voices")).profiles(privacyLockEnabled: false).isEmpty)
        }
    }

    func testASplitAlsoTakesOutWhatAMacKnewOfTheOtherPerson() throws {
        let voices = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
        try voices.optIn()
        let maya = try voices.confirm(name: "Maya", embedding: axis(1), now: now).profile
        func mac(_ name: String, _ voice: [Float]) throws -> YapVoiceprintProfile {
            let sent = try XCTUnwrap(YapVoiceprintProfile(displayName: name, centroid: voice, updatedAt: now, syncVersion: 0))
            try voices.merge(remote: [sent])
            return sent
        }
        let other = try mac("M.", axis(2)), same = try mac("Maya R", axis(1, leaning: 5, by: 0.3))
        try voices.merge(other.id, into: maya.id, now: now)
        try voices.merge(same.id, into: maya.id, now: now)
        // Taking an answer back is no split.
        try voices.relearn(id: maya.id, from: [axis(1)], now: now)
        XCTAssertEqual(voices.profile(id: maya.id)?.contributions.count, 3)
        try voices.relearn(id: maya.id, from: [axis(1)], splitting: true, now: now)
        let left = try XCTUnwrap(YapVoiceprintStore(directory: folder.appendingPathComponent("voices")).profile(id: maya.id))
        XCTAssertEqual(left.contributions.count, 2)
        XCTAssertFalse(left.contributions.values.contains { $0.centroid == axis(2) })
        try voices.relearn(id: maya.id, from: [], splitting: true, now: now)
        XCTAssertNil(voices.profile(id: maya.id))
    }

    func testAPersonLeftWithOnlyAMacsVoiceIsStillReadable() throws {
        let directory = folder.appendingPathComponent("voices")
        let voices = YapVoiceprintStore(directory: directory)
        try voices.optIn()
        let here = try voices.confirm(name: "Maya", embedding: axis(1), now: now).profile
        // As a Mac sends one: without a version.
        let mac = try XCTUnwrap(YapVoiceprintProfile(displayName: "M.", centroid: axis(2), updatedAt: now, syncVersion: 0))
        try voices.merge(remote: [mac])
        try voices.merge(mac.id, into: here.id, now: now)
        try voices.relearn(id: here.id, from: [], now: now)
        let reread = YapVoiceprintStore(directory: directory)
        XCTAssertNil(reread.storageProblem)
        XCTAssertEqual(reread.profiles(privacyLockEnabled: false).map(\.centroid), [axis(2)])
        // Whoever was made part of somebody is not somebody else at the next sync.
        let again = try XCTUnwrap(YapVoiceprintProfile(displayName: "Cy", centroid: axis(5), updatedAt: now))
        try reread.merge(remote: [again])
        try reread.merge(again.id, into: here.id, now: now)
        try reread.merge(remote: [again])
        XCTAssertEqual(reread.profiles(privacyLockEnabled: false).count, 1)
        XCTAssertEqual(reread.profiles(privacyLockEnabled: false).first?.sampleCount, 2)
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

    func testRevertingAMomentLeavesWhatTheIPhoneHeardItself() throws {
        let mine = YapTranscriptTurn(speaker: "Speaker", text: "We ship the new build on Friday morning", timestamp: now, source: .ambient)
        store.saveTurns([mine])
        let theirs = YapTranscriptTurn(
            speaker: "Maya", text: "We ship the new build on Friday morning then", timestamp: now.addingTimeInterval(0.4), source: .ambient, origin: .mac
        )
        var next = snapshot
        next.turns = YapOneRoomDeduplicator.linking([mine, theirs])
        XCTAssertEqual(next.turns.first { $0.id == mine.id }?.duplicateOfTurnID, theirs.id, "the Mac's is the clearer one")
        let journal = journal()
        let id = try XCTUnwrap(sync(next, journal))
        XCTAssertEqual(store.loadTurns().withoutOneRoomDuplicates.map(\.id), [theirs.id])
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        try journal.revert(id, items: Set(receipt.items.map(\.id)), now: now)
        XCTAssertEqual(store.loadTurns(), [mine])
        XCTAssertEqual(store.loadTurns().withoutOneRoomDuplicates.map(\.id), [mine.id], "and it is shown again")
        XCTAssertEqual(store.loadSyncState().deletedTurnIds, [theirs.id])
        // Deleting a sentence is another matter: then both versions of it go.
        store.saveTurns(next.turns)
        store.deleteTurns(ids: [theirs.id])
        XCTAssertTrue(store.loadTurns().isEmpty)
    }

    /// A sync that touches one of each, to be taken back whole.
    private func mixedSync(_ journal: YapSyncJournal) throws -> (id: UUID, items: Set<String>, before: YapSyncSnapshot, person: YapVoiceprintProfile) {
        let word = entry("Supabase")
        save(YapSyncSnapshot(vocabulary: [word]))
        let before = snapshot
        var next = before
        next.vocabulary = [entry("Super base", id: word.id, at: now)]
        next.learned = [YapLearnedCorrection(heard: "cloud", intended: "Claude", updatedAt: now)]
        next.history = [YapDictationItem(rawText: "hi", formattedText: "Hi.", createdAt: now)]
        next.turns = [YapTranscriptTurn(speaker: "Maya", text: "hello there", timestamp: now, origin: .mac)]
        let voices = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
        try voices.optIn()
        try voices.merge(remote: [XCTUnwrap(YapVoiceprintProfile(displayName: "Maya", centroid: axis(1), updatedAt: now))])
        let person = try XCTUnwrap(voices.profiles(privacyLockEnabled: false).first)
        let items = YapSyncJournal.changes(from: before, to: next) + YapSyncJournal.changes(from: [], to: [person])
        let id = try XCTUnwrap(journal.record(items, deviceID: "mac", deviceName: "Mac", deviceSymbol: "", trust: .ownDevice, now: now))
        save(next)
        return (id, Set(items.map(\.id)), before, person)
    }

    private func assertTakenBack(_ before: YapSyncSnapshot, _ stage: String) {
        XCTAssertEqual(store.loadSettings().vocabulary.map(\.replacement), before.vocabulary.map(\.replacement), stage)
        XCTAssertTrue(store.loadActiveLearnedCorrections().isEmpty, stage)
        XCTAssertTrue(store.loadHistory().isEmpty, stage)
        XCTAssertTrue(store.loadTurns().isEmpty, stage)
        XCTAssertTrue(YapVoiceprintStore(directory: folder.appendingPathComponent("voices")).profiles(privacyLockEnabled: false).isEmpty, stage)
    }

    func testARevertThatIsCutShortIsFinishedTheNextTime() throws {
        for stage in YapSyncJournal.Stage.allCases {
            for part in ["sync", "voices", "shared"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(part)) }
            defaults.removePersistentDomain(forName: suite)
            store = YapSharedStore(
                customContainerURL: folder.appendingPathComponent("shared", isDirectory: true), customDefaults: defaults, enableDarwinNotifications: false
            )
            let first = journal()
            let (id, items, before, _) = try mixedSync(first)
            first.onStage = { if $0 == stage { throw YapSyncJournal.Interruption() } }
            XCTAssertThrowsError(try first.revert(id, items: items, now: now))

            // Privacy Lock is on when Yap is opened again: that waits.
            let second = journal()
            isLocked = true
            XCTAssertEqual(try second.receipts(now: now).first?.status, .added, "\(stage)")
            isLocked = false
            XCTAssertEqual(try second.receipts(now: now).first?.status, .reverted, "\(stage)")
            assertTakenBack(before, "\(stage)")
            // It is done once.
            let settled = store.loadSettings()
            XCTAssertEqual(try second.revert(id, items: items, now: now).done, [])
            XCTAssertEqual(store.loadSettings(), settled)
        }
    }

    func testAnEditMadeAfterARevertWasCutShortStays() throws {
        let first = journal()
        let (id, items, before, _) = try mixedSync(first)
        first.onStage = { if $0 == .written { throw YapSyncJournal.Interruption() } }
        XCTAssertThrowsError(try first.revert(id, items: items, now: now))
        var mine = snapshot
        mine.vocabulary = [entry("Superbase", id: before.vocabulary[0].id, at: now.addingTimeInterval(9))]
        save(mine)
        let receipt = try XCTUnwrap(journal().receipts(now: now).first)
        XCTAssertEqual(store.loadSettings().vocabulary.map(\.replacement), ["Superbase"])
        XCTAssertEqual(receipt.items.filter { $0.status == .added }.map(\.title), ["Super base"], "and is not said to be reverted")
    }

    /// A sync takes back nothing itself: what it saves was read before.
    func testASyncIsWrittenDownWithoutFinishingARevertAndFinishingComesFirst() throws {
        for stage in YapSyncJournal.Stage.allCases {
            for part in ["sync", "voices", "shared"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(part)) }
            defaults.removePersistentDomain(forName: suite)
            store = YapSharedStore(
                customContainerURL: folder.appendingPathComponent("shared", isDirectory: true), customDefaults: defaults, enableDarwinNotifications: false
            )
            let first = journal()
            let (id, items, before, _) = try mixedSync(first)
            let (turn, dictation) = (try XCTUnwrap(store.loadTurns().first), try XCTUnwrap(store.loadHistory().first))
            first.onStage = { if $0 == stage { throw YapSyncJournal.Interruption() } }
            XCTAssertThrowsError(try first.revert(id, items: items, now: now))
            var state = store.loadSyncState()
            state.lastPushedAt = now.timeIntervalSince1970 + 100
            store.saveSyncState(state)

            let second = journal(), there = snapshot
            let word = YapSyncReceiptItem(id: "word-x", kind: .word, change: .add, status: .added, after: .vocabulary(entry("Yap")))
            try second.record([word], deviceID: "mac", deviceName: "Mac", deviceSymbol: "", trust: .ownDevice, now: now)
            XCTAssertEqual(snapshot, there, "\(stage)")
            XCTAssertEqual(store.loadSyncState(), state, "\(stage)")

            isLocked = true
            XCTAssertFalse(try second.finishInterrupted(now: now))
            XCTAssertEqual(snapshot, there, "\(stage)")
            isLocked = false
            XCTAssertTrue(try second.finishInterrupted(now: now), "\(stage)")
            assertTakenBack(before, "\(stage)")
            state = store.loadSyncState()
            XCTAssertEqual(state.deletedTurnIds, [turn.id])
            XCTAssertEqual(state.deletedDictationIds, [dictation.id])
            XCTAssertNil(state.lastPushedAt, "what was put back is older than the last sync, and goes out all the same")
            XCTAssertFalse(try second.finishInterrupted(now: now), "once")
            XCTAssertEqual(try second.receipts(now: now).flatMap(\.items).filter { $0.status == .added }.map(\.id), ["word-x"])
        }
    }

    func testARevertThatFailsHalfwayIsPutBack() throws {
        let journal = journal()
        let (id, items, _, _) = try mixedSync(journal)
        let before = snapshot
        // The words can be saved and the voices cannot.
        let voices = folder.appendingPathComponent("voices")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: voices.path)
        XCTAssertThrowsError(try journal.revert(id, items: items, now: now))
        XCTAssertEqual(snapshot, before)
        XCTAssertEqual(try journal.receipts(now: now).first?.status, .added)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: voices.path)
        XCTAssertEqual(try journal.revert(id, items: items, now: now).done, items)
        XCTAssertEqual(try journal.receipts(now: now).first?.status, .reverted)

        // The journal itself cannot be written: then nothing is begun.
        let word = try XCTUnwrap(items.first { $0.hasPrefix("word-") }), settings = store.loadSettings()
        let sync = folder.appendingPathComponent("sync")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sync.path)
        XCTAssertThrowsError(try journal.keep(id, items: [word], now: now))
        XCTAssertEqual(store.loadSettings(), settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sync.path)
    }

    func testAfterThirtyDaysAReceiptIsGoneFromTheFileWhateverItsState() throws {
        let word = entry("Supabase")
        save(YapSyncSnapshot(vocabulary: [word]))
        let journal = journal()
        let held = try XCTUnwrap(sync(YapSyncSnapshot(vocabulary: [entry("Super base", id: word.id, at: now)]), journal, trust: .otherPerson))
        XCTAssertEqual(try journal.receipts(now: now.addingTimeInterval(30 * 86_400)).map(\.status), [.needsReview])
        let file = folder.appendingPathComponent("sync/\(YapSyncJournal.fileName)"), full = try Data(contentsOf: file)
        XCTAssertTrue(String(decoding: full, as: UTF8.self).contains("Super base"))
        let late = now.addingTimeInterval(30 * 86_400 + 1)
        func assertGone(_ line: UInt = #line) throws {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("Super base") || text.contains("Supabase") || text.contains("Raj’s Mac"), line: line)
        }
        // Looked at, with Privacy Lock on or off; asked to; or decided about.
        isLocked = true
        XCTAssertTrue(try journal.receipts(now: late).isEmpty)
        try assertGone()
        isLocked = false
        try full.write(to: file)
        try journal.removeExpired(now: late)
        try assertGone()
        try full.write(to: file)
        XCTAssertThrowsError(try journal.keep(held, items: ["word-\(word.id.uuidString)"], now: late)) {
            XCTAssertEqual($0 as? YapSyncJournalError, .expired)
        }
        try assertGone()
        XCTAssertEqual(store.loadSettings().vocabulary.map(\.replacement), ["Supabase"])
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
        // A revert that was cut short comes before anything is read, to be sent or to be merged.
        for (start, reads) in [("func syncNow(full: Bool, askedAt: Date? = nil)", "let cursor = store.loadSyncState()"), ("private func apply(_ response", "let local = localSnapshot()")] {
            let body = sync[try XCTUnwrap(sync.range(of: start)).upperBound...]
            let finish = try XCTUnwrap(body.range(of: "finishInterruptedRevert()"))
            XCTAssertLessThan(finish.lowerBound, try XCTUnwrap(body.range(of: reads)).lowerBound, start)
        }
        // Nor is a voice worked out for a meeting that ends under Privacy Lock.
        let settle = try XCTUnwrap(app.range(of: "private func settleSpeakers(ofMeeting"))
        let ending = app[settle.upperBound...].prefix(4_000)
        let gate = try XCTUnwrap(ending.range(of: "if !settings.privacyLockEnabled {"))
        XCTAssertLessThan(gate.lowerBound, try XCTUnwrap(ending.range(of: "settledVoices(")).lowerBound)
        XCTAssertTrue(ending.contains("if !settings.privacyLockEnabled, people.remember(voices)"))
        // The app hears of every change of scene, and nobody but a kept voice opts in.
        XCTAssertTrue(try source("Yap/YapApp.swift").contains("model.people.sceneChanged(to:"))
        let people = try source("Yap/Services/YapPeopleModel.swift")
        XCTAssertEqual(people.components(separatedBy: "setRemembersVoices(").count, 3, "the switch, and what it calls")
        XCTAssertTrue(people.contains("if !on { cancelBoost() }"))
        let recording = try XCTUnwrap(people.range(of: "func startBoost()")), rest = people[recording.upperBound...]
        XCTAssertFalse(rest.prefix(upTo: try XCTUnwrap(rest.range(of: "private func learn(")).lowerBound).contains("RemembersVoices"))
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

    /// An open Sync History is read again when the lock goes off, and after a sync, and not under the
    /// lock.
    func testSyncHistoryIsReadAgainAfterUnlockingAndAfterASync() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func body(_ start: String, until end: String, in path: String) throws -> String {
            let text = try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            let rest = text[try XCTUnwrap(text.range(of: start), start).upperBound...]
            return String(rest.prefix(upTo: try XCTUnwrap(rest.range(of: end), start).lowerBound))
        }
        let model = "Yap/Services/YapPeopleModel.swift"
        let lock = try body("func setPrivacyLocked(_ locked: Bool) {", until: "\n    }\n", in: model)
        let unlocked = try XCTUnwrap(lock.range(of: "if !locked {\n            reload()\n            reloadSyncs()\n        }"))
        XCTAssertLessThan(try XCTUnwrap(lock.range(of: "isLocked = locked\n        // Read again")).lowerBound, unlocked.lowerBound)
        XCTAssertTrue(lock.contains("syncs = []"))
        let read = try body("func reloadSyncs(quietly: Bool = false) {", until: "\n    }\n", in: model)
        // Also under one that is saved and has not been said here, or that cannot be read.
        XCTAssertTrue(read.hasPrefix("\n        guard !isLocked, !lock.isLocked else {\n            if !syncs.isEmpty { syncs = [] }\n            return\n"))
        XCTAssertTrue(try body("init(store: YapSharedStore, isLocked: Bool", until: "\n    }\n", in: model)
            .contains("let lock = YapPrivacyLockState(store: store, isLocked: isLocked)"))
        // An unlock that could be saved only later.
        XCTAssertTrue(try body("private func settingsWereSaved() {", until: "\n    }\n", in: "Yap/Services/YapDictationBridge.swift")
            .contains("people.reloadSyncs(quietly: true)"))
        let merged = try body("sync.onDataMerged = { [weak self] in", until: "\n        }\n", in: "Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(merged.contains("if !self.settings.privacyLockEnabled { self.people.reloadSyncs(quietly: true) }"))
        // The settings as they are saved are taken over first, and the lock with them.
        XCTAssertLessThan(
            try XCTUnwrap(merged.range(of: "self.reloadFromStore()")).lowerBound, try XCTUnwrap(merged.range(of: "reloadSyncs")).lowerBound
        )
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
