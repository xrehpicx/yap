import XCTest
@testable import yap_helper

/// Every word belongs to one idea, and every idea is its own direction.
private final class FakeEmbeddings: SentenceEmbeddingProviding, @unchecked Sendable {
    static let ideas = [
        ["budget", "spending", "finance"], ["deadline", "friday", "cutoff"], ["apartment", "flat"],
        ["lease", "rental", "landlord"], ["dog", "puppy"], ["park", "walk"],
    ]
    let isAvailable: Bool
    var onAsk: (@Sendable (String) -> Void)?

    init(isAvailable: Bool = true) { self.isAvailable = isAvailable }

    private func sum(_ text: String) -> [Float]? {
        onAsk?(text)
        guard isAvailable else { return nil }
        var vector = [Float](repeating: 0, count: Self.ideas.count)
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
            if let idea = Self.ideas.firstIndex(where: { $0.contains(String(word)) }) { vector[idea] += 2 }
        }
        return vector.contains { $0 != 0 } ? vector : nil
    }

    func language(of text: String) -> String? { isAvailable ? "en" : nil }
    func sentenceVector(for text: String, language: String) -> [Float]? { sum(text) }
    func hasWordVectors(for language: String) -> Bool { true }
    func wordVector(for word: String, language: String) -> [Float]? { sum(word) }
}

