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
        MeetingSessionRecord(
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
        XCTAssertEqual(MeetingSemanticSearch.readableIDs([record("a", words, encrypted: true), record("b", words)]), ["b"])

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
        let folder = root.appendingPathComponent("money")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(try related(index, "budget deadline").map(\.record.id), ["money"])
        try Data("{}".utf8).write(to: folder.appendingPathComponent(AmbientVault.envelopeFileName))
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: folder))
        XCTAssertEqual(try related(index, "budget deadline"), [])
        XCTAssertFalse(index.documentIDs.contains("money"))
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
            let ticket = try XCTUnwrap(body.range(of: ".ticket()")), wait = try XCTUnwrap(body.range(of: "await "))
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
        _ = try related(index, "budget deadline")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}
