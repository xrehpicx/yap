import AppKit
import Combine

/// What ⌘K shows. Main thread. Nothing of it is written down: not what was typed, and not what was found.
final class YapGlobalSearchModel: ObservableObject {
    @Published private(set) var isPresented = false
    @Published var query = "" {
        didSet { if query != oldValue { search() } }
    }
    @Published var scope: YapSearchScope = .all {
        didSet { if scope != oldValue { search() } }
    }
    @Published private(set) var sections: [YapSearchSection] = []
    /// About the same thing in other words. Comes after the rest, and never holds it up.
    @Published private(set) var related: [YapSearchHit] = []
    /// What `sections` is the answer to. Until there is another, the last one stays on screen.
    @Published private(set) var answered = ""
    /// `YapSearchHit.uid`.
    @Published var selection: String?
    /// The last few searches that led somewhere, newest first.
    @Published private(set) var recent: [String] = []

    private let index: YapGlobalSearchIndex
    private weak var store: AppStore?
    private var task: Task<Void, Never>?
    private var watches: Set<AnyCancellable> = []

    init(index: YapGlobalSearchIndex = .shared) { self.index = index }

    deinit { task?.cancel() }

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hits: [YapSearchHit] { sections.flatMap(\.hits) + related }
    var selected: YapSearchHit? { hits.first { $0.uid == selection } }
    /// Not every session has been read once yet: something may be missing.
    var isStillReading: Bool { !index.isComplete }

    /// Called once, by the store this belongs to.
    func attach(to store: AppStore) {
        self.store = store
        let center = NotificationCenter.default
        center.publisher(for: YapGlobalSearchIndex.didChange, object: index).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in if self?.isPresented == true { self?.search() } }.store(in: &watches)
        // Sealed, forgotten or deleted: it leaves the screen first, and then it is looked for again.
        center.publisher(for: YapGlobalSearchIndex.didWithhold, object: index)
            .sink { [weak self] _ in YapSearchAway.onMain { self?.withdraw() } }.store(in: &watches)
        store.$relatedGate.dropFirst().sink { [weak self] _ in self?.related = [] }.store(in: &watches)

        YapSearchAway.publisher().sink { [weak self] in self?.leave() }.store(in: &watches)
    }

    // MARK: Open and close

    func open() {
        guard !isPresented else { return }
        isPresented = true
    }

    func close() {
        task?.cancel()
        isPresented = false
        query = ""
        scope = .all
        clear()
    }

    func toggle() { isPresented ? close() : open() }

    func askMakima() { store?.askMakima(trimmedQuery) }

    /// Somebody else may be in front of the Mac when it wakes.
    private func leave() {
        close()
        recent = []
    }

    private func clear() {
        sections = []
        related = []
        answered = ""
        selection = nil
    }

    private func withdraw() {
        guard isPresented else { return }
        related = []
        sections = sections.compactMap { section in
            let kept = index.readable(section.hits)
            guard !kept.isEmpty else { return nil }
            return YapSearchSection(
                scope: section.scope, hits: kept, total: section.total - (section.hits.count - kept.count))
        }
        if selected == nil { selection = hits.first?.uid }
        search()
    }

    // MARK: Searching

    private func search() {
        task?.cancel()
        let text = trimmedQuery, scope = scope
        guard !text.isEmpty else {
            index.cancelQueries()
            return clear()
        }
        let ticket = index.enter(.overlay)
        task = Task { @MainActor [weak self, index] in
            guard let found = await index.search(text, scope: scope, ticket: ticket), !Task.isCancelled, let self else { return }
            let isNew = self.answered != text
            self.sections = found
            self.answered = text
            if isNew { self.related = [] }
            // The best one, unless the arrows were used on this very list.
            if isNew || self.selected == nil { self.selection = self.hits.first?.uid }
            await self.findRelated(text, scope: scope)
        }
    }

    /// Sessions about the same thing in other words, once the typing has stopped.
    @MainActor
    private func findRelated(_ text: String, scope: YapSearchScope) async {
        guard [.all, .ambient, .meetings].contains(scope), text.count > 2, let store else { return }
        try? await Task.sleep(for: .milliseconds(200))
        // Taken with the sessions: one that is sealed or deleted after this is not found.
        guard !Task.isCancelled, let search = store.relatedSearch() else { return }
        let sessions = store.meetingSessions.filter { scope == .all || $0.isAmbient == (scope == .ambient) }
        let exact = Set(sections.flatMap(\.hits).compactMap(\.sessionID))
        let found = await PageLoading.run { [index] in
            search.find(text, in: sessions, besides: exact.union(index.sessionIDs(matching: text, limit: 500)))
        }
        guard !Task.isCancelled,
              let admitted = search.admit(found, gate: store.relatedGate, sessions: store.meetingSessions)
        else { return }
        related = admitted.shown(store.relatedGate).prefix(5).map { one in
            let start = one.record.createdDate?.timeIntervalSince1970 ?? 0
            let isGeneric = one.record.isAmbient && AmbientOpenLoop.isGenericTitle(one.record.title)
            return YapSearchHit(
                uid: "rel:\(one.record.id)", kind: .sessionMeta, isAmbient: one.record.isAmbient, sessionID: one.record.id,
                itemID: one.record.id, dayKey: "", timestamp: start, offset: 0, speaker: "",
                title: isGeneric ? "" : one.record.title, subtitle: "", context: "", bodySnippet: one.line,
                titleSnippet: "", speakerSnippet: "")
        }
        if selected == nil { selection = hits.first?.uid }
    }

    // MARK: Keys

    func move(by step: Int) {
        let all = hits
        guard !all.isEmpty else { return }
        let now = all.firstIndex { $0.uid == selection }
        selection = all[now.map { min(all.count - 1, max(0, $0 + step)) } ?? 0].uid
    }

    func stepScope(by step: Int) {
        let all = YapSearchScope.allCases
        let now = all.firstIndex(of: scope) ?? 0
        scope = all[(now + step + all.count) % all.count]
    }

    /// Esc: first what was typed, then the panel.
    func escape() { query.isEmpty ? close() : (query = "") }

    /// Goes to `hit`, or to the one that is selected, and closes.
    func choose(_ hit: YapSearchHit? = nil) {
        guard let hit = hit ?? selected, let store else { return }
        // Sealed or forgotten since it was drawn.
        guard !index.readable([hit]).isEmpty else { return withdraw() }
        let text = trimmedQuery
        recent = Array(([text] + recent.filter { $0.caseInsensitiveCompare(text) != .orderedSame }).prefix(5))
        close()
        store.jump(to: hit)
    }
}