final class SemanticSearchTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-semantic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func record(
        _ id: String, _ said: String, title: String = "Session", day: Int = 1, ambient: Bool = false,
        encrypted: Bool = false, status: MeetingSessionStatus = .completed
    ) -> MeetingSessionRecord {
        // A session that is not on disk is not read at all.
        try? FileManager.default.createDirectory(at: root.appendingPathComponent(id), withIntermediateDirectories: true)
        return MeetingSessionRecord(
            id: id, title: title, createdAt: "2026-12-0\(day)T10:00:00Z", status: status, captureMode: .singleMic,
            languageMode: .english, durationSeconds: 600, speakerCount: 1, wordCount: 10, asrEngine: "", diarizerEngine: "",
            previewText: said, directoryPath: root.appendingPathComponent(id).path, searchIndexText: said,
            isAmbient: ambient, isEncrypted: encrypted)
    }

    private lazy var library = [
        record("money", "Hello all of you. Finance needs the spending numbers before the cutoff on Friday.", day: 3),
        record("flat", "The landlord sent the rental papers for the flat.", day: 2),
        record("dog", "We took the puppy for a walk in the park.", day: 1),
    ]

    private func related(
        _ index: YapSemanticSearchIndex, _ query: String, _ records: [MeetingSessionRecord]? = nil, besides exact: Set<String> = []
    ) throws -> [MeetingSemanticSearch.Related] {
        MeetingSemanticSearch.related(
            to: query, in: records ?? library, besides: exact, index: index, ticket: try XCTUnwrap(index.ticket()))
    }

    // MARK: Finding

    func testFindsASessionByWhatItIsAboutAndMarksIt() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        XCTAssertNil(MeetingStore.searchMatch(query: "budget deadline", in: library[0]), "the words are in it")
        let found = try related(index, "budget deadline")
        XCTAssertEqual(found.map(\.record.id), ["money"])
        XCTAssertEqual(found[0].match.badge, "Related")
        XCTAssertTrue(found[0].match.isRelated)
        XCTAssertTrue(try XCTUnwrap(found[0].match.snippet).contains("Finance needs the spending numbers"))
        XCTAssertEqual(MeetingStore.searchMatch(query: "landlord", in: library[1])?.isRelated, false)
        XCTAssertEqual(try related(index, "apartment lease").map(\.record.id), ["flat"])
    }

    func testAnExactMatchIsNotShownTwice() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        XCTAssertEqual(try related(index, "budget deadline", besides: ["money"]), [])
        let results = YapHybridSearch.fuse(
            exact: ["money"], semantic: index.search(
                "budget deadline", in: library.compactMap(MeetingSemanticSearch.document(for:)), ticket: try XCTUnwrap(index.ticket())))
        XCTAssertEqual(results.map(\.id), ["money"])
        XCTAssertEqual(results.map(\.match), [.exact])
        XCTAssertGreaterThan(results[0].score, 1)
    }

    func testUnrelatedShortAndEmptyQueriesFindNothing() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        for query in ["", " ", "bu", "the", "what is it", "xylograph"] {
            XCTAssertEqual(try related(index, query), [], query)
        }
    }

    func testWithoutAModelTheWordsStillWork() throws {
        let semantics = YapSemanticSearchIndex(provider: FakeEmbeddings(isAvailable: false))
        let index = MeetingSearchIndex(databaseURL: root.appendingPathComponent("meetings.sqlite"), semantics: semantics)
        defer { index.close() }
        library.forEach { index.upsert($0) }
        XCTAssertEqual(try related(semantics, "budget deadline"), [])
        XCTAssertEqual(index.search(query: "landlord"), ["flat"])
    }

    // MARK: Forgetting

    func testLockedAndLiveSessionsAreNeverRead() throws {
        let words = "Finance needs the spending numbers before the cutoff on Friday."
        XCTAssertNil(MeetingSemanticSearch.document(for: record("a", words, encrypted: true)))
        XCTAssertNil(MeetingSemanticSearch.document(for: record("a", words, status: .recording)))
        XCTAssertNil(MeetingSemanticSearch.document(for: record("a", "")))
        XCTAssertNotNil(MeetingSemanticSearch.document(for: record("a", words)))
        let open = record("b", words)
        XCTAssertEqual(MeetingSemanticSearch.readable(
            [record("a", words, encrypted: true), open, record("c", words, status: .recording), record("d", "")]),
            ["b": try XCTUnwrap(MeetingSemanticSearch.document(for: open)).version])

        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        XCTAssertEqual(try related(index, "budget deadline", [record("a", words, ambient: true, encrypted: true)]), [])
        XCTAssertEqual(index.vectorCount, 0)
    }

    func testRemovingASessionFromTheSearchIndexForgetsItsVectors() throws {
        let semantics = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let index = MeetingSearchIndex(databaseURL: root.appendingPathComponent("meetings.sqlite"), semantics: semantics)
        defer { index.close() }
        library.forEach { index.upsert($0) }
        let ticket = try XCTUnwrap(semantics.ticket())
        XCTAssertEqual(try related(semantics, "budget deadline").map(\.record.id), ["money"])
        XCTAssertTrue(semantics.documentIDs.contains("money"))

        // What the vault, Forget and Delete all call.
        index.remove(id: "money")
        XCTAssertFalse(semantics.documentIDs.contains("money"))
        XCTAssertEqual(MeetingSemanticSearch.related(
            to: "budget deadline", in: library, besides: [], index: semantics, ticket: ticket), [])

        // Other words: the old ones are not kept either.
        XCTAssertTrue(semantics.documentIDs.contains("flat"))
        index.upsert(record("flat", "We took the puppy for a walk in the park."))
        XCTAssertFalse(semantics.documentIDs.contains("flat"))
    }

    func testTheSharedIndexIsTheOneThatForgets() throws {
        XCTAssertNotNil(MeetingSearchIndex.shared.semantics)
    }

    /// Sealed by the recorder, in another process: the record still says it is open.
    func testASessionSealedOnDiskIsNotReturned() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        XCTAssertEqual(try related(index, "budget deadline").map(\.record.id), ["money"])
        try seal("money")
        XCTAssertEqual(try related(index, "budget deadline"), [])
        XCTAssertFalse(index.documentIDs.contains("money"))
    }

    private func seal(_ id: String) throws {
        let folder = root.appendingPathComponent(id)
        try Data("{}".utf8).write(to: folder.appendingPathComponent(AmbientVault.envelopeFileName))
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: folder))
    }

    /// Whether or not the search has to do with it: an exact match and one that is far off are
    /// not among what is found, and must lose their vectors all the same.
    func testWhatIsSealedOrGoneOnDiskIsNeitherReadNorKept() throws {
        let away: [(String) throws -> Void] = [
            { try self.seal($0) },
            { try FileManager.default.removeItem(at: self.root.appendingPathComponent($0)) },
        ]
        for remove in away {
            for (query, exact) in [("budget deadline", Set(["money"])), ("park puppy", [])] {
                let records = [
                    record("money", "Finance needs the spending numbers before the cutoff on Friday."),
                    record("dog", "We took the puppy for a walk in the park."),
                ]
                let provider = FakeEmbeddings(), index = YapSemanticSearchIndex(provider: provider)
                _ = try related(index, query, records, besides: exact)
                XCTAssertTrue(index.documentIDs.contains("money"))
                try remove("money")
                _ = try related(index, query, records, besides: exact)
                XCTAssertEqual(index.documentIDs, ["dog"])

                // One that never was in the index is not read in the first place.
                let read = NSMutableArray(), mutex = NSLock()
                provider.onAsk = { word in mutex.withLock { read.add(word) } }
                index.removeAll()
                _ = try related(index, query, records, besides: exact)
                XCTAssertFalse(read.contains("spending"))
                XCTAssertEqual(index.documentIDs, ["dog"])
                try? FileManager.default.removeItem(at: root.appendingPathComponent("money"))
            }
        }
    }

    /// Sealed by another process after the search looked at the folder, and before it was done.
    func testASessionSealedOnDiskDuringASearchKeepsNothing() throws {
        for query in ["budget deadline", "park puppy"] {
            let records = library
            let provider = FakeEmbeddings(), index = YapSemanticSearchIndex(provider: provider)
            let envelope = root.appendingPathComponent("money").appendingPathComponent(AmbientVault.envelopeFileName)
            provider.onAsk = { if $0 == "cutoff" { try? Data("{}".utf8).write(to: envelope) } }
            XCTAssertFalse(try related(index, query, records).contains { $0.record.id == "money" })
            XCTAssertEqual(index.documentIDs, ["flat", "dog"])
            try FileManager.default.removeItem(at: envelope)
        }
    }

    // MARK: On Screen

    private func search(_ gate: MeetingRelatedGate, _ index: YapSemanticSearchIndex) throws -> MeetingRelatedSearch {
        try XCTUnwrap(MeetingRelatedSearch(gate: gate, library: MeetingSearchIndex(
            databaseURL: root.appendingPathComponent("unused.sqlite"), semantics: index)))
    }

    /// The page searches again after an edit, and still has the list from before it: the old words
    /// are neither found nor read. Not until the library was read again, and then the new ones.
    func testAnEditIsNotUndoneByAnOldListOfSessions() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let library = MeetingSearchIndex(databaseURL: root.appendingPathComponent("meetings.sqlite"), semantics: index)
        defer { library.close() }
        let gate = MeetingRelatedGate(), old = record("money", "Finance needs the spending numbers before the cutoff on Friday.")
        let new = record("money", "The landlord sent the rental papers for the flat.")
        library.upsert(old)
        let before = try XCTUnwrap(MeetingRelatedSearch(gate: gate, library: library))
        let found = before.find("budget deadline", in: [old], besides: [])
        XCTAssertEqual(found.count, 1)
        library.upsert(new)
        XCTAssertEqual(before.admit(found, gate: gate, sessions: [old])?.shown(gate), [])
        let after = try XCTUnwrap(MeetingRelatedSearch(gate: gate, library: library))
        XCTAssertEqual(after.find("budget deadline", in: [old], besides: []), [])
        XCTAssertEqual(index.vectorCount, 0)
        XCTAssertEqual(after.find("apartment lease", in: [new], besides: []).map(\.record.id), ["money"])
        // Saved again with the same words, as after a new title.
        library.upsert(record("money", new.searchIndexText, title: "Flat"))
        XCTAssertFalse(library.isBehind(new))
        library.remove(id: "money")
        XCTAssertFalse(library.isBehind(old))
    }

    func testWhatWasFoundLeavesTheScreenWithTheGate() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        var gate = MeetingRelatedGate()
        let search = try search(gate, index)
        let found = search.find("budget deadline", in: library, besides: [])
        let results = try XCTUnwrap(search.admit(found, gate: gate, sessions: library))
        XCTAssertEqual(results.shown(gate).map(\.record.id), ["money"])
        XCTAssertEqual(MeetingRelatedResults().shown(gate), [])

        gate.withdraw()
        XCTAssertEqual(results.shown(gate), [])
        XCTAssertNil(search.admit(found, gate: gate, sessions: library), "it was on its way when the gate moved on")
    }

    /// The generation is the same, and the session is not: nothing has told the page yet.
    func testWhatWasFoundIsHeldToTheSessionsThereAreNow() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let gate = MeetingRelatedGate(), search = try search(gate, index), records = library
        let found = search.find("budget deadline", in: records, besides: [])
        func shown(_ sessions: [MeetingSessionRecord]) -> [String]? {
            search.admit(found, gate: gate, sessions: sessions)?.shown(gate).map(\.record.id)
        }
        XCTAssertEqual(shown(records), ["money"])
        XCTAssertEqual(shown(Array(records.dropFirst())), [], "deleted")
        XCTAssertEqual(shown([record("money", records[0].searchIndexText, encrypted: true)]), [], "sealed")
        XCTAssertEqual(shown([record("money", "The puppy is in the park.")]), [], "edited")
        XCTAssertFalse(index.documentIDs.contains("money"), "edited text evicts cached vectors")

        // Seal on disk between background search and UI admission: evicts vectors and invalidates
        // the old ticket permanently, even if the folder is later restored.
        let sealedSearch = try self.search(gate, index)
        let sealedFound = sealedSearch.find("budget deadline", in: records, besides: [])
        XCTAssertTrue(index.documentIDs.contains("money"))
        try seal("money")
        XCTAssertEqual(sealedSearch.admit(sealedFound, gate: gate, sessions: records)?.shown(gate).map(\.record.id), [], "sealed on disk only")
        XCTAssertFalse(index.documentIDs.contains("money"), "external seal evicts cached vectors")
        try FileManager.default.removeItem(at: root.appendingPathComponent("money"))
        library = [record("money", records[0].searchIndexText)] + records.dropFirst()
        XCTAssertEqual(sealedSearch.admit(sealedFound, gate: gate, sessions: library)?.shown(gate).map(\.record.id), [], "old ticket stays invalid after restoration")

        // Delete on disk between background search and UI admission: same eviction + ticket invalidation.
        let goneSearch = try self.search(gate, index)
        let goneFound = goneSearch.find("budget deadline", in: library, besides: [])
        XCTAssertTrue(index.documentIDs.contains("money"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("money"))
        XCTAssertEqual(goneSearch.admit(goneFound, gate: gate, sessions: library)?.shown(gate).map(\.record.id), [], "gone on disk only")
        XCTAssertFalse(index.documentIDs.contains("money"), "external deletion evicts cached vectors")
        library = [record("money", records[0].searchIndexText)] + records.dropFirst()
        XCTAssertEqual(goneSearch.admit(goneFound, gate: gate, sessions: library)?.shown(gate).map(\.record.id), [], "old ticket stays invalid after recreation")

        // A fresh search after restoration finds it again, and explicit eviction still clears it.
        let freshSearch = try self.search(gate, index)
        let freshFound = freshSearch.find("budget deadline", in: library, besides: [])
        XCTAssertEqual(freshSearch.admit(freshFound, gate: gate, sessions: library)?.shown(gate).map(\.record.id), ["money"])
        index.evict(["money"])
        XCTAssertEqual(freshSearch.admit(freshFound, gate: gate, sessions: library)?.shown(gate).map(\.record.id), [], "evicted")
    }

    /// Between the click and the seal the list of sessions and the disk are as they were.
    func testASessionBeingSealedIsNotSearchedAgain() throws {
        let words = "Finance needs the spending numbers before the cutoff on Friday."
        let records = [record("meeting", words), record("moment", words, ambient: true), record("other", words, ambient: true)]
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        var gate = MeetingRelatedGate()
        func found() throws -> Set<String> {
            Set(try search(gate, index).find("budget deadline", in: records, besides: []).map(\.record.id))
        }
        gate.withhold(["moment"])
        XCTAssertEqual(try found(), ["meeting", "other"])
        gate.withhold(["moment"])
        gate.release(["moment"])
        XCTAssertEqual(try found(), ["meeting", "other"], "sealed and forgotten, and only one of them is done")
        gate.release(["moment"])
        XCTAssertEqual(try found(), ["meeting", "moment", "other"])
        gate.withhold(nil)
        XCTAssertEqual(try found(), ["meeting"])
        gate.release(nil)
        XCTAssertEqual(try found(), ["meeting", "moment", "other"])
        XCTAssertEqual(gate.generation, 6)
    }

    @MainActor
    func testTheStoreMovesTheGateOnBeforeItReturns() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        store.homeCoverRoots = (covers: root, meetings: root)
        let moment = record("moment", "The puppy is in the park.", ambient: true)
        var last = store.relatedGate.generation
        func moved(_ what: String, line: UInt = #line) {
            XCTAssertGreaterThan(store.relatedGate.generation, last, what, line: line)
            last = store.relatedGate.generation
        }
        store.setPreviewAmbient(sessions: [moment], cues: [], loops: [], snapshot: .init())
        moved("the library was read again")
        store.meetingsRevision &+= 1
        moved("an edit")
        store.ambientMomentsWillSeal(["moment"])
        moved("a seal")
        XCTAssertFalse(store.relatedGate.allows(moment))
        store.ambientMomentsDidSeal(["moment"])
        moved("a seal is over")
        XCTAssertTrue(store.relatedGate.allows(moment))
        store.withholdRelated(nil)
        moved("Forget")
        XCTAssertFalse(store.relatedGate.allows(moment))
        store.releaseRelated(nil)
        moved("Forget is over")
        NotificationCenter.default.post(name: MeetingSearchIndex.didForget, object: MeetingSearchIndex.shared)
        moved("the index forgot a session")
    }

    @MainActor
    func testTheIndexTellsWhenItForgets() throws {
        let index = MeetingSearchIndex(databaseURL: root.appendingPathComponent("meetings.sqlite"))
        defer { index.close() }
        let told = NSMutableArray()
        let watch = MeetingRelatedWatch(index) { told.add(Thread.isMainThread) }
        index.upsert(library[0])
        XCTAssertEqual(told.count, 1)
        index.remove(id: "money")
        XCTAssertEqual(told.count, 2, "deleted on the main thread: told before it returns")
        // The recorder, on its own thread: told on the main thread, and once for many.
        let other = library[1], done = DispatchGroup()
        DispatchQueue.global().async(group: done) { for _ in 0..<5 { index.upsert(other) } }
        done.wait()
        XCTAssertEqual(told.count, 2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(told as? [Bool], [true, true, true])
        withExtendedLifetime(watch) {}
    }

    /// What was found is only ever read through the gate, and leaves with the moment.
    func testThePagesReadWhatWasFoundThroughTheGate() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        func source(_ file: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
        }
        func body(_ start: String, _ text: String) throws -> String {
            let rest = try XCTUnwrap(text.components(separatedBy: start).dropFirst().first, start)
            return try XCTUnwrap(rest.components(separatedBy: "\n    }\n").first)
        }
        let ambient = try source("Meeting/AmbientTimelineView.swift")
        for start in ["private func forget(_ m: AmbientTimelineMoment) {", "private func lockPlaintextMoment(_ m: AmbientTimelineMoment) {"] {
            XCTAssertTrue(try body(start, ambient).contains("page.dropRelated()"), start)
        }
        let reads = ambient.components(separatedBy: "\n").filter {
            ($0.contains("page.related") || $0.contains("page.relatedLines")) && !$0.contains("page.relatedGeneration") && !$0.contains("page.related = ")
                && !$0.contains("page.relatedLines = ")
        }
        XCTAssertEqual(reads.count, 2, "\(reads)")
        XCTAssertTrue(reads.allSatisfy { $0.contains("showsRelated ?") }, "\(reads)")
        for line in try source("Meeting/MeetingViews.swift").components(separatedBy: "\n")
        where line.contains("librarySearchRelated") && !line.contains("librarySearchRelated = ") {
            XCTAssertTrue(line.contains("librarySearchRelated.shown(store.relatedGate)"), line)
        }
        let app = try source("App.swift")
        XCTAssertEqual(app.components(separatedBy: "withholdRelated(").count, 3)
        XCTAssertEqual(app.components(separatedBy: "releaseRelated(").count, 3)
    }

    func testALockedMomentIsNotAmongTheRelatedOnes() throws {
        let words = "Finance needs the spending numbers before the cutoff on Friday."
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let open = record("open", words, day: 2, ambient: true), sealed = record("sealed", words, day: 1, ambient: true)
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let found = try related(index, "budget deadline", [open, sealed])
        XCTAssertEqual(Set(found.map(\.record.id)), ["open", "sealed"])
        // Sealed between the search and the drawing of it.
        let moments = AmbientTimelineStore.moments(
            from: [open, record("sealed", words, day: 1, ambient: true, encrypted: true)], loops: [])
        let groups = AmbientTimelineView.relatedGroups(found, moments: moments, calendar: calendar)
        XCTAssertEqual(groups.flatMap(\.items).map(\.id), [AmbientTimelineItem.moment(try XCTUnwrap(moments.first { $0.id == "open" })).id])
    }

    // MARK: At The Same Time

    /// Sealed after the page read its sessions and before it searched them: the page still has the
    /// words, and they must not get into the index again.
    func testAnOldListOfSessionsDoesNotBringASealedOneBack() throws {
        let semantics = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let index = MeetingSearchIndex(databaseURL: root.appendingPathComponent("meetings.sqlite"), semantics: semantics)
        defer { index.close() }
        let ticket = try XCTUnwrap(semantics.ticket()), sessions = library
        index.remove(id: "money")
        XCTAssertEqual(MeetingSemanticSearch.related(
            to: "park puppy", in: sessions, besides: [], index: semantics, ticket: ticket).map(\.record.id), ["dog"])
        XCTAssertEqual(semantics.documentIDs, ["flat", "dog"])
    }

    /// Both pages take the ticket before they wait for anything.
    func testThePagesTakeTheTicketWithTheSessions() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper/Meeting")
        for (file, function) in [("MeetingViews.swift", "func runLibrarySearch() async {"),
                                 ("AmbientTimelineView.swift", "func loadDocs() async {")] {
            let source = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            let body = try XCTUnwrap(source.components(separatedBy: function).dropFirst().first)
            let ticket = try XCTUnwrap(body.range(of: ".relatedSearch()")), wait = try XCTUnwrap(body.range(of: "await "))
            XCTAssertLessThan(ticket.lowerBound, wait.lowerBound, file)
        }
    }

    func testASessionSealedWhileItIsReadDoesNotComeBack() throws {
        let provider = FakeEmbeddings()
        let index = YapSemanticSearchIndex(provider: provider)
        provider.onAsk = { if $0 == "cutoff" { index.evict(["money"]) } }
        XCTAssertEqual(try related(index, "budget deadline"), [])
        XCTAssertFalse(index.documentIDs.contains("money"))
    }

    func testACancelledSearchSaysNothing() async throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let ticket = try XCTUnwrap(index.ticket()), records = library
        let task = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return MeetingSemanticSearch.related(to: "budget deadline", in: records, besides: [], index: index, ticket: ticket)
        }
        task.cancel()
        let found = await task.value
        XCTAssertEqual(found, [])
        XCTAssertEqual(index.vectorCount, 0)
    }

    // MARK: Apple's Vectors

    func testAppleVectorsFindTheIdeaAndNotTheNoise() throws {
        let apple = YapAppleEmbeddings.shared
        XCTAssertNil(apple.sentenceVector(for: "nuqneH", language: "tlh"))
        guard apple.hasSentenceVectors(for: "en"), apple.hasWordVectors(for: "en") else {
            throw XCTSkip("This Mac has no English embeddings")
        }
        let records = [
            record("budget", "We have to finish the spending plan before the end of the month."),
            record("lease", "The landlord wants us to sign the rental agreement for the flat."),
            record("flight", "We need to reserve seats with the airline before prices go up."),
            record("noise", "The build is failing because of a missing header file. Can you believe how loud that concert was? "
                + "My dog ate the leftovers and got sick last night. The cat keeps scratching the couch."),
        ]
        let index = YapSemanticSearchIndex(provider: apple)
        for (query, id) in [("budget deadline", "budget"), ("apartment lease", "lease"), ("flight booking", "flight")] {
            XCTAssertNil(MeetingStore.searchMatch(query: query, in: try XCTUnwrap(records.first { $0.id == id })))
            XCTAssertEqual(try related(index, query, records).first?.record.id, id, query)
        }
        for unrelated in ["zebra migration", "volcano", "photography"] {
            XCTAssertEqual(try related(index, unrelated, records), [], unrelated)
        }
    }

    /// Not a word of what was said, nor a vector of it, is written by this.
    func testNothingIsWrittenToDisk() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        XCTAssertEqual(try related(index, "budget deadline").count, 1)
        // The folders of the sessions, which the test made, and nothing in them.
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted(), ["dog", "flat", "money"])
    }
}
