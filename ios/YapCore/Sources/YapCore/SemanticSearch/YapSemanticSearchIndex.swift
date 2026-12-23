import Foundation

// Finds what was said by what it means, for the searches that already find it by its words.
//
// This folder is the same in two places, and a test in YapCore compares them:
//   ios/YapCore/Sources/YapCore/SemanticSearch/
//   native/Sources/yap-helper/SemanticSearch/
// It imports Foundation only. YapCore is linked into the keyboard, the Live Activity and the Lock
// Screen camera, and search must not bring a framework to them: the vectors come in through
// `SentenceEmbeddingProviding`.
//
// Everything here is in memory and nowhere else. Nothing is written to disk, nothing is logged.

// MARK: - Vectors

/// Where vectors come from: Apple's embeddings in the apps, fixed ones in tests.
///
/// Every answer may be `nil`, for a language this system has no model for, or a word the model
/// does not know. That is never an error: the search by words goes on without it.
public protocol SentenceEmbeddingProviding: Sendable {
    /// The language to read `text` in, or `nil` when there is no model for it here. There may be
    /// one for words and none for sentences: the iOS Simulator has only that.
    func language(of text: String) -> String?
    func sentenceVector(for text: String, language: String) -> [Float]?
    /// Whether `wordVector` can answer for this language at all.
    func hasWordVectors(for language: String) -> Bool
    func wordVector(for word: String, language: String) -> [Float]?
}

public extension SentenceEmbeddingProviding {
    func hasWordVectors(for language: String) -> Bool { false }
    func wordVector(for word: String, language: String) -> [Float]? { nil }
}

public enum YapVectorMath {
    /// `vector` at length one, so that a dot product is the cosine. `nil` for one with no
    /// direction: empty, all zeros, or holding something that is not a number.
    public static func normalized(_ vector: [Float]) -> [Float]? {
        let length = dot(vector, vector).squareRoot()
        guard length.isFinite, length > 1e-6 else { return nil }
        return vector.map { $0 / length }
    }

    /// Zero when the two are not from the same model.
    public static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        return a.withUnsafeBytes { left in
            b.withUnsafeBytes { right in
                let stride = MemoryLayout<SIMD8<Float>>.size
                var sum = SIMD8<Float>.zero
                var offset = 0
                while offset + stride <= left.count {
                    sum += left.loadUnaligned(fromByteOffset: offset, as: SIMD8<Float>.self)
                        * right.loadUnaligned(fromByteOffset: offset, as: SIMD8<Float>.self)
                    offset += stride
                }
                var total = sum.sum()
                while offset < left.count {
                    total += left.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        * right.loadUnaligned(fromByteOffset: offset, as: Float.self)
                    offset += MemoryLayout<Float>.size
                }
                return total
            }
        }
    }
}

// MARK: - What Is Searched

/// One turn, or a stretch of a long one.
public struct YapSemanticPassage: Equatable, Sendable {
    /// The turn's id. Stretches of the same turn share it.
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

/// A meeting or a moment. Give the index only what may be read right now: one that is locked is
/// left out by whoever makes these.
public struct YapSemanticDocument: Sendable {
    public let id: String
    /// Different whenever the passages are.
    public let version: Int
    /// Asked for only when this version is not in the index yet.
    public let passages: @Sendable () -> [YapSemanticPassage]

    public init(id: String, version: Int, passages: @escaping @Sendable () -> [YapSemanticPassage]) {
        self.id = id
        self.version = version
        self.passages = passages
    }

    public init(id: String, passages: [YapSemanticPassage]) {
        var hasher = Hasher()
        for passage in passages {
            hasher.combine(passage.id)
            hasher.combine(passage.text)
        }
        self.init(id: id, version: hasher.finalize()) { passages }
    }
}

/// The best passage of a document that means what was searched for.
public struct YapSemanticHit: Equatable, Sendable {
    public let documentID: String
    public let passageID: String
    public let text: String
    /// Above `YapSemanticSearchIndex.Configuration.minimumScore`, at most 1.
    public let score: Double

