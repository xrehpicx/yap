import Combine
import XCTest
@testable import YapCore
@testable import YapSemantics

/// Vectors anybody can work out by hand: every word belongs to one idea, and every idea is its
/// own direction. A sentence is the sum of its words.
private final class FakeEmbeddings: SentenceEmbeddingProviding, @unchecked Sendable {
    static let ideas = [
        ["budget", "spending", "finance", "money"], ["deadline", "friday", "cutoff"],
        ["apartment", "flat", "home"], ["lease", "rental", "landlord"],
        ["flight", "plane", "airport"], ["booking", "tickets", "reserved"], ["dog", "puppy", "walked"],
    ]

    let usesWords: Bool
    let usesSentences: Bool
    var isAvailable = true
    /// Called for every sentence and word, before it is answered.
    var onAsk: (@Sendable (String) -> Void)?
    private let mutex = NSLock()
    private var askedFor: [String] = []

    init(usesWords: Bool = true, usesSentences: Bool = true) {
        self.usesWords = usesWords
        self.usesSentences = usesSentences
    }

    var asked: [String] { mutex.withLock { askedFor } }

    private func note(_ text: String) {
        mutex.withLock { askedFor.append(text) }
        onAsk?(text)
    }

    func language(of text: String) -> String? { isAvailable ? "en" : nil }

    private func sum(_ text: String) -> [Float]? {
        // Not at length one, on purpose: that is for the index to do.
        var vector = [Float](repeating: 0, count: Self.ideas.count)
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
            if let idea = Self.ideas.firstIndex(where: { $0.contains(String(word)) }) { vector[idea] += 3 }
        }
        return vector.contains { $0 != 0 } ? vector : nil
    }

    func sentenceVector(for text: String, language: String) -> [Float]? {
        note(text)
        return isAvailable && usesSentences ? sum(text) : nil
    }

    func hasWordVectors(for language: String) -> Bool { usesWords }

    func wordVector(for word: String, language: String) -> [Float]? {
        note(word)
        return isAvailable && usesWords ? sum(word) : nil
    }
}

private func document(_ id: String, _ turns: String...) -> YapSemanticDocument {
    YapSemanticDocument(id: id, passages: turns.enumerated().map { YapSemanticPassage(id: "\(id)-\($0)", text: $1) })
}

final class YapSemanticSearchTests: XCTestCase {
    private let library = [
        document("money", "The puppy walked home early today.", "Finance needs the spending numbers before the cutoff on Friday."),
        document("home", "The landlord sent the rental papers for the flat."),
        document("trip", "I reserved plane tickets on the way to the airport."),
        document("dog", "The puppy walked and walked with the other dog."),
    ]

    private func ids(_ query: String, _ index: YapSemanticSearchIndex, _ documents: [YapSemanticDocument]? = nil) throws -> [String] {
        index.search(query, in: documents ?? library, ticket: try XCTUnwrap(index.ticket())).map(\.documentID)
    }

    // MARK: - Finding

    func testFindsTheIdeaWithoutTheWords() throws {
        for (words, sentences) in [(true, true), (false, true), (true, false)] {
            let index = YapSemanticSearchIndex(provider: FakeEmbeddings(usesWords: words, usesSentences: sentences))
            XCTAssertEqual(try ids("budget deadline", index), ["money"], "\(words) \(sentences)")
            XCTAssertEqual(try ids("apartment lease", index), ["home"], "\(words) \(sentences)")
            XCTAssertEqual(try ids("flight booking", index), ["trip"], "\(words) \(sentences)")
        }
        XCTAssertEqual(try ids("budget deadline", YapSemanticSearchIndex(
            provider: FakeEmbeddings(usesWords: false, usesSentences: false))), [])
    }