// MARK: - ⌘F on the Ambient tab

/// What the Ambient tab's own search found. The page has the words; this has the answer, and lets go of
/// what may not be shown any more. Main thread.
final class YapAmbientSearchModel: ObservableObject {
    struct Found: Equatable {
        /// Until the next answer is here, the last one stays on screen.
        var query: String
        var results: YapGlobalSearchIndex.AmbientResults
        /// Of `AppStore.relatedGate`, when it was looked for.
        var generation: Int
    }

    @Published private(set) var found: Found?
    /// Goes up as the index takes something in or lets something go: the page asks again.
    @Published private(set) var revision = 0
    /// Nobody may be in front of the Mac any more. The page closes its search.
    let left = PassthroughSubject<Void, Never>()

    private let index: YapGlobalSearchIndex
    private var watches: Set<AnyCancellable> = []
    /// Goes up with every search and whenever one is dropped, so that a late answer is not taken.
    private var asked = 0
    private var isSearching = false

    init(index: YapGlobalSearchIndex, away: AnyPublisher<Void, Never> = YapSearchAway.publisher()) {
        self.index = index
        let center = NotificationCenter.default
        center.publisher(for: YapGlobalSearchIndex.didChange, object: index).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in if self?.isSearching == true { self?.revision &+= 1 } }.store(in: &watches)
        // The vault, a seal, a picture that was locked or covered: off the screen first, then looked for again.
        center.publisher(for: YapGlobalSearchIndex.didWithhold, object: index)
            .sink { [weak self] _ in YapSearchAway.onMain { self?.withdraw() } }.store(in: &watches)
        away.sink { [weak self] in
            self?.clear()
            self?.left.send()
        }.store(in: &watches)
    }

    /// The page is in front again: what was dropped while it was not is looked for once more.
    func returned() { if found == nil { revision &+= 1 } }

    func clear() {
        asked &+= 1
        isSearching = false
        if found != nil { found = nil }
    }

    /// Every keystroke comes here, and it takes a few milliseconds. Nothing is read but the index.
    @MainActor
    func find(
        _ text: String, during: (spans: [ClosedRange<Double>], rest: String)?, calendar: Calendar, generation: Int
    ) async {
        // This is the main thread: one that was cancelled never takes the place of the one after it.
        guard !Task.isCancelled else { return }
        asked &+= 1
        isSearching = true
        let mine = asked, ticket = index.enter(.ambient)
        guard let results = await index.searchAmbient(text, during: during, calendar: calendar, ticket: ticket),
              !Task.isCancelled, mine == asked
        else { return }
        // Something may have been sealed on the way here.
        found = Found(query: text, results: readable(results), generation: generation)
    }

    /// What may be shown now that the gate is at `generation`. When something was sealed, forgotten or
    /// edited since, that is looked at once more: not one frame has what is gone.
    func shown(at generation: Int) -> YapGlobalSearchIndex.AmbientResults? {
        guard let found else { return nil }
        return found.generation == generation ? found.results : readable(found.results)
    }

    private func withdraw() {
        guard isSearching else { return }
        if let found {
            let left = readable(found.results)
            if left != found.results { self.found?.results = left }
        }
        revision &+= 1
    }

    private func readable(_ results: YapGlobalSearchIndex.AmbientResults) -> YapGlobalSearchIndex.AmbientResults {
        let hits = results.days.flatMap(\.hits), kept = Set(index.readable(hits).map(\.uid))
        guard kept.count < hits.count else { return results }
        let days = results.days.compactMap { day -> YapSearchDay? in
            let left = day.hits.filter { kept.contains($0.uid) }
            return left.isEmpty ? nil : YapSearchDay(day: day.day, hits: left)
        }
        return YapGlobalSearchIndex.AmbientResults(days: days, total: max(0, results.total - (hits.count - kept.count)))
    }
}

