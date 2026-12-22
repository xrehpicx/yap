import Foundation

/// Something that was said near this Mac, or saved on the iPhone, that may answer a question.
struct PhoneSyncMemoryMoment: Equatable, Sendable {
    enum Source: String, Codable, CaseIterable, Sendable {
        case ambient, meeting, saved
    }

    var id: String
    var source: Source
    var sessionId: String?
    var title: String?
    /// The turn and the ones beside it, each with who said it.
    var text: String
    var at: Date?
    /// Where in the session it was said.
    var offsetSeconds: Double?
}

/// The best moments for a question, best first.
typealias PhoneSyncMemorySearcher = @Sendable (_ question: String, _ limit: Int) async throws -> [PhoneSyncMemoryMoment]

/// Finds what was said on any day, Ambient and meetings alike. The full-text index says which
/// sessions to open; what is quoted is read from the transcripts themselves, and never from a
/// session sealed in the vault, whatever the index still remembers of it.
enum PhoneSyncMemorySearch {
    static let maxTerms = 12
    static let maxSessions = 16
    static let maxMomentsPerSession = 3

    private static let questionWords: Set<String> = [
        "what", "when", "where", "who", "whom", "whose", "which", "why", "how", "did", "does", "was", "were", "are",
        "the", "and", "for", "from", "with", "about", "that", "this", "these", "those", "have", "has", "had", "say",
        "said", "tell", "told", "talk", "talked", "mention", "mentioned", "remember", "you", "your", "our", "they",
        "them", "their", "she", "her", "him", "his", "there", "then", "than", "but", "not", "any", "can", "could",
        "would", "should", "will", "day", "last", "time",
    ]

    static func terms(in question: String) -> [String] {
        var seen: Set<String> = []
        let words = AmbientOpenLoopStore.words(in: question)
            .filter { ($0.count >= 3 || $0.contains(where: \.isNumber)) && !questionWords.contains($0) }
            .map(stem)
        return Array(words.filter { seen.insert($0).inserted }.prefix(maxTerms))
    }

    /// The detector's singulars, and those of short words too: "keys" has to find "key".
    private static func stem(_ raw: String) -> String {
        let word = OpenLoopCompletionDetector.normalizeToken(raw)
        guard word.count == 4, word.hasSuffix("s"), !["ss", "us", "is"].contains(where: word.hasSuffix) else { return word }
        return String(word.dropLast())
    }

    static func search(
        _ question: String, limit: Int, index: MeetingSearchIndex = .shared,
        root: URL = MeetingStore.rootDirectory
    ) -> [PhoneSyncMemoryMoment] {
        let terms = terms(in: question)
        guard !terms.isEmpty, limit > 0 else { return [] }

        // The index wants every word of a query, and a question has words the answer does not:
        // one query a word, and the sessions that hold the most of them. Newest first among equals.
        var hits: [String: (count: Int, rank: Int)] = [:]
        for term in terms {
            for (rank, id) in index.search(query: term, limit: 60).enumerated() {
                let hit = hits[id] ?? (0, Int.max)
                hits[id] = (hit.count + 1, min(hit.rank, rank))
            }
        }
        let sessions = hits.sorted {
            ($1.value.count, $0.value.rank, $0.key) < ($0.value.count, $1.value.rank, $1.key)
        }.prefix(maxSessions).map(\.key)

        var found: [(score: Int, moment: PhoneSyncMemoryMoment)] = []
        for id in sessions {
            if Task.isCancelled { return [] }
            found += moments(in: id, terms: terms, root: root)
        }
        found.sort {
            $0.score != $1.score
                ? $0.score > $1.score : ($0.moment.at ?? .distantPast) > ($1.moment.at ?? .distantPast)
        }
        // Sealed while the others were read: its words are dropped here.
        return Array(found.map(\.moment).filter { moment in
            moment.sessionId.map { !isSealed(MeetingStore.sessionDirectory(id: $0, root: root)) } ?? false
        }.prefix(limit))
    }

    private static func isSealed(_ directory: URL) -> Bool {
        AmbientVault.isSessionEncrypted(in: directory)
            || MeetingStore.loadSummary(in: directory)?.isEncrypted == true
    }

    private static func moments(
        in id: String, terms: [String], root: URL
    ) -> [(score: Int, moment: PhoneSyncMemoryMoment)] {
        // The id comes out of a database and names a folder.
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/") else { return [] }
        let directory = MeetingStore.sessionDirectory(id: id, root: root)
        guard !isSealed(directory), let doc = MeetingStore.loadTranscript(in: directory), doc.id == id else { return [] }

        // What was said while someone had it paused was not meant to be kept.
        let turns = AmbientOpenLoopStore.contextTurns(in: doc).filter { turn in
            !doc.pauseEvents.contains {
                turn.start >= $0.pausedAtSessionSeconds && turn.start < ($0.resumedAtSessionSeconds ?? .infinity)
            }
        }
        let words = turns.map {
            Set(AmbientOpenLoopStore.words(in: "\($0.speaker) \($0.text)").map(stem))
        }
        func holds(_ term: String, _ words: Set<String>) -> Bool {
            words.contains(term) || (term.count >= 4 && words.contains { $0.hasPrefix(term) })
        }
        let scored = turns.indices.compactMap { index -> (index: Int, own: Int, near: Int)? in
            let own = terms.filter { holds($0, words[index]) }
            guard !own.isEmpty else { return nil }
            let around = words[max(0, index - 1)...min(turns.count - 1, index + 1)]
            let near = terms.filter { term in around.contains { holds(term, $0) } }
            return (index, own.count, near.count)
        }.sorted { ($1.near, $1.own, $0.index) < ($0.near, $0.own, $1.index) }

        let clock = doc.isAmbient ? AmbientMomentClock(doc: doc, fallbackDuration: doc.metrics.durationSeconds) : nil
        let started = PageLoading.parseISO8601Date(doc.createdAt)
        let title = AmbientOpenLoop.isGenericTitle(doc.title)
            ? nil : PhoneSyncRemote.line(doc.title, limit: PhoneSyncComputeEnrichHandler.maxTitleCharacters)
        var taken: [Int] = []
        var moments: [(score: Int, moment: PhoneSyncMemoryMoment)] = []
        for hit in scored {
            guard moments.count < maxMomentsPerSession else { break }
            // The turns beside one that is quoted already are in that quote.
            guard !taken.contains(where: { abs($0 - hit.index) <= 1 }) else { continue }
            taken.append(hit.index)
            let turn = turns[hit.index]
            let offset = max(0, clock?.display(turn.start) ?? turn.start)
            let excerpt = turns[max(0, hit.index - 1)...min(turns.count - 1, hit.index + 1)]
                .map { "\($0.speaker): \(String($0.text.prefix(300)))" }.joined(separator: " / ")
            moments.append((hit.near, PhoneSyncMemoryMoment(
                id: "\(doc.id)#\(turn.id)", source: doc.isAmbient ? .ambient : .meeting, sessionId: doc.id, title: title,
                text: excerpt, at: started?.addingTimeInterval(offset), offsetSeconds: offset)))
        }
        return moments
    }
}