    func testAHitIsTheTurnThatIsClosest() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let hit = try XCTUnwrap(index.search("budget deadline", in: library, ticket: XCTUnwrap(index.ticket())).first)
        XCTAssertEqual(hit.passageID, "money-1")
        XCTAssertEqual(hit.text, "Finance needs the spending numbers before the cutoff on Friday.")
        XCTAssertGreaterThan(hit.score, 0.46)
        XCTAssertLessThanOrEqual(hit.score, 1)
    }

    func testWhatIsNotCloseEnoughIsNotFound() throws {
        let documents = [document("far", "Money for the dog and the plane and the flat and the landlord.")]
        for usesWords in [true, false] {
            let provider = FakeEmbeddings(usesWords: usesWords)
            XCTAssertEqual(try ids("deadline", YapSemanticSearchIndex(provider: provider), documents), [])
            var strict = YapSemanticSearchIndex.Configuration()
            strict.minimumScore = 1.01
            strict.minimumSentenceSimilarity = 1.01
            XCTAssertEqual(try ids("budget deadline", YapSemanticSearchIndex(provider: provider, configuration: strict)), [])
        }
        // A cosine of 0.45 between sentences is under 0.55, and is only found when asked for.
        let sentences = FakeEmbeddings(usesWords: false)
        XCTAssertEqual(try ids("budget", YapSemanticSearchIndex(provider: sentences), documents), [])
        var loose = YapSemanticSearchIndex.Configuration()
        loose.minimumSentenceSimilarity = 0.4
        XCTAssertEqual(try ids("budget", YapSemanticSearchIndex(provider: sentences, configuration: loose), documents), ["far"])
    }

    func testEmptyShortAndEmptyWordedQueriesFindNothing() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        for query in ["", "   ", "a", "bu", "what about the", "xylograph", "Zbigniew Przybylski budget"] {
            XCTAssertEqual(try ids(query, index), [], query)
        }
        XCTAssertEqual(try ids("budget", index, []), [])
    }

    func testFillerIsNotTakenIn() throws {
        let provider = FakeEmbeddings()
        let index = YapSemanticSearchIndex(provider: provider)
        XCTAssertEqual(try ids("budget", index, [document("a", "", "Budget.", "Budget, money.", "   ")]), [])
        XCTAssertEqual(index.vectorCount, 0)
    }

    func testWithoutAModelThereIsNothingAndNoHarm() throws {
        let provider = FakeEmbeddings()
        provider.isAvailable = false
        let index = YapSemanticSearchIndex(provider: provider)
        XCTAssertEqual(try ids("budget deadline", index), [])
        XCTAssertEqual(index.vectorCount, 0)
        XCTAssertEqual(YapHybridSearch.fuse(exact: ["b", "a"], semantic: []).map(\.id), ["b", "a"])
    }

    func testTheSameSearchGivesTheSameAnswer() throws {
        let twins = (0..<20).map { document("d\($0)", "Finance needs the spending numbers before the cutoff.") }
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let first = try ids("budget deadline", index, twins)
        XCTAssertEqual(first, (0..<12).map { "d\($0)" })
        for _ in 0..<5 { XCTAssertEqual(try ids("budget deadline", index, twins), first) }
    }

    func testWhatIsKnownIsNotWorkedOutAgain() throws {
        let provider = FakeEmbeddings()
        let index = YapSemanticSearchIndex(provider: provider)
        _ = try ids("budget deadline", index)
        let before = provider.asked.count
        _ = try ids("budget deadline", index)
        // The query, and nothing of the library.
        XCTAssertEqual(provider.asked.count - before, 3)
    }

    func testTheCacheIsBounded() throws {
        var small = YapSemanticSearchIndex.Configuration()
        small.cachedPassages = 10
        small.cachedSentences = 3
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings(), configuration: small)
        let many = (0..<50).map { document("d\($0)", "Finance needs the spending numbers before the cutoff.") }
        _ = try ids("budget deadline", index, many)
        XCTAssertLessThanOrEqual(index.documentIDs.count, 10)
    }

    // MARK: - Vectors And Text

    func testVectorsAreAtLengthOne() throws {
        let vector = try XCTUnwrap(YapVectorMath.normalized((1...19).map(Float.init)))
        XCTAssertEqual(YapVectorMath.dot(vector, vector), 1, accuracy: 1e-5)
        XCTAssertEqual(YapVectorMath.dot([1, 2, 3], [4, 5, 6]), 32)
        XCTAssertEqual(YapVectorMath.dot([1, 2], [1, 2, 3]), 0)
        XCTAssertNil(YapVectorMath.normalized([]))
        XCTAssertNil(YapVectorMath.normalized([0, 0]))
        XCTAssertNil(YapVectorMath.normalized([.nan, 1]))
    }

    func testLongTurnsAreCutAndNothingIsLost() {
        XCTAssertEqual(YapSemanticText.stretches(of: ""), [])
        XCTAssertEqual(YapSemanticText.stretches(of: "Right. We sign on Friday. I will call them later then. Yes."),
                       ["Right. We sign on Friday.", "I will call them later then. Yes."])
        let unpunctuated = (0..<100).map { "w\($0)" }.joined(separator: " ")
        let cut = YapSemanticText.stretches(of: unpunctuated)
        XCTAssertGreaterThan(cut.count, 2)
        XCTAssertEqual(cut.joined(separator: " "), unpunctuated)
        XCTAssertEqual(YapSemanticText.contentWords(in: "It’s the landlord's budget, isn't it?", language: "en"), ["landlord", "budget", "isn't"])
    }

    // MARK: - Both Searches As One

    func testExactComesFirstAndRelatedIsMarked() {
        func hit(_ id: String, _ score: Double, _ text: String = "") -> YapSemanticHit {
            YapSemanticHit(documentID: id, passageID: "p", text: text, score: score)
        }
        let results = YapHybridSearch.fuse(
            exact: ["old", "new", "old"], semantic: [hit("far", 0.5), hit("new", 0.99), hit("near", 0.9), hit("far", 0.6, "best")])
        XCTAssertEqual(results.map(\.id), ["old", "new", "near", "far"])
        XCTAssertEqual(results.map(\.match), [.exact, .exact, .related, .related])
        XCTAssertEqual(results.map(\.score), results.map(\.score).sorted(by: >))
        XCTAssertGreaterThan(results[1].score, 1)
        XCTAssertEqual(results[3].passage?.text, "best")
        XCTAssertNil(results[0].passage)
        XCTAssertEqual(YapHybridSearch.related(to: ["near"], semantic: [hit("near", 1), hit("far", 0.5)]).map(\.documentID), ["far"])
        XCTAssertEqual(YapHybridSearch.fuse(exact: [], semantic: []), [])
    }

    // MARK: - Forgetting

    func testPrivacyLockForgetsEverythingAtOnce() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let ticket = try XCTUnwrap(index.ticket())
        let hits = index.search("budget deadline", in: library, ticket: ticket)
        XCTAssertFalse(hits.isEmpty)
        XCTAssertGreaterThan(index.vectorCount, 0)

        index.setLocked(true)
        XCTAssertEqual(index.vectorCount, 0)
        XCTAssertEqual(index.documentIDs, [])
        XCTAssertNil(index.ticket())
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
        XCTAssertEqual(index.current(hits, ticket: ticket), [])

        // What was asked before the lock is not answered after it either.
        index.setLocked(false)
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
        XCTAssertEqual(index.current(hits, ticket: ticket), [])
        XCTAssertEqual(try ids("budget deadline", index), ["money"])
    }

    func testWhatIsEvictedIsGoneWithItsWords() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let ticket = try XCTUnwrap(index.ticket())
        let hits = index.search("budget deadline", in: library, ticket: ticket)
        index.evict(["money"])
        XCTAssertEqual(index.documentIDs, ["home", "trip", "dog"])
        XCTAssertEqual(index.current(hits, ticket: ticket), [])
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
        index.retain(only: [:])
        XCTAssertEqual(index.vectorCount, 0, "a word nobody says any more is still there")
        XCTAssertEqual(index.search("apartment lease", in: library, ticket: ticket), [])
        XCTAssertEqual(try ids("apartment lease", index), ["home"])
    }

    func testAWordTwoOfThemSayStaysForTheOther() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let two = [document("a", "The spending is over the cutoff."), document("b", "The spending is over the cutoff.")]
        XCTAssertEqual(try ids("budget deadline", index, two), ["a", "b"])
        index.evict(["a"])
        XCTAssertEqual(try ids("budget deadline", index, [two[1]]), ["b"])
    }

    func testChangedWordsReplaceTheOldOnes() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        XCTAssertEqual(try ids("budget deadline", index), ["money"])
        let edited = [document("money", "The puppy walked home early today.")]
        XCTAssertEqual(try ids("budget deadline", index, edited), [])
    }

    /// The lock engages, or the meeting is deleted, while its words are getting their vectors.
    func testWhatIsForgottenDuringASearchDoesNotComeBack() throws {
        for engage in [
            { @Sendable (index: YapSemanticSearchIndex) in index.setLocked(true) },
            { @Sendable (index: YapSemanticSearchIndex) in index.evict(["money"]) },
        ] {
            for moment in ["spending", "Finance needs the spending numbers before the cutoff on Friday."] {
                let provider = FakeEmbeddings()
                let index = YapSemanticSearchIndex(provider: provider)
                provider.onAsk = { if $0 == moment { engage(index) } }
                XCTAssertEqual(try ids("budget deadline", index), [], moment)
                XCTAssertFalse(index.documentIDs.contains("money"), moment)
            }
        }
    }

    private func versions(_ documents: [YapSemanticDocument]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: documents.map { ($0.id, $0.version) })
    }

    /// Deleted while its very first vectors are being made: it is not in the index yet, so there
    /// is nothing there to forget.
    func testAFirstBuildDoesNotOutliveTheDocument() throws {
        let edited = document("money", "The puppy walked home early today.")
        for (now, left) in [([library[1], library[2], library[3]], ["home", "trip", "dog"]),
                            ([edited, library[1], library[2], library[3]], ["home", "trip", "dog"])] {
            for knewIt in [true, false] {
                let provider = FakeEmbeddings()
                let index = YapSemanticSearchIndex(provider: provider)
                if knewIt { index.retain(only: versions(library)) }
                let ticket = try XCTUnwrap(index.ticket()), next = versions(now)
                provider.onAsk = { if $0 == "spending" { index.retain(only: next) } }
                XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
                provider.onAsk = nil
                XCTAssertFalse(index.documentIDs.contains("money"))
                // The others are the same as at the ticket, where that is known, and go on.
                XCTAssertEqual(index.documentIDs, knewIt ? Set(left) : [])
                XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
                XCTAssertEqual(try ids("puppy", index, now).contains("money"), now.count == 4)
            }
        }
    }

    func testWhatWasEditedIsNotFoundWithAnOldTicket() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        index.retain(only: versions(library))
        let ticket = try XCTUnwrap(index.ticket())
        let hits = index.search("budget deadline", in: library, ticket: ticket)
        XCTAssertEqual(hits.map(\.documentID), ["money"])
        index.retain(only: versions(library))
        XCTAssertEqual(index.current(hits, ticket: ticket), hits, "nothing changed")
        XCTAssertTrue(index.documentIDs.contains("money"))

        var changed = versions(library)
        changed["money"]! += 1
        index.retain(only: changed)
        XCTAssertFalse(index.documentIDs.contains("money"))
        XCTAssertEqual(index.current(hits, ticket: ticket), [])
        // Changed back, or gone and back: still not what the old ticket was taken for.
        index.retain(only: versions(library))
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
        index.retain(only: [:])
        index.retain(only: versions(library))
        XCTAssertEqual(index.search("apartment lease", in: library, ticket: ticket), [])
        XCTAssertEqual(try ids("budget deadline", index), ["money"])
    }

    /// `retain` forgets which ones were evicted, and must not make their old tickets good again.
    func testAnEvictionOutlastsTheNextRetain() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        index.retain(only: versions(library))
        let ticket = try XCTUnwrap(index.ticket())
        index.evict(["money"])
        XCTAssertEqual(index.remembered.evictions, 1)
        index.retain(only: versions(library))
        XCTAssertEqual(index.remembered.evictions, 0)
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [])
        XCTAssertEqual(index.search("apartment lease", in: library, ticket: ticket).map(\.documentID), ["home"])
    }

    func testEvictionsAreNotRememberedForEver() throws {
        var small = YapSemanticSearchIndex.Configuration()
        small.rememberedEvictions = 8
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings(), configuration: small)
        let ticket = try XCTUnwrap(index.ticket())
        for turn in 0..<100 {
            index.evict([turn == 0 ? "money" : "d\(turn)"])
            XCTAssertLessThanOrEqual(index.remembered.evictions, 8)
        }
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket), [], "forgotten, and so allowed again")
        XCTAssertEqual(try ids("budget deadline", index), ["money"])
    }

    func testOneEndlessDocumentStaysWithinTheCap() throws {
        let turn = "Finance needs the spending numbers before the cutoff."
        let endless = YapSemanticDocument(id: "endless", passages: (0..<500).map {
            YapSemanticPassage(id: "\($0)", text: $0 == 499 ? "The landlord sent the rental papers for the flat." : turn)
        })
        for path in [\YapSemanticSearchIndex.Configuration.passagesPerDocument, \.cachedPassages, \.passagesPerSearch] {
            var small = YapSemanticSearchIndex.Configuration()
            small[keyPath: path] = 20
            let provider = FakeEmbeddings(usesWords: false)
            let index = YapSemanticSearchIndex(provider: provider, configuration: small)
            XCTAssertEqual(try ids("budget deadline", index, [endless]), ["endless"])
            // Twenty turns and the query.
            XCTAssertLessThanOrEqual(provider.asked.count, 21)
            XCTAssertLessThanOrEqual(index.vectorCount, 20)
            XCTAssertEqual(try ids("apartment lease", index, [endless]), [], "past the cap")
        }
    }

    func testDocumentsWithNothingInThemAreNotKept() throws {
        var small = YapSemanticSearchIndex.Configuration()
        small.rememberedEmpties = 10
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings(), configuration: small)
        let read = NSMutableArray()
        let empty = (0..<50).map { number in
            YapSemanticDocument(id: "e\(number)", version: 1) {
                read.add(number)
                return [YapSemanticPassage(id: "p", text: number % 2 == 0 ? "Yeah." : "The xylograph of the budget")]
            }
        }
        XCTAssertEqual(try ids("budget deadline", index, empty), [])
        XCTAssertEqual(index.documentIDs, [])
        XCTAssertEqual(index.vectorCount, 0, "one known word is not a passage, and is not kept")
        XCTAssertLessThanOrEqual(index.remembered.empties, 10)
        // Those that are remembered are not read again, until they change or are forgotten.
        read.removeAllObjects()
        _ = try ids("budget deadline", index, [empty[49]])
        XCTAssertEqual(read.count, 0)
        index.evict(["e49"])
        _ = try ids("budget deadline", index, [empty[49]])
        XCTAssertEqual(read.count, 1)
        index.setLocked(true)
        XCTAssertEqual(index.remembered.empties, 0)
    }

    func testACancelledSearchStopsAndSaysNothing() throws {
        let provider = FakeEmbeddings()
        let index = YapSemanticSearchIndex(provider: provider)
        let ticket = try XCTUnwrap(index.ticket())
        XCTAssertEqual(index.search("budget deadline", in: library, ticket: ticket, isCancelled: { true }), [])
        XCTAssertEqual(provider.asked, [])
        let many = (0..<200).map { document("d\($0)", "Finance needs the spending numbers before the cutoff.") }
        XCTAssertEqual(index.search("budget deadline", in: many, ticket: ticket, isCancelled: { index.documentIDs.count >= 5 }), [])
        XCTAssertLessThan(index.documentIDs.count, 10)
    }

    func testManyAtOnceNeverReturnWhatIsLocked() throws {
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let secret = document("secret", "Finance needs the spending numbers before the cutoff.")
        let open = document("open", "The spending is over the cutoff again.")
        let failures = NSMutableArray()
        let mutex = NSLock()
        DispatchQueue.concurrentPerform(iterations: 400) { turn in
            switch turn % 5 {
            case 0: index.evict(["secret"])
            case 1: index.setLocked(true); index.setLocked(false)
            default:
                guard let ticket = index.ticket() else { return }
                let isSealed = turn % 2 == 0
                if isSealed { index.evict(["secret"]) }
                let hits = index.search("budget deadline", in: [secret, open], ticket: ticket)
                if isSealed, hits.contains(where: { $0.documentID == "secret" }) {
                    mutex.withLock { failures.add(turn) }
                }
            }
        }
        XCTAssertEqual(failures.count, 0)
        index.setLocked(true)
        XCTAssertEqual(index.vectorCount, 0)
    }

    // MARK: - The Tabs' Model

    @MainActor
    func testTheModelFindsAfterThePauseAndOnlyForTheLastWords() async {
        let model = YapSemanticSearchModel(provider: FakeEmbeddings(), pause: .milliseconds(5))
        model.update(.meetings, library)
        for typed in ["bud", "budget", "budget dead", "budget deadline "] { model.search(.meetings, for: typed) }
        XCTAssertEqual(model.hits(.meetings, for: "budget deadline"), [])
        await model.settle(.meetings)
        XCTAssertEqual(model.hits(.meetings, for: "budget deadline").map(\.documentID), ["money"])
        XCTAssertEqual(model.hits(.meetings, for: "budget"), [])
        XCTAssertEqual(model.hits(.ambient, for: "budget deadline"), [])
        model.search(.meetings, for: "")
        XCTAssertTrue(model.found.isEmpty)
    }

    @MainActor
    func testTheModelTakesDownWhatIsLockedOrDeletedBeforeItReturns() async {
        let model = YapSemanticSearchModel(provider: FakeEmbeddings(), pause: .zero)
        let twins = [document("a", "The spending is over the cutoff."), document("b", "The spending is over the cutoff.")]
        model.update(.ambient, twins)
        model.search(.ambient, for: "budget deadline")
        await model.settle(.ambient)
        XCTAssertEqual(model.hits(.ambient, for: "budget deadline").map(\.documentID), ["a", "b"])

        model.update(.ambient, [twins[1]])
        XCTAssertEqual(model.hits(.ambient, for: "budget deadline").map(\.documentID), ["b"])
        XCTAssertEqual(model.index(.ambient).documentIDs, ["b"])

        model.setLocked(true)
        XCTAssertEqual(model.hits(.ambient, for: "budget deadline"), [])
        XCTAssertEqual(model.index(.ambient).vectorCount, 0)
        await model.settle(.ambient)
        model.search(.ambient, for: "budget")
        await model.settle(.ambient)
        XCTAssertTrue(model.found.isEmpty)
        XCTAssertEqual(model.index(.ambient).vectorCount, 0)
    }

    @MainActor
    func testALockWhileTheModelSearchesLeavesNothing() async {
        let provider = FakeEmbeddings()
        let model = YapSemanticSearchModel(provider: provider, pause: .zero)
        model.update(.meetings, library)
        let started = expectation(description: "started")
        started.assertForOverFulfill = false
        provider.onAsk = { _ in started.fulfill(); Thread.sleep(forTimeInterval: 0.002) }
        model.search(.meetings, for: "budget deadline")
        await fulfillment(of: [started], timeout: 10)
        model.setLocked(true)
        XCTAssertEqual(model.index(.meetings).vectorCount, 0)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(model.found.isEmpty)
        XCTAssertEqual(model.index(.meetings).vectorCount, 0)
    }

    func testLockedAndUnfinishedMeetingsAreNotDocuments() throws {
        func meeting(locked: Bool, recording: Bool = false) throws -> YapMeetingLibraryEntry {
            let session = YapMeetingSession(title: "Money", notes: "Ask finance about the spending numbers")
            var entry = try XCTUnwrap(YapMeetingLibrary.entries(sessions: [session], vibes: [], turns: [
                YapTranscriptTurn(speaker: "Maya", text: "The spending is over the cutoff.", sessionId: session.id),
            ]).first)
            entry.isLocked = locked
            entry.isRecording = recording
            return entry
        }
        XCTAssertNil(YapSemanticDocument(meeting: try meeting(locked: true)))
        XCTAssertNil(YapSemanticDocument(meeting: try meeting(locked: false, recording: true)))
        let texts = try XCTUnwrap(YapSemanticDocument(meeting: try meeting(locked: false))).passages().map(\.text)
        XCTAssertTrue(texts.contains("The spending is over the cutoff."))
        XCTAssertTrue(texts.contains("Ask finance about the spending numbers"))
    }

    func testRelatedMomentsAreTheOnesOnTheTimelineWithoutTheWords() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func said(_ text: String, _ hours: Double) -> YapTranscriptTurn {
            YapTranscriptTurn(speaker: "Maya", text: text, timestamp: start.addingTimeInterval(hours * 3600))
        }
        let turns = [said("The spending is over the cutoff.", 0), said("The budget is due.", 5), said("The puppy walked home.", 30)]
        var timeline = YapAmbientTimelineSnapshot()
        timeline.update(days: YapAmbientTimeline.days(turns: turns))
        let episodes = timeline.days.flatMap(\.items).compactMap { item -> YapAmbientEpisode? in
            if case .episode(let episode) = item { return episode } else { return nil }
        }
        XCTAssertEqual(episodes.count, 3)
        let index = YapSemanticSearchIndex(provider: FakeEmbeddings())
        let documents = episodes.map(YapSemanticDocument.init(episode:))
        let hits = index.search("budget", in: documents, ticket: try XCTUnwrap(index.ticket()))
        let spending = try XCTUnwrap(hits.first { $0.text.contains("spending") })

        timeline.search(for: "budget")
        let related = YapRelatedMoment.moments(for: hits, in: timeline)
        XCTAssertEqual(related.map(\.line), ["The spending is over the cutoff."], "the other one has the word")
        XCTAssertEqual(related[0].id, spending.documentID)
        XCTAssertEqual(related[0].speaker, "Maya")
        XCTAssertEqual(related[0].saidAt, start)
        XCTAssertTrue(timeline.rows(on: related[0].day).contains { $0.id == related[0].itemID })

        // Deleted since: a hit alone brings nothing back.
        timeline.update(days: YapAmbientTimeline.days(turns: Array(turns.dropFirst())))
        XCTAssertEqual(YapRelatedMoment.moments(for: hits, in: timeline), [])
    }

    // MARK: - Apple's Vectors

    func testAppleHasNoModelForSomeLanguagesAndSaysSo() {
        let apple = YapAppleEmbeddings()
        XCTAssertFalse(apple.hasSentenceVectors(for: "tlh"))
        XCTAssertNil(apple.sentenceVector(for: "nuqneH", language: "tlh"))
        XCTAssertNil(apple.wordVector(for: "nuqneH", language: "tlh"))
        XCTAssertNil(apple.sentenceVector(for: "", language: "en"))
    }

    /// The real vectors, on turns that share no word with what is searched for.
    func testAppleVectorsFindTheIdeaAndNotTheNoise() throws {
        let apple = YapAppleEmbeddings.shared
        guard apple.hasSentenceVectors(for: "en"), apple.hasWordVectors(for: "en") else {
            throw XCTSkip("This system has no English embeddings")
        }
        XCTAssertEqual(apple.sentenceVector(for: "We sign on Friday.", language: "en")?.count, 512)
        let documents = [
            document("budget", "We have to finish the spending plan before the end of the month."),
            document("lease", "The landlord wants us to sign the rental agreement for the flat."),
            document("flight", "We need to reserve seats with the airline before prices go up."),
            document("noise", "Yeah no that sounds good to me.", "The build is failing because of a missing header file.",
                     "Can you believe how loud that concert was?", "Turn left at the light and keep going for two miles.",
                     "My dog ate the leftovers and got sick last night.", "The logo should be a bit bigger and more to the left.",
                     "Could you turn the music down a little please?", "The cat keeps scratching the couch."),
        ]
        let index = YapSemanticSearchIndex(provider: apple)
        XCTAssertEqual(try ids("budget deadline", index, documents).first, "budget")
        XCTAssertEqual(try ids("apartment lease", index, documents).first, "lease")
        XCTAssertEqual(try ids("flight booking", index, documents).first, "flight")
        for unrelated in ["zebra migration", "volcano", "church", "photography", "gardening tips", "quantum physics"] {
            XCTAssertEqual(try ids(unrelated, index, documents), [], unrelated)
        }
    }

    /// What a system without the sentence model has, as the iOS Simulator is.
    func testAppleWordVectorsAloneFindTheIdeaAndNotTheNoise() throws {
        struct WordsOnly: SentenceEmbeddingProviding {
            let apple = YapAppleEmbeddings.shared
            func language(of text: String) -> String? { apple.language(of: text) }
            func sentenceVector(for text: String, language: String) -> [Float]? { nil }
            func hasWordVectors(for language: String) -> Bool { apple.hasWordVectors(for: language) }
            func wordVector(for word: String, language: String) -> [Float]? { apple.wordVector(for: word, language: language) }
        }
        guard WordsOnly().hasWordVectors(for: "en") else { throw XCTSkip("This system has no English embeddings") }
        let documents = [
            document("lease", "The landlord wants us to sign the rental agreement for the flat."),
            document("flight", "We need to reserve seats with the airline before prices go up."),
            document("noise", "Yeah no that sounds good to me.", "The build is failing because of a missing header file.",
                     "My dog ate the leftovers and got sick last night.", "The cat keeps scratching the couch."),
        ]
        let index = YapSemanticSearchIndex(provider: WordsOnly())
        XCTAssertEqual(try ids("apartment lease", index, documents), ["lease"])
        XCTAssertEqual(try ids("flight booking", index, documents), ["flight"])
        for unrelated in ["zebra migration", "volcano", "photography"] {
            XCTAssertEqual(try ids(unrelated, index, documents), [], unrelated)
        }
    }

    // MARK: - Where It Is

    private func repository() throws -> URL {
        var root = URL(fileURLWithPath: #filePath)
        repeat { root.deleteLastPathComponent() } while root.path != "/"
            && !["ios/Yap.xcodeproj", "native/Sources"].allSatisfy {
                FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
            }
        guard root.path != "/" else { throw XCTSkip("Only one of the packages is here") }
        return root
    }

    func testTheTwoCopiesAreTheSameAndImportOnlyFoundation() throws {
        let root = try repository()
        let folders = ["ios/YapCore/Sources/YapCore/SemanticSearch", "native/Sources/yap-helper/SemanticSearch"]
            .map { root.appendingPathComponent($0) }
        let names = try folders.map { try FileManager.default.contentsOfDirectory(atPath: $0.path).sorted() }
        XCTAssertEqual(names[0], names[1])
        XCTAssertEqual(names[0].count, 3)
        for name in names[0] {
            let copies = try folders.map { try String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) }
            XCTAssertEqual(copies[0], copies[1], "\(name) differs")
            XCTAssertEqual(copies[0].split(separator: "\n").filter { $0.hasPrefix("import ") }, ["import Foundation"], name)
            // In memory only, and never in a log.
            for call in ["FileManager", "UserDefaults", ".write(", "print(", "NSLog(", "Logger(", "os_log(", "Log."] {
                XCTAssertFalse(copies[0].contains(call), "\(name): \(call)")
            }
        }
    }

    /// YapSemantics imports NaturalLanguage: the Yap app links it, and no extension does.
    func testOnlyTheAppLinksTheVectors() throws {
        let project = try String(
            contentsOf: repository().appendingPathComponent("ios/Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        let targets = project.components(separatedBy: "isa = PBXNativeTarget;").dropFirst()
        let linking = targets.compactMap { target -> String? in
            let body = target.components(separatedBy: "productType").first ?? target
            guard body.contains("/* YapSemantics */") else { return nil }
            return body.components(separatedBy: "name = ").dropFirst().first?.components(separatedBy: ";").first
        }
        XCTAssertEqual(linking.sorted(), ["Yap", "YapCoreTests"])
    }
}
