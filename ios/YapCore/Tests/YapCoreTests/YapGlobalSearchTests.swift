import Foundation
import SQLite3
import XCTest
@testable import YapCore
@testable import YapSearch

final class YapGlobalSearchTests: XCTestCase {
    /// Whether Privacy Lock is on, as the engine is told, and what happens when it asks.
    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        private var hook: (() -> Void)?
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
        var onAsked: (() -> Void)? {
            get { lock.withLock { hook } }
            set { lock.withLock { hook = newValue } }
        }
        func ask() -> Bool {
            onAsked?()
            return isOn
        }
    }

    private var folder: URL!
    private var privacy: Lock!
    private var engine: YapGlobalSearchEngine!
    private let now = Date(timeIntervalSince1970: 1_766_000_000)

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-search-\(UUID().uuidString)", isDirectory: true)
        privacy = Lock()
        engine = makeEngine()
    }

    override func tearDown() {
        engine.setLocked(true)
        engine = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeEngine() -> YapGlobalSearchEngine {
        YapGlobalSearchEngine(folder: folder, isPrivacyLocked: { [privacy] in privacy!.ask() })
    }

    // MARK: Helpers

    private func turn(_ text: String, daysAgo: Int = 0, minute: Double = 0, by speaker: String = "Maya", session: UUID? = nil) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: now.addingTimeInterval(-Double(daysAgo) * 86_400 + minute * 60),
            source: session == nil ? .ambient : .meeting, sessionId: session)
    }

    private func index(_ turns: [YapTranscriptTurn], in engine: YapGlobalSearchEngine? = nil) {
        let engine = engine ?? self.engine!
        let days = YapAmbientTimeline.days(turns: turns)
        engine.update(.ambient) { YapSearchIndexer.ambient(days: days) }
        engine.settle()
    }

    private func respond(
        _ request: YapSearchRequest, on channel: YapGlobalSearchEngine.Channel = .timeline
    ) async -> YapSearchResponse {
        await engine.search(request, ticket: engine.begin(channel))
    }

    private func found(_ request: YapSearchRequest, line: UInt = #line) async -> YapSearchResults {
        guard case .found(let results) = await respond(request) else {
            XCTFail("no answer", line: line)
            return YapSearchResults(request: request)
        }
        return results
    }

    private func timeline(_ text: String, line: UInt = #line) async -> [String] {
        await found(.timeline(text), line: line).hits.map(\.body.text)
    }

    /// Straight from the file, whatever the engine says.
    private func rowsOnDisk(matching word: String? = nil) throws -> Int {
        let database = try YapSearchDatabase(url: engine.url, flags: SQLITE_OPEN_READWRITE)
        defer { database.close() }
        try database.execute("PRAGMA busy_timeout = 2000")
        guard let word else { return Int(try database.int("SELECT count(*) FROM search_items")) }
        var count = 0
        try database.run("SELECT count(*) FROM search_fts WHERE search_fts MATCH ?1", [.text(word)]) { count = Int($0.int(0)) }
        // And the index of words agrees with the rows.
        try database.execute("INSERT INTO search_fts(search_fts, rank) VALUES ('integrity-check', 1)")
        return count
    }

    // MARK: Finding

    func testEveryDayOfAmbientIsSearchedNewestFirst() async throws {
        let turns = (0..<120).map { turn("The spare key number \($0) is under the pot", daysAgo: $0, by: $0 % 2 == 0 ? "Maya" : "You") }
        index(turns)
        let results = await found(.timeline("spare key"))
        XCTAssertEqual(results.hits.count, 120)
        XCTAssertFalse(results.isCut)
        XCTAssertEqual(results.days.count, 120)
        XCTAssertEqual(results.days.map(\.day), results.days.map(\.day).sorted(by: >))
        let oldest = try XCTUnwrap(results.hits.last)
        XCTAssertEqual(oldest.itemUUID, turns[119].id)
        XCTAssertEqual(oldest.day, YapVibesDates.dayKey(for: turns[119].timestamp, calendar: .current))
        XCTAssertEqual(oldest.date, turns[119].timestamp)
        XCTAssertEqual(oldest.speaker, "You")
        XCTAssertEqual(oldest.body.runs.filter(\.isMatch).map(\.text), ["spare", "key"])
        XCTAssertEqual(oldest.body.text, "The spare key number 119 is under the pot")

        let day = results.days[7].day
        let onDay = await found(.timeline("spare key", scope: .thisDay, day: day))
        XCTAssertEqual(onDay.hits.map(\.itemUUID), [turns[7].id])
        // Who said it is searched as well, together with what was said.
        let byMaya = await found(.timeline("maya pot"))
        XCTAssertEqual(byMaya.hits.count, 60)
    }

    func testMoreThanFitsIsSaidSo() async {
        index((0..<200).map { turn("okay number \($0)", daysAgo: $0 % 20, minute: Double($0)) })
        let results = await found(.timeline("okay"))
        XCTAssertEqual(results.hits.count, 150)
        XCTAssertTrue(results.isCut)
        let few = await found(.timeline("okay 19"))
        XCTAssertFalse(few.isCut)
    }

    func testBeginningsOfWordsAccentsAndOtherScripts() async {
        index([
            turn("Meet me at the café tomorrow", daysAgo: 1), turn("Une re\u{301}sume\u{301} du projet", daysAgo: 2),
            turn("मेरी चाबी कहाँ है", daysAgo: 3), turn("चोब", daysAgo: 4),
            turn("今天的会议很长", daysAgo: 5), turn("Don't forget the follow-up", daysAgo: 6), turn("พรุ่งนี้มีประชุม", daysAgo: 7),
        ])
        for (query, hit) in [
            ("cafe", "Meet me at the café tomorrow"), ("CAFÉ", "Meet me at the café tomorrow"), ("tomor", "Meet me at the café tomorrow"),
            ("resume", "Une résumé du projet"), ("चाबी", "मेरी चाबी कहाँ है"), ("会议", "今天的会议很长"), ("don’t", "Don't forget the follow-up"),
            ("follow-up", "Don't forget the follow-up"), ("follow up", "Don't forget the follow-up"), ("ประชุม", "พรุ่งนี้มีประชุม"),
            ("\"me at the\"", "Meet me at the café tomorrow"), ("“me at the”", "Meet me at the café tomorrow"),
        ] {
            let bodies = await timeline(query)
            XCTAssertEqual(bodies, [hit.precomposedStringWithCanonicalMapping], query)
        }
        for query in ["\"at me\"", "议会", "afé"] {
            let bodies = await timeline(query)
            XCTAssertEqual(bodies, [], query)
        }
    }

    func testNothingTypedIsReadAsAQueryLanguage() async {
        index([turn("NEAR the office AND the bank OR not")])
        for query in ["\"", "\"\"", "*", "AND", "a OR", "NEAR(", "near(a b)", "body:", "title : x", "^x", "-", "(", ")", "'", "\\", "x\"y", "{", "+", "\u{0}", "💡", "a* b", "\u{2}\u{3}", "\u{301}"] {
            guard case .found = await respond(.timeline(query)) else { return XCTFail(query) }
            guard case .found = await respond(.everything(query)) else { return XCTFail(query) }
        }
        let bodies = await timeline("near AND the")
        XCTAssertEqual(bodies.count, 1, "AND is a word somebody typed")
        XCTAssertNil(YapFTSQueryBuilder.match(for: "  \n"))
        XCTAssertNil(YapFTSQueryBuilder.match(for: "“”"))
        XCTAssertEqual(YapFTSQueryBuilder.match(for: "spare k"), "\"spare\"* AND \"k\"*")
        XCTAssertEqual(YapFTSQueryBuilder.match(for: "“spare key” pot"), "\"spare key\" AND \"pot\"*")
        XCTAssertEqual(YapFTSQueryBuilder.match(for: "m"), "{title speaker} : \"m\"*")
    }

    func testWhatHasTheWordsIsToldFromWhatIsAboutThem() {
        XCTAssertTrue(YapFTSQueryBuilder.isMet(by: ["hello", "The spare KEY is here"], for: "key spa"))
        XCTAssertTrue(YapFTSQueryBuilder.isMet(by: ["at the café"], for: "“cafe”"))
        XCTAssertTrue(YapFTSQueryBuilder.isMet(by: ["मेरी चाबी"], for: "चाबी"))
        XCTAssertFalse(YapFTSQueryBuilder.isMet(by: ["the spare", "a key"], for: "spare key"), "in one line, as the index has it")
        XCTAssertFalse(YapFTSQueryBuilder.isMet(by: ["anything"], for: " “ "))
    }

    /// A page pasted into the field. Without a limit SQLite refuses it, and the search says that it is
    /// not ready.
    func testAPastedPageIsStillAQuery() async throws {
        let words = (0..<1_500).map { "word\($0)" }
        index([turn(words.joined(separator: " ")), turn("word0 and word1 alone")])
        for page in [words.joined(separator: " "), "\"" + words.joined(separator: " "), words.map { "\"\($0)\"" }.joined(separator: " ")] {
            let query = try XCTUnwrap(YapFTSQueryBuilder.match(for: page))
            XCTAssertEqual(query.components(separatedBy: " AND ").count, YapFTSQueryBuilder.wordLimit)
            let hits = await timeline(page)
            XCTAssertEqual(hits.count, 1, "it has all of the first words, and the other line only two")
        }
        // One long quotation, and a text without a space in it, are one word each.
        for page in ["\"" + words.joined(separator: " ") + "\"", String(repeating: "今天的会议", count: 400)] {
            guard case .found = await respond(.timeline(page)) else { return XCTFail("refused") }
        }
        XCTAssertTrue(YapFTSQueryBuilder.isMet(by: [words.joined(separator: " ")], for: words.joined(separator: " ")))
    }

    func testOneLetterFindsPeopleAndTitlesOnly() async {
        index([turn("Maybe later", by: "You"), turn("Sure", daysAgo: 1, by: "Maya")])
        let bodies = await timeline("m")
        XCTAssertEqual(bodies, ["Sure"])
    }

    func testAPlaceFromTraceNamesWhen() async {
        index([turn("The redaction tool is slow", daysAgo: 1), turn("Redaction again", daysAgo: 5), turn("Lunch?", daysAgo: 1, minute: 2)])
        let from = now.addingTimeInterval(-86_400 - 600).timeIntervalSince1970
        let stay = YapTraceEvent(
            kind: .place, start: from, end: from + 3600, rev: 1, expires: .greatestFiniteMagnitude, deviceId: "a", deviceName: "iPhone",
            deviceClass: .iphone, place: .init(label: "Office", precision: .named, devices: ["a"]))
        let words = await found(.timeline("redaction at the office", trace: [stay])).hits.map(\.body.text)
        XCTAssertEqual(words, ["The redaction tool is slow"])
        let all = await found(.timeline("office", trace: [stay])).hits.map(\.body.text)
        XCTAssertEqual(all, ["Lunch?", "The redaction tool is slow"])
        let none = await timeline("office")
        XCTAssertEqual(none, [])
    }

    func testEverythingIsFoundInItsSection() async throws {
        let meeting = UUID()
        let line = turn("The budget goes to the board on Friday", minute: 5, session: meeting)
        let heard = turn("Budget first, then lunch", daysAgo: 2)
        let session = YapMeetingSession(id: meeting, title: "Budget Review", startedAt: now, endedAt: now.addingTimeInterval(900), isActive: false)
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-86_400))
        let macs = [
            YapVibesMeeting(id: "mac-1", title: "Planning", createdAt: stamp, summary: "The yearly budget was agreed."),
            YapVibesMeeting(id: "mac-2", title: "Kitchen", createdAt: stamp, isAmbient: true, summary: "Talk about the budget."),
            YapVibesMeeting(id: "mac-3", title: "Budget secrets", createdAt: stamp, isLocked: true, summary: "budget"),
            YapVibesMeeting(id: "mac-4", title: "Budget secrets", createdAt: stamp, isAmbient: true, isLocked: true, summary: "budget"),
        ]
        let entries = YapMeetingLibrary.entries(sessions: [session], vibes: macs, turns: [line])
        let mark = YapMomentBookmark(timestamp: line.timestamp, source: .meeting, sessionId: meeting, offsetSeconds: 300)
        let nearHeard = YapMomentBookmark(timestamp: heard.timestamp.addingTimeInterval(4))
        let photo = YapVisualMoment(capturedAt: now, kind: .whiteboard, caption: "Plan", ocrText: "Q3 budget: 40k")
        var locked = YapVisualMoment(capturedAt: now, kind: .slide, ocrText: "budget of the merger")
        locked.protection = YapVisualProtection(isLocked: true)
        var card = YapShareTimelineCard(id: UUID(), savedAt: now, mediaKind: .link, isRedacted: false)
        card.title = "How to budget"
        var hidden = YapShareTimelineCard(id: UUID(), savedAt: now, mediaKind: .link, isRedacted: true)
        hidden.title = "budget"
        let note = YapNote(text: "Shopping\nmilk, a budget airline")
        let dictation = YapDictationItem(rawText: "um the budget", formattedText: "The budget.", createdAt: now)
        let person = YapPersonSummary(
            id: "p1", name: "Maya", isYou: false, strength: .strong,
            conversations: [.init(id: meeting, title: "Budget Review", at: now, talkShare: 0.5, turnCount: 3)],
            record: YapRecognitionRecord(answers: []), topics: [])
        index([heard])
        let days = YapAmbientTimeline.days(turns: [heard])
        engine.update(.ambient) { YapSearchIndexer.ambient(days: days, macMoments: entries) }
        engine.update(.meetings) { YapSearchIndexer.meetings(entries) }
        engine.update(.visuals) { [locked] in YapSearchIndexer.visuals([photo, locked]) }
        engine.update(.bookmarks) { YapSearchIndexer.bookmarks([mark, nearHeard], turns: [line, heard], meetings: [session]) }
        engine.update(.saved) { [card, hidden] in YapSearchIndexer.saved([card, hidden]) }
        engine.update(.notes) { YapSearchIndexer.notes([note]) }
        engine.update(.dictations) { YapSearchIndexer.dictations([dictation]) }
        engine.update(.people) { YapSearchIndexer.people([person]) }
        engine.settle()

        let results = await found(.everything("budget"))
        let others = YapSearchSection.allCases.filter { $0 != .people }
        XCTAssertEqual(results.sections.map(\.section), others + [.people], "she was only in a meeting of that name")
        let named = await found(.everything("maya"))
        XCTAssertEqual(named.sections.first?.section, .people)
        let byKind = Dictionary(grouping: results.hits, by: \.kind)
        XCTAssertEqual(byKind.mapValues(\.count), [
            .ambientTurn: 1, .macMoment: 1, .meetingTurn: 1, .meeting: 2, .visual: 1, .bookmark: 2,
            .saved: 1, .note: 1, .dictation: 1, .person: 1,
        ])
        XCTAssertFalse(results.hits.contains { $0.title.text.contains("secret") || $0.body.text.contains("merger") })

        let said = try XCTUnwrap(byKind[.meetingTurn]?.first)
        XCTAssertEqual(said.sessionID, YapMeetingLibrary.localID(meeting))
        XCTAssertEqual(said.itemUUID, line.id)
        XCTAssertEqual(said.offsetSeconds, 300)
        XCTAssertEqual(said.context, "Budget Review")
        let fromMac = try XCTUnwrap(byKind[.meeting]?.first { $0.isFromMac })
        XCTAssertEqual(fromMac.itemID, "mac-1")
        XCTAssertTrue(fromMac.body.hasMatch)
        XCTAssertEqual(byKind[.meeting]?.first { !$0.isFromMac }?.title.runs.first, .init(text: "Budget", isMatch: true))
        let marks = try XCTUnwrap(byKind[.bookmark])
        XCTAssertEqual(Set(marks.compactMap(\.itemUUID)), [line.id, heard.id])
        XCTAssertEqual(Set(marks.compactMap(YapSearchIndexer.bookmarkID)), [mark.id, nearHeard.id])
        XCTAssertEqual(byKind[.visual]?.first?.itemUUID, photo.id)
        XCTAssertEqual(byKind[.person]?.first?.itemID, "p1")

        // A line of a meeting is not found by the meeting's title.
        let review = await found(.everything("review"))
        XCTAssertEqual(Set(review.hits.map(\.kind)), [.meeting, .person])
        // Over the timeline a mark is not listed beside its line, and nor are notes and people.
        let timeline = await found(.timeline("budget"))
        XCTAssertEqual(Set(timeline.hits.map(\.kind)), [.ambientTurn, .macMoment, .meetingTurn, .meeting, .visual, .saved])
        for (scope, kinds) in [
            (YapSearchScope.ambient, [YapSearchKind.ambientTurn, .macMoment]), (.meetings, [.meetingTurn, .meeting]), (.visuals, [.visual]),
        ] {
            let scoped = await found(.timeline("budget", scope: scope))
            XCTAssertEqual(Set(scoped.hits.map(\.kind)), Set(kinds), scope.rawValue)
        }
    }

    func testASectionSaysHowManyThereAre() async {
        index((0..<30).map { turn("okay \($0)", daysAgo: $0) })
        let results = await found(.everything("okay"))
        XCTAssertEqual(results.sections.map(\.hits.count), [5])
        XCTAssertEqual(results.sections.map(\.total), [30])
        let more = await found(.everything("okay", scope: .ambient))
        XCTAssertEqual(more.hits.count, 30)
        // Alike in every other way, the newest is first.
        XCTAssertEqual(more.hits.first?.body.text, "okay 0")
        // One that is about it comes before a newer one that only mentions it.
        let others = (0..<50).map { turn("nothing to do with it \($0)", daysAgo: 40) }
        index(others + [turn("Key", daysAgo: 30), turn("and so on and on until somebody found a key in the drawer over there", daysAgo: 29)])
        let close = await found(.everything("key"))
        XCTAssertEqual(close.hits.first?.body.text, "Key")
    }

    // MARK: Keeping It In Step

    func testOnlyWhatIsDifferentIsWritten() async throws {
        var turns = (0..<40).map { turn("line \($0)", daysAgo: $0 % 4, minute: Double($0)) }
        index(turns)
        func rowIDs() throws -> [String: Int64] {
            let database = try YapSearchDatabase(url: engine.url, flags: SQLITE_OPEN_READONLY)
            defer { database.close() }
            var ids: [String: Int64] = [:]
            try database.run("SELECT uid, rowid FROM search_items") { ids[$0.text(0)] = $0.int(1) }
            return ids
        }
        let before = try rowIDs()
        XCTAssertEqual(before.count, 40)
        let writes = Counter()
        engine.observe(changed: { writes.add() }, rebuilt: {})
        index(turns)
        XCTAssertEqual(writes.count, 0, "the same again writes nothing")

        turns[3].text = "changed words"
        turns.append(turn("a new line", minute: 60))
        index(turns)
        let after = try rowIDs()
        XCTAssertEqual(after.count, 41)
        XCTAssertEqual(before.filter { after[$0.key] != $0.value }, [:], "every other row stayed where it was")
        let old = await timeline("\"line 3\"")
        XCTAssertEqual(old, [])
        let new = await timeline("changed")
        XCTAssertEqual(new, ["changed words"])
        XCTAssertEqual(try rowsOnDisk(matching: "changed"), 1)

        // Another launch finds it as it was left.
        engine.setLocked(true)
        engine = makeEngine()
        let later = Counter()
        engine.observe(changed: { later.add() }, rebuilt: {})
        index(turns)
        XCTAssertEqual(later.count, 0)
        let again = await timeline("changed")
        XCTAssertEqual(again.count, 1)
    }

    func testADamagedFileIsMadeAgain() async throws {
        index([turn("the spare key")])
        engine.setLocked(true)
        for name in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: engine.url.path + name) }
        try Data((0..<8192).map { _ in UInt8.random(in: 0...255) }).write(to: engine.url)
        engine = makeEngine()
        let rebuilt = Counter()
        engine.observe(changed: {}, rebuilt: { rebuilt.add() })
        index([turn("the spare key")])
        XCTAssertEqual(rebuilt.count, 1)
        let bodies = await timeline("spare")
        XCTAssertEqual(bodies.count, 1)
    }

    func testAnIndexFromAnotherVersionIsMadeAgain() async throws {
        index([turn("the spare key")])
        engine.setLocked(true)
        let database = try YapSearchDatabase(url: engine.url, flags: SQLITE_OPEN_READWRITE)
        try database.execute("PRAGMA user_version = 99")
        database.close()
        engine = makeEngine()
        index([turn("another key")])
        let bodies = await timeline("key")
        XCTAssertEqual(bodies, ["another key"])
    }

    func testTheFileIsProtectedAndNotBackedUp() async throws {
        index([turn("the spare key")])
        _ = await timeline("spare")
        for file in [engine.url.deletingLastPathComponent(), engine.url] {
            XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, file.lastPathComponent)
        }
        // Not every disk of a Mac keeps a protection class. One that does shows it here.
        let probe = folder.appendingPathComponent("probe")
        try Data().write(to: probe)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: probe.path)
        guard try FileManager.default.attributesOfItem(atPath: probe.path)[.protectionKey] as? FileProtectionType == .completeUnlessOpen else {
            throw XCTSkip("This disk keeps no protection class.")
        }
        for suffix in ["", "-wal", "-shm"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: engine.url.path + suffix)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUnlessOpen, suffix)
        }
    }

    // MARK: Forgetting

    func testWhatIsForgottenIsGoneAtOnce() async throws {
        let kept = turn("the spare key is mine", daysAgo: 1)
        let gone = turn("the spare key is yours", daysAgo: 2)
        let meeting = UUID()
        let said = turn("a spare chair", session: meeting)
        let session = YapMeetingSession(id: meeting, title: "Spare Parts", startedAt: now, endedAt: now, isActive: false)
        let entries = YapMeetingLibrary.entries(sessions: [session], vibes: [], turns: [said])
        index([kept, gone])
        engine.update(.meetings) { YapSearchIndexer.meetings(entries) }
        engine.update(.bookmarks) { [now] in
            YapSearchIndexer.bookmarks([YapMomentBookmark(timestamp: gone.timestamp), YapMomentBookmark(timestamp: now)], turns: [kept, gone], meetings: [])
        }
        engine.settle()
        let all = await found(.everything("spare"))
        XCTAssertEqual(all.hits.count, 5)

        engine.purge(YapSearchForgotten(items: [gone.id.uuidString]))
        XCTAssertEqual(try rowsOnDisk(matching: "yours"), 0, "out of the file before it returns")
        let left = await found(.everything("spare"))
        XCTAssertEqual(left.hits.count, 3, "with the mark that was made at it")

        engine.purge(YapSearchForgotten(sessions: [YapMeetingLibrary.localID(meeting)]))
        let without = await found(.everything("spare"))
        XCTAssertEqual(without.hits.map(\.itemUUID), [kept.id])

        engine.purge(.everything)
        XCTAssertEqual(try rowsOnDisk(), 0)
        // What was forgotten can be handed over again: nothing remembers it as written.
        index([kept])
        let back = await timeline("spare")
        XCTAssertEqual(back.count, 1)
    }

    func testTheWordsThemselvesLeaveTheFile() throws {
        index([turn("zanzibar xylophone")])
        engine.purge(.everything)
        engine.settle()
        engine.setLocked(true)
        for suffix in ["", "-wal"] {
            guard let data = FileManager.default.contents(atPath: engine.url.path + suffix) else { continue }
            XCTAssertNil(data.range(of: Data("zanzibar".utf8)), suffix)
        }
    }

    func testWorkFromBeforeDoesNotBringItBack() async {
        // The writing is held up while something is deleted that it is about to write.
        let gate = DispatchSemaphore(value: 0)
        let gone = turn("the secret plan")
        let days = YapAmbientTimeline.days(turns: [gone, turn("the open plan", daysAgo: 1)])
        engine.update(.ambient) {
            gate.wait()
            return YapSearchIndexer.ambient(days: days)
        }
        engine.purge(YapSearchForgotten(items: [gone.id.uuidString]), waits: false)
        gate.signal()
        engine.settle()
        let bodies = await timeline("plan")
        XCTAssertEqual(bodies, ["the open plan"])
    }

    func testDeletingWorksUnderPrivacyLock() async throws {
        let gone = turn("the secret plan")
        index([gone])
        privacy.isOn = true
        engine.setLocked(true)
        engine.purge(YapSearchForgotten(items: [gone.id.uuidString]))
        XCTAssertFalse(engine.isOpen, "and leaves nothing open")
        XCTAssertEqual(try rowsOnDisk(), 0)
    }

    // MARK: Privacy Lock

    func testUnderPrivacyLockNothingIsReadOrWritten() async throws {
        index([turn("the secret plan")])
        let before = await timeline("secret")
        XCTAssertEqual(before.count, 1)
        XCTAssertTrue(engine.isOpen)

        // Only the settings say so: nobody has told the engine.
        privacy.isOn = true
        let locked = await respond(.timeline("secret"))
        XCTAssertEqual(locked, .locked)
        engine.setLocked(true)
        XCTAssertFalse(engine.isOpen, "both connections are closed when it returns")
        engine.update(.ambient) { XCTFail("not even worked out"); return [] }
        engine.settle()
        let after = await respond(.everything("secret"), on: .everything)
        XCTAssertEqual(after, .locked)
        XCTAssertFalse(engine.isOpen)

        // Told that it is off while the settings still say it is on: it is on.
        engine.setLocked(false)
        let still = await respond(.timeline("secret"))
        XCTAssertEqual(still, .locked)
        engine.update(.ambient) { XCTFail("not even worked out"); return [] }
        engine.settle()

        privacy.isOn = false
        let back = await timeline("secret")
        XCTAssertEqual(back.count, 1)
    }

    /// Only the saved settings say so, and in the middle of the writing: the app has told nobody yet.
    func testALockFoundWhileWritingClosesBothFiles() async throws {
        index([turn("the secret plan")])
        let open = await timeline("secret")
        XCTAssertEqual(open.count, 1)
        XCTAssertTrue(engine.isReaderOpen)

        // More than is written in one go, so that it comes on between two of them.
        let days = YapAmbientTimeline.days(turns: (0..<1_200).map { turn("line \($0)", daysAgo: $0 % 300) })
        engine.observe(changed: { [privacy] in privacy!.isOn = true }, rebuilt: {})
        engine.update(.ambient) { YapSearchIndexer.ambient(days: days) }
        engine.settle()
        engine.releaseReader()
        XCTAssertFalse(engine.isOpen, "nobody called `setLocked`, and neither file is open")
        XCTAssertLessThan(try rowsOnDisk(), 1_200, "and the rest was not written")
        XCTAssertTrue(engine.takeMissed(), "so it is asked for again")

        // On before the first of it.
        engine.observe(changed: {}, rebuilt: {})
        privacy.isOn = false
        index([turn("another plan")])
        XCTAssertTrue(engine.isOpen)
        engine.update(.ambient) { [privacy] in
            privacy!.isOn = true
            return []
        }
        engine.settle()
        XCTAssertFalse(engine.isOpen)
        privacy.isOn = false
        index([turn("another plan")])
        let back = await timeline("another")
        XCTAssertEqual(back.count, 1)
    }

    /// Yap goes to the background, the iPhone is being locked, or memory is short.
    func testTheReaderIsLetGoAndComesBack() async {
        index([turn("spare key")])
        let before = await timeline("spare")
        XCTAssertEqual(before.count, 1)
        XCTAssertTrue(engine.isReaderOpen)
        engine.releaseReader()
        XCTAssertFalse(engine.isReaderOpen, "closed when it returns")
        XCTAssertTrue(engine.isOpen, "Ambient Listening goes on writing behind a locked screen")
        index([turn("spare key"), turn("spare wheel", daysAgo: 1)])
        XCTAssertFalse(engine.isReaderOpen, "and writing does not open it")
        let after = await timeline("spare")
        XCTAssertEqual(after.count, 2)
        XCTAssertTrue(engine.isReaderOpen)
    }

    /// What is only about the same goes by the saved settings as well, before and after it is worked out.
    @MainActor
    func testNothingRelatedIsWorkedOutOrShownUnderTheLock() {
        var saved = false
        let gate = YapSearchGate(isPrivacyLocked: { saved })
        XCTAssertNil(gate.whileOpen { XCTFail("not opened yet") })
        gate.isShut = false
        XCTAssertEqual(gate.whileOpen { ["the key"] }, ["the key"])
        XCTAssertNil(gate.whileOpen { () -> [String] in
            saved = true
            return ["the key"]
        }, "it came on meanwhile")
        XCTAssertFalse(gate.isShut, "the app has not heard of it")
        XCTAssertTrue(gate.isLocked)
        XCTAssertNil(gate.whileOpen { XCTFail("not even begun") })
    }

    func testSettingsThatCannotBeReadAreALock() async throws {
        let suite = "yap-search-\(UUID().uuidString)"
        let container = folder.appendingPathComponent("group", isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = YapSharedStore(customContainerURL: container, customDefaults: defaults, enableDarwinNotifications: false)
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        engine = YapGlobalSearchEngine(folder: folder.appendingPathComponent("own"), isPrivacyLocked: { store.loadPrivacyLockEnabled() })
        index([turn("the secret plan")])
        let open = await timeline("secret")
        XCTAssertEqual(open.count, 1)

        let file = container.appendingPathComponent("yap.shared.settings.v1.json")
        let good = try Data(contentsOf: file)
        for damaged in [Data(), Data("{ not json".utf8), good.prefix(good.count / 2), Data("{}".utf8)] {
            try damaged.write(to: file)
            defaults.removeObject(forKey: "yap.shared.settings.v1")
            let answer = await respond(.timeline("secret"))
            XCTAssertEqual(answer, .locked)
            engine.update(.ambient) { XCTFail("written under a lock"); return [] }
            engine.settle()
        }
    }

    func testALockThatComesOnWhileItReadsIsNoticed() async {
        index([turn("the secret plan")])
        // Off when it is first asked, before the reading, and on when it is asked after it.
        let asked = Counter()
        privacy.onAsked = { [privacy] in
            asked.add()
            if asked.count == 2 { privacy!.isOn = true }
        }
        let answer = await respond(.timeline("secret"))
        XCTAssertEqual(answer, .locked)
        XCTAssertEqual(asked.count, 2)
    }

    @MainActor
    func testABoardShowsNothingFoundBeforeTheLock() async {
        index([turn("the secret plan")])
        var isLocked = false
        let board = YapSearchBoard(channel: .timeline, engine: engine, isLocked: { isLocked }) { .timeline($0, scope: $1) }
        var found = 0
        board.onLockFound = { found += 1 }
        board.search(for: "secret")
        await board.settle()
        XCTAssertEqual(board.results?.hits.count, 1)
        board.rememberQuery()
        XCTAssertEqual(board.recents, ["secret"])

        // It comes on between the reading and the showing. The engine has not heard of it.
        board.search(for: "secret p")
        isLocked = true
        await board.settle()
        XCTAssertNil(board.results)
        XCTAssertEqual(board.query, "")
        XCTAssertEqual(board.recents, [])
        XCTAssertEqual(found, 1, "and it says so, for the field to go away")

        board.search(for: "secret")
        XCTAssertEqual(board.query, "", "nothing is even taken down")
        XCTAssertNil(board.results)
    }

    // MARK: Typing

    func testOnlyTheLastSearchAnswers() async {
        index([turn("spare key")])
        let first = engine.begin(.timeline)
        let other = engine.begin(.everything)
        let second = engine.begin(.timeline)
        let old = await engine.search(.timeline("spa"), ticket: first)
        XCTAssertEqual(old, .superseded)
        guard case .found = await engine.search(.timeline("spar"), ticket: second) else { return XCTFail() }
        guard case .found = await engine.search(.everything("spar"), ticket: other) else { return XCTFail("the two do not disturb each other") }
    }

    @MainActor
    func testABoardFollowsTheIndex() async {
        let gone = turn("spare key")
        index([gone, turn("spare wheel", daysAgo: 1)])
        let board = YapSearchBoard(channel: .everything, engine: engine, isLocked: { false }) { .everything($0, scope: $1) }
        for typed in ["s", "sp", "spa", "spare"] { board.search(for: typed) }
        XCTAssertFalse(board.isAnswered)
        await board.settle()
        XCTAssertTrue(board.isAnswered)
        XCTAssertEqual(board.results?.hits.count, 2)

        let forgotten = YapSearchForgotten(items: [gone.id.uuidString])
        board.forget(forgotten)
        XCTAssertEqual(board.results?.hits.map(\.body.text), ["spare wheel"])
        XCTAssertEqual(board.results?.sections.first?.total, 1)
        board.show(.people)
        await board.settle()
        XCTAssertEqual(board.results?.isEmpty, true)
        board.clear()
        XCTAssertNil(board.results)
        XCTAssertEqual(board.scope, .all)
    }

    // MARK: The App

    private func source(_ path: String) throws -> String {
        try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    func testTheModelAsksTheSavedSettingsEachTime() throws {
        let model = try source("Yap/Services/YapGlobalSearchModel.swift")
        func body(_ name: String) throws -> Substring {
            let start = try XCTUnwrap(model.range(of: "func \(name)("), name)
            return model[start.upperBound...].prefix(while: { $0 != "}" })
        }
        XCTAssertTrue(model.contains("YapSearchGate(isPrivacyLocked: { store.loadPrivacyLockEnabled() })"))
        for name in ["searchTimeline", "searchEverything", "everythingAppeared", "everythingDisappeared", "prepare"] {
            XCTAssertTrue(try body(name).contains("guard !gate.isLocked"), name)
        }
        XCTAssertTrue(model.contains("guard let next = gate.whileOpen({ inOtherWords("))
        for name in ["didEnterBackground", "protectedDataWillBecomeUnavailable", "didReceiveMemoryWarning"] {
            XCTAssertTrue(model.contains("UIApplication.\(name)Notification"), name)
        }
        XCTAssertFalse(model.contains("$contents.dropFirst()"), "people read before it listens are people too")
    }

    func testATabHasOneMagnifyingGlass() throws {
        let ambient = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertEqual(ambient.components(separatedBy: "\"magnifyingglass\"").count - 1, 1)
        XCTAssertFalse(ambient.contains("YapGlobalSearchButton("))
        // Its field is pinned, and inside the bars.
        let pinned = try XCTUnwrap(ambient.range(of: "if isSearchShown { searchBar(scroller: scroller) }"))
        let bars = try XCTUnwrap(ambient.range(of: ".yapDeckScrollBars(deck, holdsTop: isSearchShown,"))
        XCTAssertLessThan(pinned.lowerBound, bars.lowerBound)
        let meetings = try source("Yap/Views/MeetingsTabView.swift")
        XCTAssertFalse(meetings.contains("\"magnifyingglass\""))
        XCTAssertEqual(meetings.components(separatedBy: "YapGlobalSearchButton(").count - 1, 1)
        XCTAssertFalse(meetings.contains("YapEditorialSearchField("))
    }

    // MARK: Speed

    /// 10,000 lines over 180 days, 200 meetings, 300 photos and 500 dictations.
    func testTenThousandTurnsAreSearchedWithinFifteenMilliseconds() async throws {
        let words = [
            "the", "we", "should", "card", "cardiac", "follow", "spare", "key", "kitchen", "budget", "review", "ship", "keyboard", "meeting",
            "Friday", "tomorrow", "Maya", "plan", "project", "design", "coffee", "train", "table", "window", "number", "and", "to", "for", "with",
            "that", "this", "there", "later", "maybe", "question", "answer", "garden", "doctor", "school", "music",
        ]
        var random = SeededRandom()
        func sentence() -> String { (0..<12).map { _ in words.randomElement(using: &random)! }.joined(separator: " ") }
        let people = ["You", "Maya", "Arun", "Speaker 1"]
        let records = (0..<10_000).map { number -> YapSearchRecord in
            let date = now.addingTimeInterval(-Double(number) * 180 * 86_400 / 10_000)
            return YapSearchRecord(
                uid: "at:\(number)", kind: .ambientTurn, itemID: "\(number)", day: YapVibesDates.dayKey(for: date, calendar: .current),
                date: date, speaker: people[number % 4], body: sentence())
        }
        let days = Dictionary(grouping: records, by: \.day).map { YapSearchSource(key: $0.key, records: $0.value) }
        func others(_ kind: YapSearchKind, _ count: Int) -> [YapSearchSource] {
            [YapSearchSource(key: "all", records: (0..<count).map {
                YapSearchRecord(
                    uid: "\(kind):\($0)", kind: kind, itemID: "\($0)", day: "2025-12-01", date: now.addingTimeInterval(-Double($0) * 3600),
                    title: words[$0 % words.count], body: sentence())
            })]
        }
        let (meetings, visuals, dictations) = (others(.meeting, 200), others(.visual, 300), others(.dictation, 500))
        let clock = ContinuousClock()
        let filling = clock.measure {
            engine.update(.ambient) { days }
            engine.update(.meetings) { meetings }
            engine.update(.visuals) { visuals }
            engine.update(.dictations) { dictations }
            engine.settle()
        }
        XCTAssertEqual(try rowsOnDisk(), 11_000)

        let queries = [
            "card", "spare k", "cardiac follow", "th", "the", "ma", "maya bud", "m", "\"spare key\"", "k", "coffee train table", "doctor", "nothing here", "sch", "w",
            "to the", "budget review friday", "a", "plan for", "que",
        ]
        /// Each query's fastest of seven, a pass over all of them at a time: other work on this machine
        /// is not what is measured, and it comes in bursts.
        func latencies(_ request: (String) -> YapSearchRequest) async -> [(query: String, time: Double)] {
            var times: [String: Double] = [:]
            for _ in 0..<7 {
                for query in queries {
                    let ticket = engine.begin(.timeline)
                    let start = clock.now
                    let answer = await engine.search(request(query), ticket: ticket)
                    times[query] = min(times[query] ?? .infinity, milliseconds(clock.now - start))
                    guard case .found = answer else { XCTFail(query); return [("", .infinity)] }
                }
            }
            return times.map { ($0.key, $0.value) }.sorted { $0.time < $1.time }
        }
        func report(_ name: String, _ times: [(query: String, time: Double)]) {
            let (median, high, slowest) = (times[times.count / 2].time, times[times.count * 95 / 100 - 1].time, times.last!)
            print("YAP-SEARCH-BENCH \(name): median \(shown(median)) ms, p95 \(shown(high)) ms, slowest \(shown(slowest.time)) ms (\(slowest.query))")
        }
        let timeline = await latencies { .timeline($0) }
        let everything = await latencies { .everything($0) }
        report("timeline", timeline)
        report("everything", everything)
        print("YAP-SEARCH-BENCH filling 11,000 rows: \(shown(milliseconds(filling))) ms")
        XCTAssertLessThan(timeline.last!.time, 15)
        XCTAssertLessThan(everything.last!.time, 15)

        // Typing while the index is being written.
        let stop = Counter()
        let writer = engine!
        let writing = Task.detached {
            var round = 0
            while stop.count == 0 {
                round += 1
                let more = (0..<500).map { number in
                    YapSearchRecord(uid: "sav:\(number)", kind: .saved, itemID: "\(number)", day: "2025-12-02", date: Date(), body: "card round \(round)")
                }
                writer.update(.saved) { [YapSearchSource(key: "all", records: more)] }
                writer.settle()
            }
            return round
        }
        let meanwhile = await latencies { .timeline($0) }
        stop.add()
        let rounds = await writing.value
        report("timeline while writing (\(rounds) rounds of 500 rows)", meanwhile)
        XCTAssertLessThan(meanwhile.last!.time, 20)

        // One more line, as while Yap is listening.
        let today = days.max { $0.key < $1.key }!
        var grown = today
        grown.records.append(YapSearchRecord(uid: "at:new", kind: .ambientTurn, itemID: "new", day: today.key, date: now, body: "brand new line"))
        let next = days.filter { $0.key != today.key } + [grown]
        let one = clock.measure {
            engine.update(.ambient) { next }
            engine.settle()
        }
        print("YAP-SEARCH-BENCH one more line, all days compared: \(shown(milliseconds(one))) ms")
        engine.setLocked(true)
        let size = try FileManager.default.attributesOfItem(atPath: engine.url.path)[.size] as? Int ?? 0
        print("YAP-SEARCH-BENCH file: \(size / 1024) KB")
        XCTAssertLessThan(size, 12_000_000)
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func shown(_ value: Double) -> String { String(format: "%.2f", value) }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64 = 42
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}