/// When somebody else may be in front of the Mac the next time its screen is on.
enum YapSearchAway {
    /// The screen or the Mac slept, the screen was locked, or another user was switched to. On the main thread.
    static func publisher(
        workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributed: NotificationCenter = DistributedNotificationCenter.default()
    ) -> AnyPublisher<Void, Never> {
        let names = [
            NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        let all = names.map { workspace.publisher(for: $0) } + [distributed.publisher(for: .init("com.apple.screenIsLocked"))]
        return Publishers.MergeMany(all).map { _ in () }.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    /// Now when this is the main thread, and as soon as it is free when it is not.
    static func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }
}

// MARK: - Where a hit is

extension AppStore {
    /// Opens the very place `hit` was found in. Nothing plays, and nothing asks for Touch ID: a sealed
    /// moment is not opened from here.
    func jump(to hit: YapSearchHit) {
        if let id = hit.sessionID, meetingSessions.first(where: { $0.id == id })?.isEncrypted == true { return }
        switch hit.kind {
        case .ambientTurn, .meetingTurn, .bookmark, .sessionMeta:
            guard let id = hit.sessionID else { return openAmbientDay(hit.date) }
            let isTurn = hit.kind.isTurn
            // Filed under Meetings or under Ambient since it was indexed: what it is now counts.
            if meetingSessions.first(where: { $0.id == id })?.isAmbient ?? hit.isAmbient {
                openAmbientMoment(
                    id: id, at: hit.kind == .sessionMeta ? nil : hit.offset, focused: true, autoplay: false,
                    segmentId: isTurn ? hit.itemID : nil)
            } else {
                if hit.kind != .sessionMeta {
                    prepareMeetingJump(id: id, at: hit.offset, segmentId: isTurn ? hit.itemID : nil, autoplay: false)
                }
                openMeetingDetail(id: id)
            }
        case .visual:
            guard !hit.isAmbient, let id = hit.sessionID else {
                return openAmbientDay(hit.date, visualID: hit.itemID, sessionID: hit.sessionID)
            }
            if hit.offset > 0 { prepareMeetingJump(id: id, at: hit.offset, autoplay: false) }
            openMeetingDetail(id: id)
        case .dictation: openDictation(id: hit.itemID)
        case .person:
            pendingPersonJump = hit.itemID
            openPeople()
        }
    }

    /// Opens a day on the Ambient tab, and with `visualID` a picture that was taken or kept on it.
    func openAmbientDay(_ date: Date, visualID: String? = nil, sessionID: String? = nil) {
        ambientNavigation.pendingDayJump = AmbientDayJump(date: date, visualID: visualID, sessionID: sessionID)
        showingSpeakerProfiles = false
        selectedTab = .ambient
    }
}