    public init(documentID: String, passageID: String, text: String, score: Double) {
        self.documentID = documentID
        self.passageID = passageID
        self.text = text
        self.score = score
    }
}

// MARK: - Index

/// Vectors of what was said, kept in memory while it may be read.
///
/// `prepare` and `search` take as long as they take and belong off the main thread. `evict`,
/// `retain` and `setLocked` are quick, may be called from anywhere, and have taken effect when
/// they return: a search that was already running does not put back, or return, what they removed.
/// That is what a `Ticket` is for. Take one at the same moment as the documents.
public final class YapSemanticSearchIndex: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// The least a passage scores to be shown, where there are vectors for words.
        ///
        /// Measured, not guessed. Apple's sentence vectors are weak on a query of two words: for
        /// "flight booking" they put a broken build above plane tickets, and no related turn
        /// reached a cosine of 0.55. The vectors for words are far better at it, so they are most
        /// of the score. On turns and queries this was not tuned on, 0.46 let through about one
        /// unrelated turn in five hundred.
        public var minimumScore: Double = 0.46
        /// The same where there are vectors for words and none for sentences.
        public var minimumWordScore: Double = 0.53
        /// The least the cosine of two sentences is, where sentences are all there is.
        public var minimumSentenceSimilarity: Double = 0.55
        /// "Yeah, okay." is not about anything.
        public var minimumWords = 3
        public var hitLimit = 12
        /// How many passages get a sentence vector at the end. One takes several milliseconds, which
        /// is as much as the words of a thousand turns.
        public var rerankLimit = 24
        /// How much of the library one search covers. The first documents go first.
        public var passagesPerSearch = 40_000
        /// The same where every passage needs its own sentence vector.
        public var sentencesPerSearch = 2_000
        /// What is kept between searches. The documents not looked at the longest go.
        public var cachedPassages = 80_000
        public var cachedSentences = 4_000

