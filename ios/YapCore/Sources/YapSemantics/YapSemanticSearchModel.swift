import Combine
import Foundation
import YapCore

public extension YapSemanticDocument {
    /// What was said and written down in a meeting. `nil` for one that is locked, or still
    /// being recorded.
    init?(meeting entry: YapMeetingLibraryEntry) {
        guard !entry.isLocked, !entry.isRecording, !entry.isAmbient else { return nil }
        var passages = entry.turns.map { YapSemanticPassage(id: $0.id.uuidString, text: $0.text) }
        if !entry.notes.isEmpty { passages.append(YapSemanticPassage(id: "notes", text: entry.notes)) }
        passages += (entry.vibes?.highlights ?? []).map { YapSemanticPassage(id: "highlight", text: $0) }
        if let summary = entry.brief.summary { passages.append(YapSemanticPassage(id: "summary", text: summary)) }
        self.init(id: entry.id, passages: passages)
    }

    init(episode: YapAmbientEpisode) {
        self.init(id: episode.id, passages: episode.turns.map {
            YapSemanticPassage(id: $0.id.uuidString, text: $0.text)
        })
    }
}

/// What the searches of the Meetings and Ambient tabs find by meaning.
///
/// The words are searched where they always were, and at once. This comes in after them: it waits
/// for the typing to stop, works off the main thread, and drops what it was doing when another
/// letter is typed. It knows only what it is given, and forgets what it is not given any more.
@MainActor
public final class YapSemanticSearchModel: ObservableObject {
    public enum Scope: CaseIterable, Sendable {
        case meetings
        case ambient
    }

    public struct Found: Equatable, Sendable {
        /// The words it was found for. Not to be shown for any others.
        public let query: String
        /// Best first.
        public fileprivate(set) var hits: [YapSemanticHit]
    }

    public static let shared = YapSemanticSearchModel(provider: YapAppleEmbeddings.shared)

    @Published public private(set) var found: [Scope: Found] = [:]

    private var documents: [Scope: [YapSemanticDocument]] = [:]
    private var queries: [Scope: String] = [:]
    private var searches: [Scope: Task<Void, Never>] = [:]
    private var warmUps: [Scope: Task<Void, Never>] = [:]
    /// One each: the same conversation may be in both, cut up differently.
    private let indexes: [Scope: YapSemanticSearchIndex]
    private let pause: Duration

    public init(provider: any SentenceEmbeddingProviding, pause: Duration = .milliseconds(250)) {
        self.pause = pause
        indexes = Dictionary(uniqueKeysWithValues: Scope.allCases.map { ($0, YapSemanticSearchIndex(provider: provider)) })
    }

    func index(_ scope: Scope) -> YapSemanticSearchIndex {
        indexes[scope]!
    }

    /// What was found for `query`, best first. Nothing while something else is still on its way.
    public func hits(_ scope: Scope, for query: String) -> [YapSemanticHit] {
        guard let found = found[scope], found.query == Self.trimmed(query) else { return [] }
        return found.hits
    }

    /// What is being looked for now.
    public func query(_ scope: Scope) -> String { queries[scope] ?? "" }

    // MARK: What May Be Searched

    /// Privacy Lock. When it engages every vector, every result and every document is gone
    /// before this returns.
    public func setLocked(_ locked: Bool) {
        for index in indexes.values { index.setLocked(locked) }
        guard locked else { return }
        for task in searches.values { task.cancel() }
        for task in warmUps.values { task.cancel() }
        searches = [:]
        warmUps = [:]
        documents = [:]
        if !found.isEmpty { found = [:] }
    }

    /// Takes the documents of a tab as they are now, newest first. What is not among them any
    /// more, or not the same, is forgotten before this returns.
    public func update(_ scope: Scope, _ next: [YapSemanticDocument]) {
        let versions = Dictionary(next.map { ($0.id, $0.version) }, uniquingKeysWith: { first, _ in first })
        let before = documents[scope] ?? []
        let gone = Set(before.filter { versions[$0.id] != $0.version }.map(\.id))
        documents[scope] = next
        guard !gone.isEmpty || before.count != next.count else { return }
        if !gone.isEmpty {
            index(scope).evict(gone)
            if found[scope]?.hits.contains(where: { gone.contains($0.documentID) }) == true {
                found[scope]?.hits.removeAll { gone.contains($0.documentID) }
            }
        }
        if queries[scope]?.isEmpty == false { start(scope) }
    }

    /// Lets go of every vector. They are made again when something is searched for.
    public func forgetVectors() {
        for task in warmUps.values { task.cancel() }
        for index in indexes.values { index.removeAll() }
    }

    // MARK: Searching

    /// The search field was opened: what the first search needs is made ready.
    public func warmUp(_ scope: Scope) {
        let index = index(scope)
        guard let ticket = index.ticket(), let documents = documents[scope] else { return }
        warmUps[scope]?.cancel()
        warmUps[scope] = Task.detached(priority: .utility) { index.prepare(documents, ticket: ticket) }
    }

    public func search(_ scope: Scope, for query: String) {
        let query = Self.trimmed(query)
        guard query != queries[scope] ?? "" else { return }
        queries[scope] = query
        if found[scope] != nil { found[scope] = nil }
        start(scope)
    }

    private func start(_ scope: Scope) {
        searches[scope]?.cancel()
        searches[scope] = nil
        guard let query = queries[scope], !query.isEmpty else { return }
        let index = index(scope)
        let pause = pause
        searches[scope] = Task { [weak self] in
            try? await Task.sleep(for: pause)
            // Together: nothing that is removed after this is found.
            guard !Task.isCancelled, let ticket = index.ticket(), let documents = self?.documents[scope] else { return }
            let work = Task.detached(priority: .userInitiated) { index.search(query, in: documents, ticket: ticket) }
            let hits = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, self.queries[scope] == query else { return }
            self.found[scope] = Found(query: query, hits: index.current(hits, ticket: ticket))
        }
    }

    /// What both tabs have that means something like `query`, best first, without touching what they
    /// show. For Ask the Tape. Nothing under Privacy Lock, also when it came on meanwhile.
    public func lookUp(_ query: String) async -> [YapSemanticHit] {
        let query = Self.trimmed(query)
        var all: [YapSemanticHit] = []
        for scope in Scope.allCases {
            let index = index(scope)
            guard !query.isEmpty, let ticket = index.ticket(), let documents = documents[scope] else { continue }
            let work = Task.detached(priority: .userInitiated) { index.search(query, in: documents, ticket: ticket) }
            let hits = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return [] }
            all += index.current(hits, ticket: ticket)
        }
        // The first scope may have been looked through before the lock came on.
        guard Scope.allCases.allSatisfy({ self.index($0).ticket() != nil }) else { return [] }
        return all.sorted { $0.score > $1.score }
    }

    /// For tests: until the search that is running has shown what it found.
    func settle(_ scope: Scope) async {
        await searches[scope]?.value
    }

    private static func trimmed(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
