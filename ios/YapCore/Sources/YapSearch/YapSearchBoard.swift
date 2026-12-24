import Combine
import Foundation
import YapCore

/// One search field and what is under it.
///
/// Each key pressed searches at once, and stops the search before it. What was found stays until the
/// next answer is there, a few milliseconds later. Privacy Lock is asked before anything is looked for
/// and again before anything is shown; with it on there is nothing here.
@MainActor
public final class YapSearchBoard: ObservableObject {
    /// As it was typed.
    @Published public private(set) var query = ""
    @Published public private(set) var scope = YapSearchScope.all
    /// `nil` before the first answer, and with nothing to look for.
    @Published public private(set) var results: YapSearchResults?
    /// The index cannot be read now. Not the same as nothing found.
    @Published public private(set) var isUnavailable = false
    /// What was looked for and opened, newest first. Never written down.
    @Published public private(set) var recents: [String] = []

    /// A search found Privacy Lock on, or settings that cannot be read, before anybody said so.
    public var onLockFound: @MainActor () -> Void = {}

    private let channel: YapGlobalSearchEngine.Channel
    private let engine: YapGlobalSearchEngine
    private let isLocked: @MainActor () -> Bool
    private let request: @MainActor (String, YapSearchScope) -> YapSearchRequest
    private var ticket: YapGlobalSearchEngine.Ticket?
    private var search: Task<Void, Never>?

    private static let recentLimit = 5

    public init(
        channel: YapGlobalSearchEngine.Channel, engine: YapGlobalSearchEngine, isLocked: @escaping @MainActor () -> Bool,
        request: @escaping @MainActor (String, YapSearchScope) -> YapSearchRequest
    ) {
        self.channel = channel
        self.engine = engine
        self.isLocked = isLocked
        self.request = request
    }

    public var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// There is something to look for: words, or a chip that lists what it is about without any.
    public var isAsking: Bool { !words.isEmpty || scope.listsWithoutWords }
    /// There is an answer to what is in the field now.
    public var isAnswered: Bool { results.map { $0.request.text == words } ?? false }

    public func search(for text: String) {
        guard text != query else { return }
        let before = words
        query = text
        if words != before { start() }
    }

    public func show(_ scope: YapSearchScope) {
        guard scope != self.scope else { return }
        self.scope = scope
        start()
    }

    /// Looks for the same again: there is something new in the index, or another day is shown.
    public func refresh() {
        if isAsking { start() }
    }

    /// One of the results was opened.
    public func rememberQuery() {
        let words = words
        guard !words.isEmpty, !isLocked() else { return }
        recents = Array(([words] + recents.filter { $0 != words }).prefix(Self.recentLimit))
    }

    /// The search is over. The recent ones stay.
    public func clear() {
        _ = engine.begin(channel)
        ticket = nil
        search?.cancel()
        if !query.isEmpty { query = "" }
        if scope != .all { scope = .all }
        if results != nil { results = nil }
        if isUnavailable { isUnavailable = false }
    }

    /// Privacy Lock came on.
    public func wipe() {
        clear()
        if !recents.isEmpty { recents = [] }
    }

    /// Takes away what was just deleted, before the index is asked again.
    public func forget(_ forgotten: YapSearchForgotten) {
        guard let results else { return }
        let kept = results.without(forgotten)
        if kept != results { self.results = kept }
    }

    private func foundLock() {
        wipe()
        onLockFound()
    }

    private func start() {
        search?.cancel()
        guard !isLocked() else { return foundLock() }
        let ticket = engine.begin(channel)
        self.ticket = ticket
        guard isAsking else {
            if results != nil { results = nil }
            return
        }
        let request = request(words, scope)
        let engine = engine
        search = Task { [weak self] in
            let response = await engine.search(request, ticket: ticket)
            self?.take(response, for: ticket)
        }
    }

    private func take(_ response: YapSearchResponse, for ticket: YapGlobalSearchEngine.Ticket) {
        guard ticket == self.ticket else { return }
        // It may have come on since the words were found.
        guard !isLocked() else { return foundLock() }
        switch response {
        case .found(let results):
            if isUnavailable { isUnavailable = false }
            if results != self.results { self.results = results }
        case .locked:
            foundLock()
        case .superseded:
            // Nothing else was typed: something was deleted while it was looking.
            start()
        case .unavailable:
            results = nil
            isUnavailable = true
        }
    }

    /// For tests: until what was asked last has been answered.
    func settle() async {
        while let search, !search.isCancelled {
            await search.value
            if self.search == search { return }
        }
    }
}