        public init() {}
    }

    /// The moment some documents were read. Nothing removed after it is found with it.
    public struct Ticket: Equatable, Sendable {
        fileprivate let generation: UInt64
    }

    private struct Passage {
        let id: String
        let text: String
        /// Where its words are in `Prepared.words`.
        let words: [Int32]
        /// One over the length of the sum of its words' vectors.
        let scale: Float
    }

    private struct Prepared {
        let version: Int
        let language: String
        let words: [String]
        let passages: [Passage]
        /// Of the passages that were looked at closely, by their place in `passages`.
        var sentences: [Int: [Float]] = [:]
        var lastUsed: UInt64
    }

    private struct Word {
        let vector: [Float]
        /// How many documents say it. At none it goes: a word is a trace of what was said.
        var uses: Int
    }

    private let provider: any SentenceEmbeddingProviding
    private let configuration: Configuration

    private let mutex = NSLock()
    private var generation: UInt64 = 1
    private var isLocked = false
    /// Tickets from before this are no good for anything.
    private var clearedAt: UInt64 = 0
    /// Tickets from before this are no good for that document.
    private var evictedAt: [String: UInt64] = [:]
    private var prepared: [String: Prepared] = [:]
    private var vocabulary: [String: [String: Word]] = [:]
    private var passageCount = 0
    private var sentenceCount = 0
    /// Counts the uses of documents, to know which was used last.
    private var clock: UInt64 = 0

    public init(provider: any SentenceEmbeddingProviding, configuration: Configuration = Configuration()) {
        self.provider = provider
        self.configuration = configuration
    }

    private func synchronized<T>(_ body: () -> T) -> T {
        mutex.lock()
        defer { mutex.unlock() }
        return body()
    }

    // MARK: What May Be Known

    /// `nil` under Privacy Lock.
    public func ticket() -> Ticket? {
        synchronized { isLocked ? nil : Ticket(generation: generation) }
    }

    /// Privacy Lock. Everything goes when it engages, and nothing is taken in until it is off.
    public func setLocked(_ locked: Bool) {
        synchronized {
            guard locked != isLocked else { return }
            isLocked = locked
            if locked { clear() }
        }
    }

    /// Forgets everything. What may be read is taken in again by the next search.
    public func removeAll() {
        synchronized { clear() }
    }

    /// Forgets documents that were deleted, locked, or had something taken out of them.
    public func evict(_ ids: some Sequence<String>) {
        synchronized {
            generation += 1
            for id in ids {
                evictedAt[id] = generation
                drop(id)
            }
        }
    }

    /// Forgets every document that is not one of `ids`.
    public func retain(only ids: Set<String>) {
        synchronized {
            let gone = prepared.keys.filter { !ids.contains($0) }
            guard !gone.isEmpty else { return }
            generation += 1
            for id in gone {
                evictedAt[id] = generation
                drop(id)
            }
        }
    }

    /// The hits that may still be shown. Ask right before showing them.
    public func current(_ hits: [YapSemanticHit], ticket: Ticket) -> [YapSemanticHit] {
        synchronized { hits.filter { allows($0.documentID, ticket) } }
    }

    public var documentIDs: Set<String> { synchronized { Set(prepared.keys) } }
    /// Words and sentences there is a vector of.
    public var vectorCount: Int {
        synchronized { vocabulary.values.reduce(0) { $0 + $1.count } + sentenceCount }
    }

    private func allows(_ id: String, _ ticket: Ticket) -> Bool {
        !isLocked && ticket.generation >= clearedAt && ticket.generation >= evictedAt[id] ?? 0
    }

    private func clear() {
        generation += 1
        clearedAt = generation
        evictedAt = [:]
        prepared = [:]
        vocabulary = [:]
        passageCount = 0
        sentenceCount = 0
    }

    private func drop(_ id: String) {
        guard let old = prepared.removeValue(forKey: id) else { return }
        passageCount -= old.passages.count
        sentenceCount -= old.sentences.count
        for word in old.words {
            guard let uses = vocabulary[old.language]?[word]?.uses else { continue }
            if uses > 1 {
                vocabulary[old.language]?[word]?.uses = uses - 1
            } else {
                vocabulary[old.language]?[word] = nil
            }
        }
    }

    // MARK: Taking In

    /// Works out ahead what a search of these would need, so the first one is as quick as the rest.
    public func prepare(
        _ documents: [YapSemanticDocument], ticket: Ticket,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) {
        _ = take(documents, ticket: ticket, isCancelled: isCancelled)
    }

    /// The documents that are in the index now, in the order given. `nil` when cancelled.
    private func take(
        _ documents: [YapSemanticDocument], ticket: Ticket, isCancelled: () -> Bool
    ) -> [String]? {
        var taken: [String] = []
        var passages = 0
        for document in documents {
            if isCancelled() { return nil }
            guard passages < configuration.passagesPerSearch else { break }
            let known: Int?? = synchronized {
                guard allows(document.id, ticket) else { return .none }
                guard prepared[document.id]?.version == document.version else { return .some(nil) }
                clock += 1
                prepared[document.id]?.lastUsed = clock
                return prepared[document.id]?.passages.count
            }
            guard let known else { continue }
            if let known {
                passages += known
                taken.append(document.id)
                continue
            }
            guard let (made, vectors) = make(document, isCancelled: isCancelled) else {
                if isCancelled() { return nil }
                continue
            }
            if synchronized({ keep(made, vectors: vectors, for: document.id, ticket: ticket) }) {
                passages += made.passages.count
                taken.append(document.id)
            }
        }
        return taken
    }

    private func make(
        _ document: YapSemanticDocument, isCancelled: () -> Bool
    ) -> (Prepared, [String: [Float]])? {
        let passages = document.passages().flatMap { passage in
            YapSemanticText.stretches(of: passage.text).map { YapSemanticPassage(id: passage.id, text: $0) }
        }.filter { YapSemanticText.wordCount($0.text) >= configuration.minimumWords }
        var sample = ""
        for passage in passages where sample.count < 600 { sample += passage.text + " " }
        guard !sample.isEmpty, let language = provider.language(of: sample) else {
            // Kept with nothing in it, so it is not read again at every search.
            return (Prepared(version: document.version, language: "", words: [], passages: [], lastUsed: 0), [:])
        }

        var words: [String] = []
        var places: [String: Int32] = [:]
        var vectors: [String: [Float]] = [:]
        var unknown = Set<String>()
        var made: [Passage] = []
        let usesWords = provider.hasWordVectors(for: language)
        for passage in passages {
            if isCancelled() { return nil }
            guard usesWords else {
                made.append(Passage(id: passage.id, text: passage.text, words: [], scale: 0))
                continue
            }
            var own: [Int32] = []
            var sum: [Float] = []
            for word in YapSemanticText.contentWords(in: passage.text, language: language) where !unknown.contains(word) {
                if places[word] == nil {
                    guard let vector = vector(of: word, language: language) else {
                        unknown.insert(word)
                        continue
                    }
                    places[word] = Int32(words.count)
                    vectors[word] = vector
                    words.append(word)
                }
                guard let place = places[word], let vector = vectors[word] else { continue }
                own.append(place)
                if sum.isEmpty { sum = vector } else if sum.count == vector.count {
                    for index in sum.indices { sum[index] += vector[index] }
                }
            }
            let length = YapVectorMath.dot(sum, sum).squareRoot()
            // One known word says too little about the rest of the turn.
            guard Set(own).count >= 2, length > 1e-6 else { continue }
            made.append(Passage(id: passage.id, text: passage.text, words: own, scale: 1 / length))
        }
        return (Prepared(version: document.version, language: language, words: words, passages: made, lastUsed: 0), vectors)
    }

    private func vector(of word: String, language: String) -> [Float]? {
        if let known = synchronized({ vocabulary[language]?[word]?.vector }) { return known }
        return provider.wordVector(for: word, language: language).flatMap(YapVectorMath.normalized)
    }

    /// `false` when it was evicted or locked while it was being made.
    private func keep(_ made: Prepared, vectors: [String: [Float]], for id: String, ticket: Ticket) -> Bool {
        guard allows(id, ticket) else { return false }
        drop(id)
        for word in made.words {
            if vocabulary[made.language]?[word] != nil {
                vocabulary[made.language]?[word]?.uses += 1
            } else if let vector = vectors[word] {
                vocabulary[made.language, default: [:]][word] = Word(vector: vector, uses: 1)
            }
        }
        clock += 1
        var made = made
        made.lastUsed = clock
        prepared[id] = made
        passageCount += made.passages.count
        if passageCount > configuration.cachedPassages {
            for old in prepared.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }).map(\.key) where old != id {
                guard passageCount > configuration.cachedPassages * 9 / 10 else { break }
                drop(old)
            }
        }
        return true
    }

    // MARK: Searching

    /// The documents that mean something like `query`, best first, each with its best passage.
    ///
    /// Empty when nothing is close enough, when there is no model for the language, when it was
    /// cancelled, and under Privacy Lock.
    public func search(
        _ query: String, in documents: [YapSemanticDocument], ticket: Ticket,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> [YapSemanticHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 3, let ids = take(documents, ticket: ticket, isCancelled: isCancelled) else { return [] }

        // Copied out together, so that nobody waits for the arithmetic.
        let (kept, vocabulary) = synchronized { () -> ([(id: String, value: Prepared)], [String: [String: Word]]) in
            (ids.compactMap { id in
                guard allows(id, ticket), let value = prepared[id], !value.passages.isEmpty else { return nil }
                return (id, value)
            }, self.vocabulary)
        }
        var asked: [String: Question?] = [:]
        var candidates: [Candidate] = []
        var sentences = 0
        for (order, document) in kept.enumerated() {
            if isCancelled() { return [] }
            let language = document.value.language
            if asked[language] == nil {
                asked[language] = .some(question(query, language: language, vocabulary: vocabulary[language] ?? [:]))
            }
            guard case .some(.some(let question)) = asked[language] else { continue }
            if question.usesWords {
                candidates += Self.closest(in: document.value, id: document.id, order: order, to: question)
            } else {
                for index in document.value.passages.indices where sentences < configuration.sentencesPerSearch {
                    sentences += 1
                    candidates.append(Candidate(id: document.id, order: order, passage: index, words: 0))
                }
            }
        }

        // The sentence vector is slow, and it only settles what the words have already found.
        candidates.sort { ($1.words, $0.order, $0.passage) < ($0.words, $1.order, $1.passage) }
        var best: [Int: (score: Double, passage: Int)] = [:]
        var looked = 0
        for candidate in candidates {
            if isCancelled() { return [] }
            let document = kept[candidate.order].value
            guard case .some(.some(let question)) = asked[document.language] else { continue }
            if question.usesWords, question.sentence != nil {
                // Not even the same sentence would bring it up to what is shown.
                guard looked < configuration.rerankLimit,
                      candidate.words + Weight.sentence >= configuration.minimumScore else { continue }
                looked += 1
            }
            let score: Double
            let minimum: Double
            if let asked = question.sentence {
                let similarity = sentence(candidate, in: document, ticket: ticket)
                    .map { Double(YapVectorMath.dot(asked, $0)) } ?? 0
                score = question.usesWords ? candidate.words + Weight.sentence * max(0, similarity) : similarity
                minimum = question.usesWords ? configuration.minimumScore : configuration.minimumSentenceSimilarity
            } else {
                score = candidate.words / (Weight.words + Weight.whole)
                minimum = configuration.minimumWordScore
            }
            guard score >= minimum, score > best[candidate.order]?.score ?? 0 else { continue }
            best[candidate.order] = (min(1, score), candidate.passage)
        }
        let hits = best.sorted { ($1.value.score, $0.key) < ($0.value.score, $1.key) }
            .prefix(configuration.hitLimit)
            .map { order, found in
                let passage = kept[order].value.passages[found.passage]
                return YapSemanticHit(
                    documentID: kept[order].id, passageID: passage.id, text: passage.text, score: found.score)
            }
        return isCancelled() ? [] : current(hits, ticket: ticket)
    }

    private enum Weight {
        /// Each word of the query against the closest word of the passage.
        static let words = 0.4
        /// All words of the one against all words of the other.
        static let whole = 0.4
        static let sentence = 0.2
    }

    private struct Question {
        let usesWords: Bool
        /// `nil` where there are vectors for words only.
        let sentence: [Float]?
        /// Of every word in the index, how close it is to each word of the query, and to them all.
        let words: [String: (each: [Float], whole: Float)]
        let count: Int
    }

    private struct Candidate {
        let id: String
        let order: Int
        let passage: Int
        let words: Double
    }

    private func question(_ query: String, language: String, vocabulary: [String: Word]) -> Question? {
        let sentence = provider.sentenceVector(for: query, language: language).flatMap(YapVectorMath.normalized)
        guard provider.hasWordVectors(for: language) else {
            guard let sentence else { return nil }
            return Question(usesWords: false, sentence: sentence, words: [:], count: 0)
        }
        let content = Array(YapSemanticText.contentWords(in: query, language: language).prefix(8))
        let vectors = content.compactMap {
            provider.wordVector(for: $0, language: language).flatMap(YapVectorMath.normalized)
        }
        // Mostly names or half typed: what is left of it is not what was asked for.
        guard let size = vectors.first?.count, vectors.count * 2 >= content.count else { return nil }
        var sum = [Float](repeating: 0, count: size)
        for vector in vectors where vector.count == size {
            for index in sum.indices { sum[index] += vector[index] }
        }
        guard let whole = YapVectorMath.normalized(sum) else { return nil }
        return Question(usesWords: true, sentence: sentence, words: vocabulary.mapValues { word in
            (vectors.map { YapVectorMath.dot($0, word.vector) }, YapVectorMath.dot(whole, word.vector))
        }, count: vectors.count)
    }

    /// The two passages of a document whose words are closest.
    private static func closest(in document: Prepared, id: String, order: Int, to question: Question) -> [Candidate] {
        let words = document.words.map { question.words[$0] }
        var top: [Candidate] = []
        var closest = [Float](repeating: 0, count: question.count)
        for (index, passage) in document.passages.enumerated() {
            for place in closest.indices { closest[place] = 0 }
            var whole: Float = 0
            for word in passage.words {
                guard let word = words[Int(word)] else { continue }
                whole += word.whole
                for place in closest.indices { closest[place] = max(closest[place], word.each[place]) }
            }
            let each = closest.reduce(0, +) / Float(max(1, closest.count))
            let score = Weight.words * Double(each) + Weight.whole * Double(whole * passage.scale)
            guard top.count < 2 || score > top[1].words else { continue }
            top.append(Candidate(id: id, order: order, passage: index, words: score))
            top.sort { $0.words > $1.words }
            if top.count > 2 { top.removeLast() }
        }
        return top
    }

    private func sentence(_ candidate: Candidate, in document: Prepared, ticket: Ticket) -> [Float]? {
        let known = synchronized { () -> [Float]? in
            guard prepared[candidate.id]?.version == document.version else { return nil }
            return prepared[candidate.id]?.sentences[candidate.passage]
        }
        if let known { return known }
        guard let made = provider.sentenceVector(
            for: document.passages[candidate.passage].text, language: document.language
        ).flatMap(YapVectorMath.normalized) else { return nil }
        synchronized {
            guard allows(candidate.id, ticket), prepared[candidate.id]?.version == document.version else { return }
            if sentenceCount >= configuration.cachedSentences {
                for id in Array(prepared.keys) { prepared[id]?.sentences = [:] }
                sentenceCount = 0
            }
            if prepared[candidate.id]?.sentences.updateValue(made, forKey: candidate.passage) == nil { sentenceCount += 1 }
        }
        return made
    }
}
