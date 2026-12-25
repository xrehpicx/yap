import AppKit
import Combine
import SwiftUI
import XCTest

@testable import yap_helper

/// Search everything (⌘K) and all of Ambient (⌘F). Everything here is made up, in a folder of its own.
final class YapGlobalSearchTests: XCTestCase {
    private var root: URL!
    private var index: YapGlobalSearchIndex!
    private let fm = FileManager.default
    private static let iso = ISO8601DateFormatter()
    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("yap-search-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        index = YapGlobalSearchIndex(databaseURL: root.appendingPathComponent(YapGlobalSearchIndex.fileName), sessionsRoot: root)
        index.setVaultLocked(false)
        MeetingSearchIndex.testIndex = (root, MeetingSearchIndex(index: index))
    }

    override func tearDownWithError() throws {
        MeetingSearchIndex.testIndex = nil
        YapGlobalSearchIndex.testHistory = nil
        index.close()
        try? fm.removeItem(at: root)
    }

    // MARK: Made up

    private static let speakers = [
        MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true), MeetingSpeaker(id: "S1", displayName: "Maya"),
    ]

    private func turn(_ id: String, _ text: String, at start: Double, by speaker: String = "S1") -> MeetingSegment {
        MeetingSegment(id: id, speakerId: speaker, start: start, end: start + 4, text: text, channel: .mic)
    }

    private func doc(
        _ id: String, _ turns: [MeetingSegment], on day: String = "2026-12-10", ambient: Bool = true, title: String? = nil,
        pauses: [MeetingPauseEvent] = []
    ) -> MeetingTranscriptDocument {
        var doc = MeetingTranscriptDocument(
            id: id, title: title ?? (ambient ? "Ambient — Dec 10, 9:00 AM" : "Weekly planning"),
            createdAt: "\(day)T09:00:00Z", endedAt: "\(day)T10:00:00Z", speakers: Self.speakers, segments: turns,
            pauseEvents: pauses, isAmbient: ambient)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        doc.metrics.durationSeconds = 3_600
        doc.metrics.wordCount = 40
        return doc
    }

    @discardableResult
    private func save(_ doc: MeetingTranscriptDocument) throws -> URL {
        let folder = MeetingStore.sessionDirectory(id: doc.id, root: root)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: folder)
        return folder
    }

    // MARK: For Makima

    func testMakimaFindsWhoAndWhenOnAnyDayAndNothingSealed() async throws {
        try save(doc("a", [turn("1", "The van is booked for the shoot.", at: 60), turn("2", "I will bring the lens hood.", at: 90, by: "YOU")]))
        try save(doc("b", [turn("1", "The van broke down.", at: 60)], on: "2026-12-14"))
        try save(doc("m", [turn("1", "The van costs too much.", at: 30)], on: "2026-12-11", ambient: false, title: "Budget"))
        index.waitForWrites()
        let now = Date(timeIntervalSince1970: 1_797_260_400) // Monday 14 December 2026, 15:00 UTC
        func ask(_ text: String) async -> [YapMakimaSource] {
            let question = YapMakimaQuestion(text, known: ["Raj", "Maya"], now: now, calendar: Self.utc)
            return YapMakimaSearch.find(question, in: await index.sources(for: question) ?? [], limit: 20)
        }
        let all = await ask("What did Maya say about the van?")
        XCTAssertEqual(all.map(\.text), ["The van is booked for the shoot.", "The van costs too much.", "The van broke down."])
        XCTAssertEqual(all.map(\.kind), [.ambient, .meeting, .ambient])
        XCTAssertEqual(all[1].title, "Budget")
        let today = await ask("What did Maya say today?")
        XCTAssertEqual(today.map(\.text), ["The van broke down."])
        let titled = await ask("What about “Budget”?")
        XCTAssertEqual(titled.map(\.session), ["m"])
        let nobody = await ask("What did Zoe say about the van?")
        XCTAssertEqual(nobody, [])
        index.withhold(["b"])
        let withheld = await ask("What did Maya say today?")
        XCTAssertEqual(withheld, [])
    }

    private func bodies(_ text: String, _ scope: YapSearchScope = .all) -> [String] {
        index.searchNow(text, scope: scope).flatMap(\.hits).map { YapSnippetHighlight.plain($0.bodySnippet) }
    }

    /// Everything SQLite keeps, its log with it.
    private func bytes() -> Data {
        ["", "-wal", "-shm"].reduce(into: Data()) {
            $0.append((try? Data(contentsOf: URL(fileURLWithPath: index.databaseURL.path + $1))) ?? Data())
        }
    }

    private func records() -> [MeetingSessionRecord] { MeetingStore.listSessions(root: root, activeSessionId: "") }

    private func reconcile() {
        let done = expectation(description: "read")
        index.reconcile(records()) { done.fulfill() }
        wait(for: [done], timeout: 30)
    }

    // MARK: Words

    func testAQueryIsAlwaysOneSQLiteCanRead() throws {
        func match(_ text: String) -> String? { YapFTSQueryBuilder(text)?.match }
        XCTAssertEqual(match("card"), "{title speaker body} : \"card\"*")
        XCTAssertEqual(match("spare k"), "\"spare\"* \"k\"*")
        XCTAssertEqual(match("a"), "{title speaker} : \"a\"*")
        XCTAssertEqual(match("च"), "{title speaker body} : \"च\"*", "one letter there is half a word")
        XCTAssertEqual(match("\"spare key\" maya"), "\"spare key\" \"maya\"*")
        XCTAssertEqual(match("\"spare k"), "{title speaker body} : \"spare k\"*", "not closed yet")
        for nothing in ["", "  ", "\"", "\"\"", "*", "()", "—", "\u{0}"] { XCTAssertNil(YapFTSQueryBuilder(nothing), nothing) }
        try save(doc("a", [turn("t", "Nothing NEAR this AND that, OR not", at: 1)]))
        for odd in ["AND", "NEAR(", "a* OR", "title:x", "{body}", "^this", "it's -not", "\"un\"closed\"", "'; DROP TABLE search_items; --", "\u{2}\u{3}"] {
            _ = index.searchNow(odd)
        }
        XCTAssertEqual(bodies("near this").count, 1)
    }

    /// A whole page pasted into the field: SQLite takes no more than 500 selects in one statement.
    func testAPastedPageIsSearchedByItsFirstWords() throws {
        let words = (0..<700).map { "word\($0)x" }
        try save(doc("page", [turn("t", words.joined(separator: " "), at: 5)]))
        try save(doc("other", [turn("t", "word0x and nothing else of it", at: 5)], on: "2026-12-12"))
        let pasted = words.prefix(650).joined(separator: " ")
        let query = try XCTUnwrap(YapFTSQueryBuilder(pasted))
        XCTAssertEqual(query.clauses.count, YapFTSQueryBuilder.mostClauses)
        XCTAssertEqual(index.searchNow(pasted).flatMap(\.hits).map(\.itemID), ["t"])
        XCTAssertEqual(index.searchAmbientNow(pasted).total, 1)
        XCTAssertEqual(index.sessionIDs(matching: pasted, limit: 10), ["page"])
        // Found in no one turn, it is looked for across the turns of a session (`apart`).
        try save(doc("apart", [
            turn("a", (0..<16).map { "half\($0)x" }.joined(separator: " "), at: 5),
            turn("b", (16..<700).map { "half\($0)x" }.joined(separator: " "), at: 60),
        ], on: "2026-12-14"))
        let halves = (0..<650).map { "half\($0)x" }.joined(separator: " ")
        XCTAssertEqual(index.searchNow(halves).flatMap(\.hits).map(\.uid), ["mm:apart"])
        XCTAssertEqual(index.sessionIDs(matching: halves, limit: 10), ["apart"])

        // Said again and again it is one word, one endless word is cut, and quotes change none of it.
        XCTAssertEqual(YapFTSQueryBuilder(String(repeating: "Spare spare ", count: 100))?.match, "{title speaker body} : \"Spare\"*")
        XCTAssertEqual(YapFTSQueryBuilder("a a")?.isOneLetter, true)
        XCTAssertLessThan(try XCTUnwrap(YapFTSQueryBuilder(String(repeating: "a", count: 100_000))).match.count, 2_200)
        XCTAssertLessThan(try XCTUnwrap(YapFTSQueryBuilder("\"" + pasted + "\"")).match.count, 2_200)
        XCTAssertEqual(YapFTSQueryBuilder(String(repeating: " ", count: 5_000) + "key")?.clauses, ["\"key\"*"])
        XCTAssertEqual(index.sessionIDs(matching: "\"" + pasted + "\"", limit: 10), ["page"])
    }

    /// Each number of words is a statement of its own, and SQLite keeps what it is told to keep.
    func testOnlyShortQueriesKeepTheirStatement() throws {
        try save(doc("a", [turn("t", (0..<40).map { "word\($0)x" }.joined(separator: " "), at: 5)]))
        func ask(_ count: Int) { XCTAssertEqual(index.sessionIDs(matching: (0..<count).map { "word\($0)x" }.joined(separator: " "), limit: 5), ["a"]) }
        for count in 1...4 { ask(count) }
        let kept = index.keptStatements
        XCTAssertEqual(kept, 4)
        for count in 5...32 { ask(count) }
        XCTAssertEqual(index.keptStatements, kept)
    }

    func testPrefixesAccentsAndSeveralWords() throws {
        try save(doc("a", [
            turn("t1", "The spare key is under the blue flower pot.", at: 10),
            turn("t2", "Let's meet at the café, my résumé is ready.", at: 20),
            turn("t3", "घर की चाबी कहाँ है?", at: 30),
            turn("t4", "We should do a follow-up on Friday.", at: 40),
            turn("t5", "The key to a good spare room is light.", at: 50),
        ]))
        XCTAssertEqual(bodies("flo").count, 1)
        XCTAssertEqual(bodies("spare k").count, 2, "in any order")
        XCTAssertEqual(bodies("\"spare key\"").count, 1, "as a phrase")
        XCTAssertEqual(bodies("cafe resume").count, 1)
        XCTAssertEqual(bodies("CAFÉ").count, 1)
        XCTAssertEqual(bodies("चाबी").count, 1)
        XCTAssertEqual(bodies("चाब").count, 1)
        XCTAssertEqual(bodies("चिबु"), [], "other vowels are another word")
        XCTAssertEqual(bodies("follow-up").count, 1)
        XCTAssertEqual(bodies("followup"), [])
        XCTAssertEqual(bodies("xylophone"), [])
        let hit = try XCTUnwrap(index.searchNow("cafe").first?.hits.first)
        XCTAssertEqual(YapSnippetHighlight.runs(hit.bodySnippet).filter(\.isMatch).map { String($0.text) }, ["café"])
        // One letter finds who and what, not everything that was ever said with it.
        XCTAssertEqual(Set(index.searchNow("m").flatMap(\.hits).map(\.speaker)), ["Maya"])
        XCTAssertEqual(index.searchNow("k").flatMap(\.hits).count, 0)
    }

    func testSnippetsAreMarkedAndNothingSaidCanMarkThem() throws {
        XCTAssertEqual(YapSnippetHighlight.runs("a \u{2}b\u{3} c").map { "\($0.text)|\($0.isMatch)" }, ["a |false", "b|true", " c|false"])
        XCTAssertEqual(YapSnippetHighlight.plain("a \u{2}b\u{3} c"), "a b c")
        XCTAssertTrue(YapSnippetHighlight.runs("").isEmpty)
        let text = YapSnippetHighlight.attributed("a \u{2}b\u{3}")
        XCTAssertEqual(String(text.characters), "a b")
        XCTAssertEqual(text.runs.filter { $0.foregroundColor != nil }.count, 1)
        try save(doc("a", [turn("t", "A \u{2}trick\u{3} with <b>marks</b> and pineapple", at: 1)]))
        let hit = try XCTUnwrap(index.searchNow("pineapple").first?.hits.first)
        XCTAssertEqual(YapSnippetHighlight.runs(hit.bodySnippet).filter(\.isMatch).map { String($0.text) }, ["pineapple"])
    }

    // MARK: Every day, to the turn

    func testATurnOnAnyDayIsFoundWithItsPlace() throws {
        for (offset, day) in ["2026-08-02", "2026-10-15", "2026-12-10"].enumerated() {
            try save(doc("m\(offset)", [
                turn("x\(offset)", "Good morning", at: 2, by: "YOU"),
                turn("y\(offset)", "The spare key is with the neighbour", at: 300),
                turn("z\(offset)", "See you, I have the key", at: 900, by: "YOU"),
            ], on: day))
        }
        let results = index.searchAmbientNow("spare key", calendar: Self.utc)
        XCTAssertEqual(results.total, 3)
        XCTAssertEqual(results.days.map { Self.iso.string(from: $0.day).prefix(10) }, ["2026-12-10", "2026-10-15", "2026-08-02"])
        let oldest = try XCTUnwrap(results.days.last?.hits.first)
        XCTAssertEqual(oldest.kind, .ambientTurn)
        XCTAssertEqual(oldest.sessionID, "m0")
        XCTAssertEqual(oldest.itemID, "y0")
        XCTAssertEqual(oldest.offset, 300)
        XCTAssertEqual(oldest.speaker, "Maya")
        XCTAssertEqual(oldest.timestamp, try XCTUnwrap(Self.iso.date(from: "2026-08-02T09:05:00Z")).timeIntervalSince1970)
        XCTAssertEqual(oldest.dayKey, YapSearchItems.dayKey(oldest.timestamp, calendar: .current))
        XCTAssertEqual(oldest.context, "", "its title only says when it was")
        XCTAssertEqual(
            index.searchAmbientNow("key", calendar: Self.utc).days.first?.hits.map(\.itemID), ["z2", "y2"], "newest first")
    }

    func testWhereAndWhenItWasSaid() throws {
        try save(doc("a", [turn("t1", "The redaction works", at: 60), turn("t2", "The redaction is slow", at: 1_800)]))
        let start = try XCTUnwrap(Self.iso.date(from: "2026-12-10T09:00:00Z")).timeIntervalSince1970
        let atTheOffice = [start...(start + 600)]
        XCTAssertEqual(
            index.searchAmbientNow("redaction at the office", during: (atTheOffice, "redaction")).days.flatMap(\.hits).map(\.itemID), ["t1"])
        let all = index.searchAmbientNow("office", during: (atTheOffice, "")).days.flatMap(\.hits)
        XCTAssertEqual(all.map(\.itemID), ["t1"])
        XCTAssertEqual(all.first?.bodySnippet, "The redaction works")
        XCTAssertEqual(index.searchAmbientNow("office", during: ([], "")).total, 0)
        // A visit that is not over, or has no beginning.
        for (spans, found) in [
            ([start...Double.infinity], ["t2", "t1"]), ([-Double.infinity...(start + 600)], ["t1"]),
            ([-Double.infinity...Double.infinity], ["t2", "t1"]), ([Double.infinity...Double.infinity], []),
        ] {
            XCTAssertEqual(index.searchAmbientNow("office", during: (spans, "")).days.flatMap(\.hits).map(\.itemID), found, "\(spans)")
            XCTAssertEqual(
                index.searchAmbientNow("office", during: (spans, "redaction")).days.flatMap(\.hits).map(\.itemID), found, "\(spans)")
        }
    }

    func testEveryKindIsFoundInItsOwnScope() throws {
        try save(doc("talk", [turn("t1", "Budget for the garden", at: 5)]))
        let meeting = doc("plan", [turn("t2", "The budget is fixed", at: 7)], ambient: false, title: "Budget review")
        try save(meeting)
        MeetingStore.saveMoments(
            [MeetingMoment(id: "q", timestampSeconds: 7, userNote: "budget is final")], in: MeetingStore.sessionDirectory(id: "plan", root: root))
        MeetingStore.saveNotes("Ask about the budget", in: MeetingStore.sessionDirectory(id: "plan", root: root))
        reconcile()
        index.update(YapSearchItems.people) { _ in
            YapSearchItems.people([.init(id: "p1", name: "Maya Budgetova", role: "Finance")], meetings: ["maya budgetova": 2])
        }
        let entry = HistoryEntry(
            at: "2026-12-11T08:00:00Z", text: "Send the budget to Sam", raw: "send budget", audioSeconds: 1, transcribeMs: 1, delivery: "pasted")
        index.write([try XCTUnwrap(YapSearchItems.dictation(entry))], as: YapSearchItems.history)
        index.update(YapSearchItems.photos) { [self] _ in [picture("BOARD", "Budget board", session: nil)] }

        let sections = index.searchNow("budget")
        XCTAssertEqual(sections.map(\.scope), [.ambient, .meetings, .visuals, .dictations, .people])
        XCTAssertEqual(sections.first { $0.scope == .meetings }?.total, 3)
        XCTAssertEqual(sections.first { $0.scope == .meetings }?.hits.first?.kind, .sessionMeta, "the one called that comes first")
        XCTAssertEqual(Set(sections.first { $0.scope == .meetings }?.hits.map(\.kind) ?? []), [.meetingTurn, .sessionMeta, .bookmark])
        for scope in YapSearchScope.allCases where scope != .all {
            let found = index.searchNow("budget", scope: scope).flatMap(\.hits)
            XCTAssertFalse(found.isEmpty, scope.rawValue)
            XCTAssertTrue(found.allSatisfy { scope == .ambient ? $0.isAmbient : $0.scope == scope }, scope.rawValue)
        }
        XCTAssertEqual(index.searchNow("finance", scope: .people).first?.hits.first?.itemID, "p1")
        XCTAssertEqual(index.searchNow("whiteboard").map(\.scope), [.visuals])
        XCTAssertEqual(index.searchNow("dec 10", scope: .meetings).first?.hits.first?.kind, .sessionMeta, "by its date")
    }

    private func picture(_ id: String, _ caption: String, session: String?, at time: String = "2026-12-10T09:10:00Z") -> YapSearchItem {
        YapSearchItem(
            uid: "vis:p-\(id)", kind: .visual, isAmbient: true, sessionID: session, itemID: "p-\(id)", dayKey: "2026-12-10",
            timestamp: Self.iso.date(from: time)!.timeIntervalSince1970, title: caption, subtitle: "Whiteboard", body: "Whiteboard")
    }

    /// Two words said in different turns still find the session, as they did when it was one long text.
    func testWordsInDifferentTurnsFindTheirSession() throws {
        try save(doc("a", [turn("t1", "The roadmap is long", at: 5), turn("t2", "Lunch is at noon", at: 60)], ambient: false))
        try save(doc("b", [turn("t1", "The roadmap is short", at: 5)], on: "2026-12-12", ambient: false))
        let library = MeetingSearchIndex(index: index)
        XCTAssertEqual(library.search(query: "roadmap"), ["b", "a"], "newest first")
        XCTAssertEqual(library.search(query: "roadmap lunch"), ["a"])
        XCTAssertEqual(library.search(query: "roadmap", limit: 1), ["b"])
        XCTAssertEqual(index.searchNow("roadmap lunch").flatMap(\.hits).map(\.sessionID), ["a"])
        XCTAssertEqual(library.search(query: "roadmap dinner"), [])
    }

    // MARK: Kept out

    func testWhatWasMutedPausedOrUnfinishedIsNeverIndexed() throws {
        var muted = turn("m", "xylophone from a muted peer", at: 5)
        muted.isPeerMutedRedaction = true
        var unfinished = turn("u", "xylophone not done", at: 10)
        unfinished.isProvisional = true
        let pause = MeetingPauseEvent(
            pausedBy: "Raj", pausedAtSessionSeconds: 100, pausedAt: "2026-12-10T09:01:40Z", resumedAtSessionSeconds: 200)
        try save(doc("a", [
            muted, unfinished, turn("p", "xylophone while paused", at: 98), turn("ok", "Back to the piano", at: 201),
        ], pauses: [pause]))
        XCTAssertEqual(index.searchNow("xylophone").count, 0)
        XCTAssertNil(bytes().range(of: Data("xylophone".utf8)))
        XCTAssertEqual(bodies("piano").count, 1)
    }

    func testASealedMomentIsNeverIndexed() throws {
        let talk = doc("sealed", [turn("t", "The xylophone merger", at: 5)])
        MeetingSearchIndex.testIndex = nil
        let folder = try save(talk)
        _ = try AmbientVault.sealSession(in: folder, doc: talk, backend: SoftwareVaultBackend())
        MeetingSearchIndex.testIndex = (root, MeetingSearchIndex(index: index))
        // By every way in: a save that was still on its way, a record that does not know it yet, the library.
        index.upsertSession(talk, in: folder)
        var record = MeetingStore.summaryRecord(for: talk, directoryPath: folder.path)
        XCTAssertFalse(record.isEncrypted)
        index.upsertSession(record, body: "xylophone")
        reconcile()
        let done = expectation(description: "read")
        index.reconcile([record]) { done.fulfill() }
        wait(for: [done], timeout: 10)
        record.isEncrypted = true
        record.directoryPath = "/nonexistent"
        index.upsertSession(record, body: "xylophone")
        XCTAssertEqual(index.searchNow("xylophone").count, 0)
        XCTAssertEqual(index.rowCount(), 0)
        XCTAssertNil(bytes().range(of: Data("xylophone".utf8)))
    }

    func testSealingTakesEverythingOfAMomentOutAtOnce() throws {
        let talk = doc("talk", [turn("t1", "The xylophone merger", at: 5), turn("t2", "Goodbye xylophone", at: 900)])
        let folder = try save(talk)
        MeetingStore.saveMoments([MeetingMoment(id: "q", timestampSeconds: 5, sourceQuote: "xylophone quote")], in: folder)
        try save(doc("other", [turn("t1", "Another xylophone, on another day", at: 5)], on: "2026-12-20"))
        reconcile()
        index.update(YapSearchItems.photos) { [self] _ in
            [picture("IN", "xylophone slide", session: "talk"), picture("LOOSE", "xylophone board", session: nil),
             picture("LATER", "xylophone poster", session: nil, at: "2026-12-20T18:00:00Z")]
        }
        index.write([YapSearchItem(
            uid: "cue:1", kind: .bookmark, isAmbient: true, sessionID: "talk", itemID: "c-1",
            timestamp: Self.iso.date(from: "2026-12-10T09:01:00Z")!.timeIntervalSince1970, title: "xylophone rang")], as: YapSearchItems.cues)
        XCTAssertEqual(index.searchAmbientNow("xylophone").total, 8)
        let shown = index.searchAmbientNow("xylophone").days.flatMap(\.hits)

        _ = try AmbientVault.sealSession(in: folder, doc: talk, backend: SoftwareVaultBackend())
        XCTAssertEqual(
            Set(index.searchAmbientNow("xylophone").days.flatMap(\.hits).map(\.uid)), ["at:other:t1", "vis:p-LATER"],
            "with what was taken meanwhile and names no moment")
        XCTAssertEqual(Set(index.readable(shown).map(\.uid)).intersection(["at:talk:t1", "vis:p-IN", "cue:1"]), [], "nor from the screen")
        XCTAssertEqual(index.rowCount(session: "talk"), 0)
        XCTAssertNil(bytes().range(of: Data("merger".utf8)), "off the disk, the log and the word list too")
        XCTAssertNil(bytes().range(of: Data("Goodbye".utf8)))

        // The library, which still says it is open, does not bring it back.
        let done = expectation(description: "read")
        index.reconcile([MeetingStore.summaryRecord(for: talk, directoryPath: folder.path)]) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(index.rowCount(session: "talk"), 0)
    }

    /// Sealed by another process: nobody told this index.
    func testASessionSealedOnDiskIsNotReturned() throws {
        let folder = try save(doc("talk", [turn("t", "The xylophone merger", at: 5)]))
        XCTAssertEqual(index.searchNow("xylophone").count, 1)
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: folder))
        XCTAssertEqual(index.searchNow("xylophone").count, 0)
        XCTAssertEqual(index.searchAmbientNow("xylophone").total, 0)
        XCTAssertEqual(MeetingSearchIndex(index: index).search(query: "xylophone"), [])
        index.waitForWrites()
        XCTAssertEqual(index.rowCount(session: "talk"), 0, "and its rows are gone")
    }

    func testForgettingAndDeletingAreImmediate() throws {
        try save(doc("a", [turn("t", "The xylophone merger", at: 5)]))
        try save(doc("b", [turn("t", "The xylophone merger", at: 5)], ambient: false))
        XCTAssertEqual(index.searchNow("xylophone").count, 2)
        MeetingRetentionManager.permanentlyDeleteSession(id: "a", root: root)
        XCTAssertEqual(index.searchNow("xylophone").map(\.scope), [.meetings])
        try MeetingStore.deleteSession(id: "b", root: root, activeSessionId: "")
        XCTAssertEqual(index.searchNow("xylophone").count, 0)
        XCTAssertNil(bytes().range(of: Data("merger".utf8)))
    }

    /// Whole days with the vault on: no picture, cue or person, and nobody has to say so first.
    func testUntilTheVaultIsKnownToBeOffItCountsAsOn() throws {
        try save(doc("a", [turn("t", "Maya has the xylophone", at: 5)]))
        index.write([picture("P", "Maya's board", session: nil)], as: YapSearchItems.photos)
        index.write(YapSearchItems.people([.init(id: "p1", name: "Maya")], meetings: [:]), as: YapSearchItems.people)
        XCTAssertEqual(index.searchNow("maya").map(\.scope), [.ambient, .visuals, .people])
        let shown = index.searchNow("maya").flatMap(\.hits)
        index.setVaultLocked(true)
        XCTAssertEqual(index.searchNow("maya").map(\.scope), [.ambient])
        XCTAssertEqual(index.searchNow("maya", scope: .people), [])
        XCTAssertEqual(index.readable(shown).map(\.kind), [.ambientTurn], "nor what is on screen")
        let fresh = YapGlobalSearchIndex(databaseURL: index.databaseURL, sessionsRoot: root)
        defer { fresh.close() }
        XCTAssertEqual(fresh.searchNow("maya").map(\.scope), [.ambient])
    }

    func testNothingIsFoundWhileItIsBeingSealedOrForgotten() throws {
        try save(doc("a", [turn("t", "xylophone one", at: 5)]))
        try save(doc("b", [turn("t", "xylophone two", at: 5)], ambient: false))
        index.withhold(["a"])
        XCTAssertEqual(index.searchNow("xylophone").map(\.scope), [.meetings])
        index.release(["a"])
        index.withhold(nil)
        XCTAssertEqual(index.searchNow("xylophone").map(\.scope), [.meetings])
        XCTAssertEqual(index.searchAmbientNow("xylophone").total, 0)
        index.release(nil)
        XCTAssertEqual(index.searchNow("xylophone").count, 2, "it could not be done, and is as readable as before")
    }

    /// The library's list of sessions, and the search across turns, follow the rules of the rest.
    func testSessionsFollowTheSameRules() throws {
        let talk = try save(doc("a", [turn("t", "xylophone one", at: 5)]))
        MeetingStore.saveMoments([MeetingMoment(id: "q", timestampSeconds: 5, userNote: "marimba")], in: talk)
        let plan = try save(doc("b", [turn("t", "xylophone two", at: 5)], ambient: false))
        MeetingStore.saveMoments([MeetingMoment(id: "q", timestampSeconds: 5, userNote: "marimba")], in: plan)
        reconcile()
        func sessions(_ text: String) -> Set<String> { Set(index.sessionIDs(matching: text, limit: 10)) }
        XCTAssertEqual(sessions("xylophone"), ["a", "b"])
        XCTAssertEqual(sessions("marimba"), ["a", "b"])

        index.withhold(nil)
        XCTAssertEqual(sessions("xylophone"), ["b"], "all of Ambient is being sealed")
        XCTAssertEqual(sessions("marimba"), ["b"])
        index.release(nil)
        index.withhold(["b"])
        XCTAssertEqual(sessions("xylophone"), ["a"])
        index.release(["b"])

        index.setVaultLocked(true)
        XCTAssertEqual(sessions("marimba"), ["b"], "what was saved in Ambient is shut away")
        XCTAssertEqual(sessions("xylophone marimba"), ["b"], "also as one word of several")
        XCTAssertEqual(index.searchNow("one marimba"), [])
        XCTAssertEqual(sessions("xylophone"), ["a", "b"])
        index.setVaultLocked(false)
        XCTAssertEqual(index.searchNow("one marimba").flatMap(\.hits).map(\.uid), ["mm:a"])

        // Deleted behind the back of the index.
        try fm.removeItem(at: talk)
        XCTAssertEqual(sessions("xylophone"), ["b"])
        XCTAssertEqual(sessions("marimba"), ["b"])
    }

    /// The list that was read may be a part of what there is.
    func testASealedSessionThatIsNotOnTheListIsTakenOut() throws {
        let sealed = try save(doc("sealed", [turn("t", "The xylophone merger", at: 5)]))
        try save(doc("open", [turn("t", "The xylophone lesson", at: 5)]))
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: sealed))
        XCTAssertGreaterThan(index.rowCount(session: "sealed"), 0)
        let done = expectation(description: "read")
        index.reconcile([]) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(index.rowCount(session: "sealed"), 0)
        XCTAssertGreaterThan(index.rowCount(session: "open"), 0, "only not on the list yet")
        XCTAssertNil(bytes().range(of: Data("merger".utf8)))
    }

    /// Locked, covered or deleted: what is on screen has the old words, though nothing names a session.
    func testAPictureThatIsWithdrawnLeavesTheScreen() throws {
        index.write([picture("P", "xylophone board", session: nil), picture("Q", "xylophone poster", session: nil)], as: YapSearchItems.photos)
        let shown = index.searchNow("xylophone").flatMap(\.hits)
        XCTAssertEqual(shown.count, 2)
        index.removeVisualsSync(ids: ["P"])
        XCTAssertEqual(index.readable(shown).map(\.itemID), ["p-Q"])
        XCTAssertEqual(index.searchNow("xylophone").flatMap(\.hits).map(\.itemID), ["p-Q"])
        // What is left of its words is indexed again. That may be shown, and the old hit still not.
        index.write([picture("P", "board", session: nil), picture("Q", "xylophone poster", session: nil)], as: YapSearchItems.photos)
        XCTAssertEqual(index.readable(index.searchNow("board").flatMap(\.hits)).map(\.itemID), ["p-P"])
        XCTAssertEqual(index.readable(shown).map(\.itemID), ["p-Q"])
    }

    /// "Forget the last hour": cues that name no session, and loops, go for when they were.
    func testForgettingATimeTakesCuesAndLoopsOutAtOnce() throws {
        let cues = root.appendingPathComponent("cues.json"), loops = root.appendingPathComponent("loops.json")
        let now = Date()
        func cue(_ title: String, secondsAgo: Double) {
            AmbientTimelineStore.recordCue(
                AmbientAlertEvent(kind: .roomSound, symbol: "bell", title: title, detail: "", at: now.addingTimeInterval(-secondsAgo)),
                sessionId: nil, in: cues)
        }
        cue("xylophone lately", secondsAgo: 300)
        cue("xylophone yesterday", secondsAgo: 86_400)
        AmbientOpenLoopStore.save([300, 86_400].map { ago in
            AmbientOpenLoop(
                id: "l\(ago)", text: "Return the xylophone \(ago)", withSpeaker: nil, sessionId: "elsewhere", sessionTitle: "", timestampSeconds: 1,
                createdAt: Self.iso.string(from: now.addingTimeInterval(-Double(ago))), completed: false)
        }, to: loops)
        // As the feed hands them over, and as it still would before it hears that they are gone.
        let heard = YapSearchItems.cues(AmbientTimelineStore.loadCues(from: cues), moments: [], isClosed: { _ in false })
        let open = YapSearchItems.loops(AmbientOpenLoopStore.load(from: loops), isAmbient: { _ in true }, isClosed: { _ in false })
            .map { item in var item = item; item.sessionID = nil; return item }
        XCTAssertEqual([heard.count, open.count], [2, 2])
        func feed() {
            index.write(heard, as: YapSearchItems.cues)
            index.write(open, as: YapSearchItems.loops)
        }
        feed()
        let shown = index.searchNow("xylophone").flatMap(\.hits)
        XCTAssertEqual(shown.count, 4)

        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: .init(
                meetingsRoot: root, cuesURL: cues, loopsURL: loops, mediaRoot: root.appendingPathComponent("media"),
                homeCoversDir: root.appendingPathComponent("covers"), agentContextURL: root.appendingPathComponent("recent.md"),
                attachmentsRoot: root.appendingPathComponent("attachments")))
        let done = expectation(description: "forgotten")
        controller.forget(.lastHour) { _ in done.fulfill() }
        wait(for: [done], timeout: 20)
        let left: Set = ["l-l86400", heard.first { $0.title.hasSuffix("yesterday") }!.itemID]
        XCTAssertEqual(index.rowCount(), 2, "before anybody was told")
        XCTAssertNil(bytes().range(of: Data("lately".utf8)))
        XCTAssertEqual(Set(index.searchNow("xylophone").flatMap(\.hits).map(\.itemID)), left)
        XCTAssertEqual(Set(index.readable(shown).map(\.itemID)), left, "nor on screen")
        feed()
        XCTAssertEqual(index.rowCount(), 2, "and a list from before does not bring them back")

        // `yap ambient forget`, with no app running.
        cue("xylophone again", secondsAgo: 60)
        index.write(YapSearchItems.cues(AmbientTimelineStore.loadCues(from: cues), moments: [], isClosed: { _ in false }), as: YapSearchItems.cues)
        XCTAssertEqual(index.rowCount(), 3)
        AmbientOfflineForget.run(
            window: .lastHour, root: root, loopsURL: loops, cuesURL: cues, agentContextURL: root.appendingPathComponent("recent.md"),
            mediaRoot: root.appendingPathComponent("media"), homeCovers: root.appendingPathComponent("covers"),
            attachmentsRoot: root.appendingPathComponent("attachments"))
        XCTAssertEqual(index.rowCount(), 2)
    }

    /// The switch alone, whether or not this Mac has a Secure Enclave, as for the voices beside it.
    func testTheSwitchAloneLocksTheSearch() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        let app = try String(contentsOf: sources.appendingPathComponent("App.swift"), encoding: .utf8)
        let tell = try XCTUnwrap(app.components(separatedBy: "private func tellSearchOfAmbientVault() {").last?.components(separatedBy: "\n    }").first)
        XCTAssertTrue(tell.contains("setVaultLocked(config.ambientEncryptWithSecureEnclave)"))
        XCTAssertFalse(tell.contains("isHardwareAvailable"))
    }

    func testPicturesCuesAndLoopsOfASealedMomentAreLeftOut() throws {
        var sealed = MeetingStore.summaryRecord(for: doc("s", []), directoryPath: "/nonexistent/s")
        sealed.isEncrypted = true
        let moments = AmbientTimelineStore.moments(from: [sealed])
        func date(_ text: String) -> Date { Self.iso.date(from: text)! }
        func photo(_ id: String, session: String? = nil, meeting: String? = nil, at time: String) -> AmbientSyncedPhoto {
            AmbientSyncedPhoto(
                id: id, momentId: nil, capturedAt: date(time), receivedAt: date(time), kind: .whiteboard, dateKey: "", caption: id,
                ocrText: nil, attachedTo: "ambient", sessionId: session, imageURL: root.appendingPathComponent("\(id).jpg"), bytes: 1,
                meetingId: meeting)
        }
        try Data().write(to: root.appendingPathComponent(".LOCKED.vault.json"))
        let photos = YapSearchItems.photos(
            ambient: [
                photo("NAMED", session: "s", at: "2026-12-11T12:00:00Z"), photo("DURING", at: "2026-12-10T09:30:00Z"),
                photo("LOCKED", at: "2026-12-11T12:00:00Z"), photo("FREE", at: "2026-12-11T12:00:00Z"),
            ],
            meetings: [photo("MEETING", meeting: "m", at: "2026-12-10T09:30:00Z")], moments: moments, isClosed: { $0 == "s" })
        XCTAssertEqual(photos.map(\.itemID), ["p-FREE", "p-MEETING"])
        XCTAssertEqual(photos.map(\.isAmbient), [true, false])

        func cue(_ id: String, session: String?, at time: String) -> AmbientTimelineCue {
            AmbientTimelineCue(id: id, kind: "doorKnock", symbol: "door", title: "Knock", detail: "", at: date(time), sessionId: session, confidence: nil)
        }
        XCTAssertEqual(YapSearchItems.cues(
            [cue("1", session: "s", at: "2026-12-11T12:00:00Z"), cue("2", session: nil, at: "2026-12-10T09:30:00Z"),
             cue("3", session: nil, at: "2026-12-11T12:00:00Z")], moments: moments, isClosed: { $0 == "s" }).map(\.itemID), ["c-3"])

        func loop(_ id: String, _ session: String) -> AmbientOpenLoop {
            AmbientOpenLoop(id: id, text: "Call", withSpeaker: nil, sessionId: session, sessionTitle: "", timestampSeconds: 1,
                            createdAt: "2026-12-10T09:00:00Z", completed: false)
        }
        XCTAssertEqual(YapSearchItems.loops(
            [loop("1", "s"), loop("2", "x")], isAmbient: { _ in true }, isClosed: { $0 == "s" }).map(\.itemID), ["l-2"])
    }

    // MARK: Little by little

    func testOnlyWhatChangedIsWritten() throws {
        var talk = doc("a", [turn("t1", "First words", at: 5), turn("t2", "Second words", at: 20)])
        try save(talk)
        let rows = index.rowCount()
        talk.segments.append(turn("t3", "Third words with a xylophone", at: 40))
        try save(talk)
        XCTAssertEqual(index.rowCount(), rows + 1)
        XCTAssertEqual(index.searchNow("xylophone").count, 1)
        // Cut again, as when somebody mutes themselves for the last minutes.
        talk.segments.removeLast()
        talk.segments[1].text = "Second thoughts"
        try save(talk)
        XCTAssertEqual(index.searchNow("xylophone").count, 0)
        XCTAssertNil(bytes().range(of: Data("xylophone".utf8)))
        XCTAssertEqual(bodies("second").count, 1)
        XCTAssertEqual(bodies("second"), ["Second thoughts"])
        // A new name for a speaker reaches every turn.
        talk.speakerRenames["S1"] = "Priyanka"
        try save(talk)
        XCTAssertEqual(index.searchNow("priyanka", scope: .ambient).first?.total, 2)
        XCTAssertEqual(index.searchNow("maya").count, 0)
    }

    /// The words of a save that is still waiting to be written are held to that save already.
    func testATurnThatWasJustCutIsNotFoundWhileTheIndexIsBusy() throws {
        var talk = doc("a", [turn("t1", "Keep this xylophone", at: 5), turn("t2", "Cut this xylophone", at: 20)])
        let folder = try save(talk)
        index.writesInBackground = true
        let busy = DispatchSemaphore(value: 0)
        index.update("test") { _ in busy.wait(); return [] }
        talk.segments.removeLast()
        index.upsertSession(talk, in: folder)
        XCTAssertEqual(index.searchNow("xylophone").flatMap(\.hits).map(\.itemID), ["t1"])
        busy.signal()
        index.waitForWrites()
        XCTAssertEqual(index.searchNow("xylophone").first?.total, 1)
    }

    func testSavesInTheBackgroundEndWithTheNewest() throws {
        index.writesInBackground = true
        var talk = doc("a", [])
        for number in 0..<40 {
            talk.segments.append(turn("t\(number)", "Line number\(number)", at: Double(number * 5)))
            try save(talk)
        }
        // Once for what waits, and once for what came while that was being written.
        for _ in 0..<3 { index.waitForWrites() }
        XCTAssertEqual(index.rowCount(session: "a"), 41)
        XCTAssertEqual(bodies("number39").count, 1)
    }

    func testTheLibraryIsReadOnceAndThenOnlyWhatChanged() throws {
        MeetingSearchIndex.testIndex = nil
        for number in 0..<60 { try save(doc("s\(number)", [turn("t", "Talk number\(number)", at: 5)])) }
        XCTAssertFalse(index.isComplete)
        reconcile()
        XCTAssertTrue(index.isComplete)
        XCTAssertEqual(index.rowCount(), 120)
        let written = index.pragma("data_version"), size = bytes()
        reconcile()
        XCTAssertEqual(index.pragma("data_version"), written)
        XCTAssertEqual(bytes().count, size.count, "nothing is written when nothing changed")

        // Changed, deleted and new since, without a word to the index.
        try save(doc("s1", [turn("t", "A xylophone now", at: 5)]))
        try fm.removeItem(at: MeetingStore.sessionDirectory(id: "s2", root: root))
        try save(doc("new", [turn("t", "Brand new xylophone", at: 5)]))
        reconcile()
        XCTAssertEqual(Set(index.searchNow("xylophone").flatMap(\.hits).map(\.sessionID)), ["s1", "new"])
        XCTAssertEqual(index.rowCount(session: "s2"), 0)
        // One made after the list was read is not taken for a deleted one.
        let older = records().filter { $0.id != "new" }
        let done = expectation(description: "read")
        index.reconcile(older) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertGreaterThan(index.rowCount(session: "new"), 0)
        // It is all there the next time Yap starts.
        index.close()
        XCTAssertEqual(index.searchNow("number7").count, 1)
        XCTAssertTrue(index.isComplete)
    }

    func testDictationsFollowTheirFile() throws {
        let url = root.appendingPathComponent("history.jsonl")
        YapGlobalSearchIndex.testHistory = (url, index)
        index.writesInBackground = true
        func said(_ text: String) -> String {
            History.append(text: text, raw: nil, audioSeconds: 1, transcribeMs: 1, delivery: "pasted", to: url)
        }
        _ = said("Buy a xylophone")
        let at = said("Call the plumber")
        index.waitForWrites()
        XCTAssertEqual(index.searchNow("xylophone").map(\.scope), [.dictations])
        // Tagged afterwards, which writes the whole file anew.
        History.updateTags(at: at, text: "Call the plumber", speaker: "Priyanka", isYou: false, in: url)
        index.waitForWrites()
        XCTAssertEqual(index.searchNow("priyanka").first?.total, 1)
        XCTAssertEqual(index.rowCount(), 2)
        // Somebody else after all: the same dictation, and the first name is off the disk too.
        History.updateTags(at: at, text: "Call the plumber", speaker: "Nikhil", isYou: false, in: url)
        index.waitForWrites()
        XCTAssertEqual(index.searchNow("nikhil").first?.total, 1)
        XCTAssertEqual(index.rowCount(), 2)
        XCTAssertNil(bytes().range(of: Data("Priyanka".utf8)))
        let shown = index.searchNow("xylophone").flatMap(\.hits)
        let entry = try XCTUnwrap(History.entries(from: url).last)
        XCTAssertEqual(index.searchNow("xylophone").first?.hits.first?.itemID, entry.id)
        History.delete(entry, at: url)
        XCTAssertEqual(index.searchNow("xylophone").count, 0, "before delete returns")
        XCTAssertEqual(index.readable(shown), [], "nor on screen")
        XCTAssertNil(bytes().range(of: Data("xylophone".utf8)))
        index.waitForWrites()
        XCTAssertEqual(index.rowCount(), 1)
        let last = index.searchNow("plumber").flatMap(\.hits)
        XCTAssertEqual(index.readable(last).count, 1)
        History.clear(at: url)
        XCTAssertEqual(index.readable(last), [])
        XCTAssertEqual(index.searchNow("plumber").count, 0)
        XCTAssertEqual(index.rowCount(), 0)
    }

    // MARK: The file

    func testTheFileIsPrivateAndTheOldIndexIsGone() throws {
        index.close()
        try? fm.removeItem(at: index.databaseURL)
        let old = root.appendingPathComponent("meetings.sqlite")
        try Data("xylophone".utf8).write(to: old)
        try save(doc("a", [turn("t", "Hello there", at: 5)]))
        XCTAssertFalse(fm.fileExists(atPath: old.path), "nobody would take a sealed session out of it")
        XCTAssertEqual(index.pragma("journal_mode"), "wal")
        XCTAssertEqual(index.pragma("user_version"), "1")
        XCTAssertEqual(index.pragma("secure_delete"), "1")
        for suffix in ["", "-wal", "-shm"] {
            let mode = try fm.attributesOfItem(atPath: index.databaseURL.path + suffix)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, suffix)
        }
        XCTAssertEqual(try fm.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try index.databaseURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testADamagedFileIsMadeAgain() throws {
        try save(doc("a", [turn("t", "The xylophone merger", at: 5)]))
        index.close()
        for suffix in ["-wal", "-shm"] { try? fm.removeItem(atPath: index.databaseURL.path + suffix) }
        try Data((0..<20_000).map { _ in UInt8.random(in: 0...255) }).write(to: index.databaseURL)
        XCTAssertEqual(index.searchNow("xylophone").count, 0)
        XCTAssertFalse(index.isComplete)
        reconcile()
        XCTAssertEqual(index.searchNow("xylophone").count, 1)
    }

    /// Damaged while it is in use: whoever reads first notices, also when it is the library.
    func testDamageThatTheLibraryFindsIsRepaired() throws {
        for number in 0..<30 { try save(doc("s\(number)", [turn("t", "The xylophone merger \(number)", at: 5)])) }
        reconcile()
        index.close()
        XCTAssertGreaterThan(index.rowCount(), 0, "open to write, and nothing was read yet")
        let file = try FileHandle(forWritingTo: index.databaseURL)
        let size = try file.seekToEnd()
        try file.seek(toOffset: 4_096)
        try file.write(contentsOf: Data(repeating: 0xFF, count: Int(size) - 4_096))
        try file.close()
        let again = expectation(forNotification: YapGlobalSearchIndex.didStartOver, object: index)
        XCTAssertEqual(index.sessionIDs(matching: "xylophone", limit: 10), [])
        wait(for: [again], timeout: 10)
        XCTAssertFalse(index.isComplete)
        reconcile()
        XCTAssertEqual(index.sessionIDs(matching: "xylophone", limit: 100).count, 30)
    }

    func testATestNeverOpensTheRealIndex() {
        XCTAssertEqual(YapGlobalSearchIndex.shared.rowCount(), 0)
        XCTAssertFalse(YapGlobalSearchIndex.shared.isComplete)
        XCTAssertEqual(YapGlobalSearchIndex.shared.searchNow("anything").count, 0)
    }

    // MARK: Going there

    @MainActor
    func testAHitOpensTheVeryTurn() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        let open = MeetingStore.summaryRecord(for: doc("talk", []), directoryPath: "/nonexistent/talk")
        var sealed = MeetingStore.summaryRecord(for: doc("sealed", []), directoryPath: "/nonexistent/sealed")
        sealed.isEncrypted = true
        let plan = MeetingStore.summaryRecord(for: doc("plan", [], ambient: false), directoryPath: "/nonexistent/plan")
        store.setPreviewAmbient(sessions: [open, sealed, plan], cues: [], loops: [], snapshot: .init())
        func hit(_ kind: YapSearchKind, _ item: String, session: String? = nil, ambient: Bool = false) -> YapSearchHit {
            YapSearchHit(
                uid: item, kind: kind, isAmbient: ambient, sessionID: session, itemID: item, dayKey: "", timestamp: 1_765_357_200,
                offset: 42, speaker: "", title: "", subtitle: "", context: "", bodySnippet: "", titleSnippet: "", speakerSnippet: "")
        }
        store.jump(to: hit(.ambientTurn, "t9", session: "talk", ambient: true))
        let jump = try XCTUnwrap(store.pendingAmbientJump)
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertEqual([jump.sessionId, jump.segmentId], ["talk", "t9"])
        XCTAssertEqual(jump.timestampSeconds, 42)
        XCTAssertTrue(jump.openFocusedView)
        XCTAssertFalse(jump.autoplay)

        store.pendingAmbientJump = nil
        store.selectedTab = .history
        store.jump(to: hit(.ambientTurn, "t1", session: "sealed", ambient: true))
        XCTAssertNil(store.pendingAmbientJump, "it would ask for Touch ID")
        XCTAssertEqual(store.selectedTab, .history)

        store.jump(to: hit(.meetingTurn, "t3", session: "plan"))
        XCTAssertEqual(store.selectedTab, .home)
        XCTAssertEqual(store.pendingMeetingJump?.segmentId, "t3")
        XCTAssertEqual(store.pendingMeetingJump?.autoplay, false)

        store.jump(to: hit(.visual, "p-BOARD", ambient: true))
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertEqual(store.ambientNavigation.pendingDayJump?.visualID, "p-BOARD")
        store.jump(to: hit(.dictation, "2026-Buy"))
        XCTAssertEqual(store.selectedTab, .history)
        XCTAssertEqual(store.pendingHistoryJump, "2026-Buy")
        store.jump(to: hit(.person, "p1"))
        XCTAssertEqual(store.selectedTab, .people)
        XCTAssertEqual(store.pendingPersonJump, "p1")
    }

    @MainActor
    private func eventually(_ what: String, _ condition: () -> Bool, line: UInt = #line) {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    @MainActor
    func testThePanelByKeyboard() throws {
        for day in 1...7 {
            try save(doc("a\(day)", [turn("t", "The spare key, day \(day)", at: 5)], on: "2026-12-0\(day)"))
        }
        try save(doc("plan", [turn("t", "The key result", at: 5)], ambient: false))
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(sessions: records(), cues: [], loops: [], snapshot: .init())
        let model = YapGlobalSearchModel(index: index)
        model.attach(to: store)
        model.toggle()
        XCTAssertTrue(model.isPresented)
        for text in ["k", "ke", "key"] { model.query = text }
        eventually("an answer to the last one typed") { model.answered == "key" }
        XCTAssertEqual(model.sections.map(\.scope), [.ambient, .meetings])
        XCTAssertEqual(model.sections.map(\.total), [7, 1])
        XCTAssertEqual(model.hits.count, 6)
        XCTAssertEqual(model.selection, model.hits.first?.uid)
        model.move(by: -1)
        XCTAssertEqual(model.selection, model.hits.first?.uid)
        for _ in 0..<9 { model.move(by: 1) }
        XCTAssertEqual(model.selected?.sessionID, "plan")
        model.stepScope(by: 1)
        XCTAssertEqual(model.scope, .ambient)
        eventually("the whole of Ambient") { model.hits.count == 7 }
        model.stepScope(by: -2)
        XCTAssertEqual(model.scope, .people)
        eventually("nobody") { model.hits.isEmpty }
        model.scope = .all
        eventually("all again") { model.hits.count == 6 }

        // Forgotten while it is on screen: gone in this same turn of the run loop.
        let first = try XCTUnwrap(model.hits.first?.sessionID)
        MeetingRetentionManager.permanentlyDeleteSession(id: first, root: root)
        XCTAssertFalse(model.hits.contains { $0.sessionID == first })

        model.escape()
        XCTAssertEqual(model.query, "")
        XCTAssertTrue(model.hits.isEmpty)
        XCTAssertTrue(model.isPresented)
        model.query = "result"
        eventually("the meeting") { model.answered == "result" }
        model.choose()
        XCTAssertFalse(model.isPresented)
        XCTAssertEqual(store.pendingMeetingJump?.meetingId, "plan")
        XCTAssertEqual(model.recent, ["result"])
        model.open()
        model.escape()
        XCTAssertFalse(model.isPresented)
    }

    /// ⌘F: what may not be shown any more is off the screen in the same turn of the run loop.
    @MainActor
    func testTheAmbientSearchLetsGoAtOnce() throws {
        try save(doc("a", [turn("t", "The xylophone", at: 5)]))
        index.write([picture("P", "xylophone board", session: nil), picture("Q", "xylophone poster", session: nil)], as: YapSearchItems.photos)
        index.write([YapSearchItem(
            uid: "cue:1", kind: .bookmark, isAmbient: true, itemID: "c-1", timestamp: 1_765_357_200, title: "xylophone rang")],
            as: YapSearchItems.cues)
        let away = PassthroughSubject<Void, Never>()
        let model = YapAmbientSearchModel(index: index, away: away.eraseToAnyPublisher())
        func find() {
            Task { await model.find("xylophone", during: nil, calendar: .current, generation: 0) }
            eventually("an answer") { model.found != nil }
        }
        func shown() -> Set<String> { Set(model.shown(at: 0)?.days.flatMap(\.hits).map(\.itemID) ?? []) }
        find()
        XCTAssertEqual(shown(), ["t", "p-P", "p-Q", "c-1"])
        var before = model.revision

        // A picture is locked or covered: only that one, and the page asks again.
        index.removeVisualsSync(ids: ["P"])
        XCTAssertEqual(shown(), ["t", "p-Q", "c-1"])
        XCTAssertEqual(model.found?.results.total, 3)
        XCTAssertGreaterThan(model.revision, before)

        // The vault is turned on: no picture, no cue, and no wait for another answer.
        before = model.revision
        index.setVaultLocked(true)
        XCTAssertEqual(shown(), ["t"])
        XCTAssertGreaterThan(model.revision, before)
        index.setVaultLocked(false)

        // Said on another thread, it goes as soon as this one is free.
        DispatchQueue.global().async { [index] in index!.withhold(nil) }
        eventually("all of it is gone") { shown().isEmpty }
        index.release(nil)

        // Nobody is in front of the Mac: the answer goes, and one that is on its way is not taken.
        find()
        var closed = 0
        let watch = model.left.sink { closed += 1 }
        let late = Task { await model.find("xylophone", during: nil, calendar: .current, generation: 0) }
        away.send()
        XCTAssertNil(model.found)
        XCTAssertEqual(closed, 1)
        late.cancel()
        // With no search open nothing is asked again.
        before = model.revision
        index.removeVisualsSync(ids: ["Q"])
        XCTAssertEqual(model.revision, before)
        withExtendedLifetime(watch) {}
    }

    /// Asleep, locked, or somebody else's session.
    func testWhenNobodyMayBeInFrontOfTheMac() {
        let workspace = NotificationCenter(), distributed = NotificationCenter()
        var count = 0
        let watch = YapSearchAway.publisher(workspace: workspace, distributed: distributed).sink {
            XCTAssertTrue(Thread.isMainThread)
            count += 1
        }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        let end = Date().addingTimeInterval(5)
        while count < 4, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(count, 4)
        withExtendedLifetime(watch) {}
    }

    /// The Ambient tab itself: its search asks, lets go, and closes when the screen goes to sleep.
    @MainActor
    func testTheAmbientTabClosesItsSearchWhenTheScreenSleeps() throws {
        try save(doc("a", [turn("t", "The xylophone", at: 5)]))
        reconcile()
        let store = AppStore(config: Config(), state: DaemonState())
        store.searchIndex = index
        store.selectedTab = .ambient
        store.setPreviewAmbient(
            sessions: records(), cues: [], loops: [], snapshot: .init(), timeline: AmbientTimelinePreview(searchQuery: "xylophone"))
        let model = YapAmbientSearchModel(index: index)
        let window = NSWindow(
            contentRect: NSRect(x: -4_000, y: -4_000, width: 900, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AmbientTimelineView(store: store, finder: model).frame(width: 900, height: 640))
        window.orderBack(nil)
        defer { window.close() }
        eventually("the page asked") { model.found?.results.total == 1 }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        eventually("the answer went") { model.found == nil }
        // With the search still open this would bring it back.
        for _ in 0..<5 {
            model.returned()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertNil(model.found)
    }

    /// A store that shows things is enough for them to be found, and for them to go again.
    @MainActor
    func testTheFeedFollowsTheStore() throws {
        try save(doc("a", [turn("t", "Hello", at: 5)]))
        let store = AppStore(config: Config(), state: DaemonState())
        store.reloadMeetings(root: root)
        eventually("the library") { store.hasReadLibrary }
        index.writesInBackground = true
        let feed = YapGlobalSearchFeed(store: store, index: index, delay: 0)
        store.openLoops = [AmbientOpenLoop(
            id: "l1", text: "Return the xylophone", withSpeaker: "Maya", sessionId: "a", sessionTitle: "", timestampSeconds: 5,
            createdAt: "2026-12-10T09:00:00Z", completed: false)]
        eventually("the loop") { self.index.searchNow("xylophone").first?.hits.first?.itemID == "l-l1" }
        eventually("everything was read") { self.index.isComplete }
        store.openLoops = []
        eventually("the loop is gone") { self.index.searchNow("xylophone").isEmpty }

        // The vault's switch alone, on any Mac: nothing it shuts away is kept here at all.
        func hear() {
            store.ambientCues = [AmbientTimelineCue(
                id: "c1", kind: "doorKnock", symbol: "door", title: "Marimba", detail: "", at: Date(), sessionId: nil, confidence: nil)]
        }
        hear()
        eventually("the cue") { self.index.searchNow("marimba").first?.hits.first?.itemID == "c-c1" }
        store.config.ambientEncryptWithSecureEnclave = true
        eventually("the cue is off the disk") { self.bytes().range(of: Data("Marimba".utf8)) == nil }
        withExtendedLifetime(feed) {}
    }

    // MARK: Fast

    /// 10,000 turns over 180 days, as `YapSearchItems` would make them.
    private func fill(_ turns: Int) -> Double {
        var random = SystemRandomNumberGenerator()
        let words = (0..<3_000).map { _ in String((0..<Int.random(in: 3...9, using: &random)).map { _ in "abcdefghijklmnoprstuvw".randomElement()! }) }
            + Array(repeating: ["the", "that", "this", "there", "we", "have"], count: 120).flatMap { $0 }
        let now = Date().timeIntervalSince1970
        var items: [YapSearchItem] = []
        for number in 0..<turns {
            var body = (0..<14).map { _ in words.randomElement()! }.joined(separator: " ") + " the"
            if number.isMultiple(of: 90) { body += " spare key by the door" }
            if number.isMultiple(of: 130) { body += " cardiac follow up on Friday" }
            let at = now - Double(number) * 180 * 86_400 / Double(turns)
            items.append(YapSearchItem(
                uid: "at:s\(number / 50):\(number)", kind: .ambientTurn, isAmbient: true, sessionID: nil,
                itemID: "\(number)", dayKey: YapSearchItems.dayKey(at, calendar: .current), timestamp: at, offset: Double(number % 50) * 6,
                speaker: number.isMultiple(of: 4) ? "Raj" : "Maya", body: body))
        }
        let start = ProcessInfo.processInfo.systemUptime
        index.write(items, as: "turns")
        return (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }

    /// Milliseconds each of `queries` takes, as a person would wait for it: the thread that asks, the
    /// queue, SQLite and the rows. Each is asked for `times` times, and the quickest counts, so that what
    /// is measured is this and not whatever else the Mac is doing.
    private func milliseconds(_ queries: [String], times: Int, _ ask: (String) -> Int) -> [Double] {
        var every: [Double] = []
        let quickest = queries.map { query in
            let taken = (0..<times).map { _ in
                let start = DispatchTime.now().uptimeNanoseconds
                XCTAssertGreaterThan(ask(query), 0, query)
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }
            every += taken
            return taken.min()!
        }
        every.sort()
        print(String(format: "[search] all %d runs, with whatever else this Mac was doing: median %.2f ms, p95 %.2f ms",
                     every.count, every[every.count / 2], every[Int(Double(every.count) * 0.95)]))
        return quickest.sorted()
    }

    private static let typed = [
        "sp", "spa", "spare", "spare k", "spare key", "ca", "card", "cardiac", "cardiac f", "cardiac follow", "fri", "friday",
        "door", "th", "the", "that", "we", "ha", "have", "may", "maya", "raj", "maya spare", "\"spare key\"", "key by the d",
    ]

    func testTenThousandTurnsAreSearchedInUnderFifteenMilliseconds() {
        let written = fill(10_000)
        XCTAssertEqual(index.rowCount(), 10_000)
        for (name, ask) in [
            ("⌘K", { self.index.searchNow($0).reduce(0) { $0 + $1.hits.count } }),
            ("⌘F", { self.index.searchAmbientNow($0).total }),
        ] as [(String, (String) -> Int)] {
            let all = milliseconds(Self.typed, times: 8, ask)
            let median = all[all.count / 2], p95 = all[Int(Double(all.count) * 0.95)]
            print(String(format: "[search] %@ over 10,000 turns: median %.2f ms, p95 %.2f ms, worst %.2f ms", name, median, p95, all.last!))
            XCTAssertLessThan(p95, 15, name)
        }
        // A word that is everywhere still finds what is rare, and counts all of it.
        index.write([YapSearchItem(uid: "per:1", kind: .person, itemID: "p1", timestamp: 1, title: "Theo", body: "the")], as: "people")
        let everywhere = index.searchNow("the")
        XCTAssertEqual(everywhere.map(\.scope), [.ambient, .people])
        XCTAssertGreaterThanOrEqual(everywhere.first?.total ?? 0, 10_000)
        XCTAssertEqual(index.searchAmbientNow("the").total, everywhere.first?.total)
        XCTAssertEqual(index.searchAmbientNow("the").days.flatMap(\.hits).count, 150)
        print(String(format: "[search] 10,000 turns written in %.0f ms, %.1f MB", written, Double(bytes().count) / 1_048_576))
    }

    /// Typing does not wait for the index to be written.
    func testSearchingWhileMuchIsBeingWritten() {
        _ = fill(10_000)
        index.writesInBackground = true
        let stop = NSLock()
        var isDone = false
        func more(_ round: Int) {
            index.update("batch") { _ in
                (0..<500).map { YapSearchItem(uid: "b:\($0)", kind: .meetingTurn, itemID: "\($0)", timestamp: 1, body: "batch \(round) line \($0)") }
            }
        }
        let writing = expectation(description: "written")
        DispatchQueue.global(qos: .utility).async { [index] in
            var round = 0
            while !stop.withLock({ isDone }) {
                round += 1
                more(round)
                index!.waitForWrites()
            }
            print("[search] \(round) batches of 500 turns written meanwhile")
            writing.fulfill()
        }
        let all = milliseconds(Self.typed, times: 8) { self.index.searchNow($0).count }
        stop.withLock { isDone = true }
        wait(for: [writing], timeout: 60)
        let p95 = all[Int(Double(all.count) * 0.95)]
        print(String(format: "[search] while writing: median %.2f ms, p95 %.2f ms", all[all.count / 2], p95))
        XCTAssertLessThan(p95, 20)
    }

    /// Every key asks anew: the ones before it are dropped, and the last one always gets its answer.
    func testOnlyTheLastKeystrokeIsAnswered() async {
        _ = fill(10_000)
        let index = index!
        var asked: [Task<[YapSearchSection]?, Never>] = []
        for text in ["s", "sp", "spa", "spar", "spare", "spare k", "spare key"] {
            let ticket = index.enter(.overlay)
            asked.append(Task { await index.search(text, ticket: ticket) })
            try? await Task.sleep(for: .microseconds(200))
        }
        var answers: [[YapSearchSection]?] = []
        for task in asked { answers.append(await task.value) }
        XCTAssertGreaterThan(answers.last??.first?.total ?? 0, 0)
        // The task of an earlier key may start after the last one's, and does not take its place.
        let early = index.enter(.overlay), late = index.enter(.overlay)
        async let last = index.search("spare key", ticket: late)
        async let first = index.search("spare", ticket: early)
        let order = await (first, last)
        XCTAssertNil(order.0)
        XCTAssertGreaterThan(order.1?.first?.total ?? 0, 0)
        // Another lane is left alone.
        async let sessions = index.searchAmbient("spare key")
        async let panel = index.search("cardiac")
        let both = await (sessions, panel)
        XCTAssertGreaterThan(both.0?.total ?? 0, 0)
        XCTAssertGreaterThan(both.1?.first?.total ?? 0, 0)
    }
}
