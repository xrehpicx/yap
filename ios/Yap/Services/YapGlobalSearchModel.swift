import Combine
import Foundation
import UIKit
import YapCore
import YapSearch
import YapSemantics

/// Search over everything Yap keeps, for the Ambient tab and for the sheet that searches it all.
///
/// It hands the index (`YapGlobalSearchEngine`) what the tabs list, each time that is different, and
/// has the two fields that search it. What is deleted anywhere is out of the index in the same turn.
///
/// With Privacy Lock on there is nothing here: no words, no results, and both of the index's
/// connections closed, before anything else in the app is told of the lock.
@MainActor
final class YapGlobalSearchModel: ObservableObject {
    /// The field over the Ambient timeline.
    let timeline: YapSearchBoard
    /// The field of the search sheet.
    let everything: YapSearchBoard
    @Published private(set) var isLocked = true
    /// What is about the same, in other words. It comes after what has the words, and never holds it up.
    @Published private(set) var relatedMoments: [YapRelatedMoment] = []
    @Published private(set) var related: [YapSearchHit] = []

    /// Privacy Lock changed. On the model, so that a view that shows a search button is drawn again.
    var onLockChanged: (Bool) -> Void = { _ in }

    private let engine: YapGlobalSearchEngine
    private let gate: YapSearchGate
    private let days = Days()
    private let semantics = YapSemanticSearchModel.shared
    private weak var app: YapAppModel?
    private var lockObservation: AnyCancellable?
    private var subscriptions = Set<AnyCancellable>()
    private var isFeeding = false
    /// What of each family was there last, to see what was deleted.
    private var known: [YapSearchFamily: Set<String>] = [:]
    private var look: [YapSearchFamily: () -> Void] = [:]
    private var handOver: [YapSearchFamily: () -> Void] = [:]
    private var opening: Task<Void, Never>?
    private var hasBeenLocked = false
    /// Yap is in the background: nobody sees what is found, and the file that is read stays closed.
    private var isResting = false

    /// Launching Yap comes first.
    private static let launchDelay: Duration = .milliseconds(500)
    private static let writeDelay = DispatchQueue.SchedulerTimeType.Stride.milliseconds(150)

    /// The library, which comes after the boards that ask it for the day.
    @MainActor
    private final class Days {
        weak var library: YapEditorialLibraryModel?

        var shown: String { library?.ambient.selectedDay ?? YapVibesDates.dayKey(for: Date(), calendar: .current) }
    }

    /// - Parameter folder: the app's own container. No extension can read it.
    init(store: YapSharedStore, folder: URL? = nil) {
        let folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapSearch", isDirectory: true)
        let engine = YapGlobalSearchEngine(folder: folder, isPrivacyLocked: { store.loadPrivacyLockEnabled() })
        let gate = YapSearchGate(isPrivacyLocked: { store.loadPrivacyLockEnabled() })
        let days = days
        self.engine = engine
        self.gate = gate
        timeline = YapSearchBoard(channel: .timeline, engine: engine, isLocked: { gate.isLocked }) { words, scope in
            .timeline(words, scope: scope, day: days.shown, trace: YapTraceService.shared.events)
        }
        everything = YapSearchBoard(channel: .everything, engine: engine, isLocked: { gate.isLocked }) { words, scope in
            .everything(words, scope: scope)
        }
    }

    /// Before the library: this hears of Privacy Lock first.
    func attach(to app: YapAppModel) {
        self.app = app
        days.library = app.library
        // Either says that it is on: the app's settings, or the saved ones, which are a lock too when
        // they do not agree.
        // Read again here, it is a lock for the photos and for this alike, and the search goes away.
        for board in [timeline, everything] {
            board.onLockFound = { YapVisualCaptureService.shared.refreshPrivacyLock() }
        }
        lockObservation = app.$settings.map(\.privacyLockEnabled)
            .combineLatest(YapVisualCaptureService.shared.$isPrivacyLocked) { $0 || $1 }
            .removeDuplicates()
            .sink { [weak self] in self?.setLocked($0) }
        followTheApp()
        Task { [weak self] in
            try? await Task.sleep(for: Self.launchDelay)
            self?.startFeeding()
        }
    }

    /// A search is about to be typed.
    func prepare() {
        guard !gate.isLocked, let app else { return }
        startFeeding()
        // Neither is read before somebody wants it.
        app.people.reload()
        app.notes.open()
        semantics.warmUp(.ambient)
        // Written while the iPhone was locked, or tried to be.
        if engine.takeMissed() { handOverEverything() }
    }

    var mayShow: Bool { !gate.isLocked }

    /// The file that is read is closed, and no page of it is in memory, while nobody can be searching.
    private func followTheApp() {
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            center.publisher(for: name).sink { [weak self] _ in
                self?.isResting = true
                self?.engine.releaseReader()
            }
            .store(in: &subscriptions)
        }
        center.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in self?.engine.releaseReader() }
            .store(in: &subscriptions)
        center.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.wake() }
            .store(in: &subscriptions)
        // Unlocked with Yap still on screen. In the background it is no reason to open anything.
        center.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .filter { _ in UIApplication.shared.applicationState != .background }
            .sink { [weak self] _ in self?.wake() }
            .store(in: &subscriptions)
    }

    private func wake() {
        guard isResting, UIApplication.shared.isProtectedDataAvailable else { return }
        isResting = false
        indexChanged()
    }

    // MARK: - Privacy Lock

    /// Coming on, it is on when this returns. Going off, it takes a moment longer here than in the
    /// rest of the app: the tabs' lists come back first, and what was deleted meanwhile leaves the
    /// index before anything can be searched.
    private func setLocked(_ locked: Bool) {
        opening?.cancel()
        opening = nil
        guard locked else {
            // Launched without the lock, there is nothing to wait for.
            guard isFeeding || hasBeenLocked else { return open() }
            opening = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                self?.open()
            }
            return
        }
        hasBeenLocked = true
        gate.isShut = true
        engine.setLocked(true)
        timeline.wipe()
        everything.wipe()
        forgetRelated()
        isLocked = true
        onLockChanged(true)
    }

    private func open() {
        gate.isShut = false
        engine.setLocked(false)
        for family in YapSearchFamily.allCases { look[family]?() }
        handOverEverything()
        isLocked = false
        onLockChanged(false)
    }

    // MARK: - Searching

    func searchTimeline(for text: String) {
        timeline.search(for: text)
        guard !gate.isLocked else { return forgetRelated() }
        semantics.search(.ambient, for: timeline.words)
    }

    func searchEverything(for text: String) {
        everything.search(for: text)
        guard !gate.isLocked else { return forgetRelated() }
        semantics.search(.ambient, for: everything.words)
        semantics.search(.meetings, for: everything.words)
    }

    func everythingAppeared() {
        guard !gate.isLocked else { return }
        prepare()
        semantics.warmUp(.meetings)
    }

    /// The sheet is gone. The Ambient tab under it is still looking for what it was.
    func everythingDisappeared() {
        everything.clear()
        guard !gate.isLocked else { return forgetRelated() }
        semantics.search(.ambient, for: timeline.words)
        semantics.search(.meetings, for: "")
    }

    /// Nothing is looked for by its meaning any more, and nothing that was found so is left.
    private func forgetRelated() {
        for scope in YapSemanticSearchModel.Scope.allCases { semantics.search(scope, for: "") }
        if !relatedMoments.isEmpty { relatedMoments = [] }
        if !related.isEmpty { related = [] }
    }

    // MARK: - Forgetting

    /// Something was deleted. When this returns it is not found any more, and not in the index.
    func forget(_ forgotten: YapSearchForgotten) {
        // Only from here: a list that is shorter for a moment is no reason to unsay anything.
        app?.chats.makima.forget(forgotten)
        forget(forgotten, waits: true)
    }

    /// Clear Timeline. All of it goes, and what is still there comes back a moment later.
    func forgetEverything() {
        forget(.everything)
        relatedMoments = []
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.handOverEverything()
        }
    }

    private func forget(_ forgotten: YapSearchForgotten, waits: Bool) {
        guard !forgotten.isEmpty else { return }
        engine.purge(forgotten, waits: waits)
        timeline.forget(forgotten)
        everything.forget(forgotten)
        related.removeAll(where: forgotten.covers)
    }

    // MARK: - Filling The Index

    private func startFeeding() {
        guard !isFeeding, let app else { return }
        isFeeding = true
        let library = app.library
        let visual = YapVisualCaptureService.shared
        engine.observe(
            changed: { [weak self] in Task { @MainActor in self?.indexChanged() } },
            rebuilt: { [weak self] in Task { @MainActor in self?.handOverEverything() } }
        )

        feed(.ambient, library.$ambient.map(\.days).removeDuplicates().combineLatest(
            library.$entries.map { $0.filter { $0.isAmbient && $0.source == .mac && !$0.isLocked } }.removeDuplicates()
        ), items: { days, moments in
            Set(days.lazy.flatMap(\.episodes).flatMap(\.turns).map(\.id.uuidString)).union(moments.map(\.id))
        }, sources: { YapSearchIndexer.ambient(days: $0, macMoments: $1) })

        feed(.meetings, library.$entries.map { $0.filter { !$0.isAmbient && !$0.isLocked && !$0.isRecording } }.removeDuplicates(), items: { entries in
            Set(entries.lazy.flatMap { [$0.id] + $0.turns.map(\.id.uuidString) })
        }, sources: { YapSearchIndexer.meetings($0) })

        feed(.visuals, visual.$moments, items: { Set($0.lazy.filter { !$0.isLocked }.map(\.id.uuidString)) }, sources: { YapSearchIndexer.visuals($0) })

        // A mark is filed under the line it was made at, so it is named by its row here.
        feed(.bookmarks, app.$bookmarks.combineLatest(app.$turns, app.$meetings), items: { bookmarks, _, _ in
            Set(bookmarks.map { YapSearchIndexer.uid(bookmark: $0.id) })
        }, sources: { YapSearchIndexer.bookmarks($0, turns: $1, meetings: $2) })

        feed(.saved, library.$savedCards.map { cards in cards.values.sorted { $0.id.uuidString < $1.id.uuidString } }, items: { cards in
            Set(cards.lazy.filter { !$0.isRedacted }.map(\.id.uuidString))
        }, sources: { YapSearchIndexer.saved($0) })

        // Not read yet is not the same as none, here and for the people.
        feed(.notes, app.notes.$notes.combineLatest(app.notes.$isSealed).filter { !$0.1 }.map(\.0), items: { Set($0.map(\.id.uuidString)) }, sources: {
            YapSearchIndexer.notes($0)
        })

        feed(.dictations, app.$history, items: { Set($0.map(\.id.uuidString)) }, sources: { YapSearchIndexer.dictations($0) })

        feed(.people, app.people.$contents.combineLatest(app.people.$isRead).filter { $0.1 }.map(\.0).map { [$0.you].compactMap { $0 } + $0.people }.removeDuplicates(), items: { Set($0.map(\.id)) }, sources: {
            YapSearchIndexer.people($0)
        })

        semantics.$found.combineLatest(timeline.$results, everything.$results, library.$ambient)
            .sink { [weak self] in self?.relate($0, timeline: $1, everything: $2, ambient: $3) }
            .store(in: &subscriptions)
        library.$ambient.map(\.selectedDay).removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if self?.timeline.scope == .thisDay { self?.timeline.refresh() }
            }
            .store(in: &subscriptions)
    }

    /// Follows one family. What is deleted goes at once; what is new is written a moment later, with
    /// whatever else comes in that moment.
    private func feed<Source: Publisher>(
        _ family: YapSearchFamily, _ publisher: Source, items: @escaping (Source.Output) -> Set<String>,
        sources: @escaping @Sendable (Source.Output) -> [YapSearchSource]
    ) where Source.Failure == Never, Source.Output: Sendable {
        let values = publisher.share()
        var latest: Source.Output?
        look[family] = { [weak self] in
            guard let self, let value = latest else { return }
            self.noticeWhatIsGone(from: family, now: items(value))
        }
        values.sink { [weak self] value in
            latest = value
            self?.look[family]?()
        }
        .store(in: &subscriptions)
        let write = { [weak self] in
            guard let self, !self.gate.isShut, let value = latest else { return }
            self.engine.update(family) { sources(value) }
        }
        handOver[family] = write
        // `share` has given its first value to the line above already.
        write()
        values.debounce(for: Self.writeDelay, scheduler: DispatchQueue.main).sink { _ in write() }.store(in: &subscriptions)
    }

    private func noticeWhatIsGone(from family: YapSearchFamily, now: Set<String>) {
        // Under the lock everything is gone from the lists, and nothing was deleted.
        guard !gate.isShut else { return }
        let before = known[family] ?? []
        known[family] = now
        let gone = before.subtracting(now)
        guard !gone.isEmpty else { return }
        // The oldest line makes room for a new one: nobody waits for that.
        let wasDeleted = now.count < before.count
        forget(family == .bookmarks ? YapSearchForgotten(uids: gone) : YapSearchForgotten(items: gone), waits: wasDeleted)
    }

    private func handOverEverything() {
        for family in YapSearchFamily.allCases { handOver[family]?() }
    }

    private func indexChanged() {
        guard !isResting else { return }
        timeline.refresh()
        everything.refresh()
    }

    // MARK: - Related

    private func relate(
        _ found: [YapSemanticSearchModel.Scope: YapSemanticSearchModel.Found], timeline: YapSearchResults?,
        everything: YapSearchResults?, ambient: YapAmbientTimelineSnapshot
    ) {
        // Read again here too: the settings may say so before the app does.
        guard let next = gate.whileOpen({ inOtherWords(found, timeline: timeline, everything: everything, ambient: ambient) }) else {
            if !relatedMoments.isEmpty { relatedMoments = [] }
            if !related.isEmpty { related = [] }
            // Not in here: what is told of this is just being set, and would be set again after a wipe.
            if !gate.isShut { Task { YapVisualCaptureService.shared.refreshPrivacyLock() } }
            return
        }
        if next.moments != relatedMoments { relatedMoments = next.moments }
        if next.hits != related { related = next.hits }
    }

    private func inOtherWords(
        _ found: [YapSemanticSearchModel.Scope: YapSemanticSearchModel.Found], timeline: YapSearchResults?,
        everything: YapSearchResults?, ambient: YapAmbientTimelineSnapshot
    ) -> (moments: [YapRelatedMoment], hits: [YapSearchHit]) {
        func moments(besides results: YapSearchResults?) -> [YapRelatedMoment] {
            guard let results, let found = found[.ambient], found.query == results.request.text else { return [] }
            // Not by the hits: of a word that is said often only the first few are among them.
            let near = Set(found.hits.map(\.documentID))
            let exact = ambient.days.lazy.flatMap(\.episodes)
                .filter { near.contains($0.id) && YapFTSQueryBuilder.isMet(by: $0.turns.map(\.text), for: found.query) }.map(\.id)
            return YapRelatedMoment.moments(for: found.hits, in: ambient, besides: Array(exact))
        }
        let inTimeline = moments(besides: timeline).filter { timeline?.request.day == nil || $0.day == timeline?.request.day }

        var next = moments(besides: everything).map { YapSearchHit(related: $0) }
        if let everything, let found = found[.meetings], found.query == everything.request.text {
            let entries = found.hits.compactMap { app?.library.entry($0.documentID) }.filter { !$0.isLocked }
            let exact = entries.filter { YapFTSQueryBuilder.isMet(by: [$0.title, $0.notes, $0.brief.summary ?? ""] + $0.turns.map(\.text), for: found.query) }
            let open = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            next += YapHybridSearch.related(to: exact.map(\.id), semantic: found.hits).compactMap { hit in
                open[hit.documentID].map { YapSearchHit(related: hit, in: $0) }
            }
        }
        return (inTimeline, next)
    }
}

private extension YapSearchHit {
    init(related moment: YapRelatedMoment) {
        self.init(
            related: .ambientTurn, sessionID: nil, itemID: moment.turnID ?? moment.itemID, day: moment.day, date: moment.saidAt,
            isFromMac: false, speaker: moment.speaker ?? "", context: "", line: moment.line)
    }

    init(related hit: YapSemanticHit, in entry: YapMeetingLibraryEntry) {
        let turn = entry.turns.first { $0.id.uuidString == hit.passageID }
        let date = turn?.timestamp ?? entry.startedAt
        self.init(
            related: turn == nil ? .meeting : .meetingTurn, sessionID: entry.id, itemID: turn?.id.uuidString ?? entry.id,
            day: YapVibesDates.dayKey(for: date, calendar: .current), date: date, isFromMac: entry.source == .mac,
            speaker: turn?.speaker ?? "", context: entry.title, line: hit.text)
    }
}

// MARK: - Showing What Was Found

/// Something on the Ambient timeline that is to be shown: its day, its row, and the line in it.
struct YapAmbientReveal: Equatable {
    enum Opening: Equatable {
        case photo(UUID)
        case saved(UUID)
    }

    /// Asked for twice, it is shown twice.
    private let id = UUID()
    let day: String
    var itemID: String?
    var turnID: UUID?
    var opening: Opening?

    init(day: String, itemID: String? = nil, turnID: UUID? = nil, opening: Opening? = nil) {
        self.day = day
        self.itemID = itemID
        self.turnID = turnID
        self.opening = opening
    }
}

extension YapAppModel {
    /// The magnifying glass at the top of a tab, and Command-K. From Meetings it looks there first,
    /// with everything else a chip away.
    func showGlobalSearch(in scope: YapSearchScope = .all) {
        guard search.mayShow else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        if !isShowingGlobalSearch { search.everything.show(scope) }
        // Quick Catch-Up's sheet would be left covering it.
        isShowingCatchUpSheet = false
        isShowingGlobalSearch = true
    }

    /// Goes to what was found: the day and the line, the meeting at that line, the photo, the person.
    func jumpToSearchHit(_ hit: YapSearchHit) {
        guard search.mayShow else { return }
        if isShowingGlobalSearch {
            isShowingGlobalSearch = false
            // These come up in a sheet of their own, which has to wait until this one is gone.
            if [.visual, .saved, .dictation].contains(hit.kind) {
                pendingSearchHit = hit
                return
            }
        }
        switch hit.kind {
        case .ambientTurn:
            revealAmbientTurn(hit)
        case .bookmark:
            if let meeting = hit.sessionID, let turn = hit.itemUUID {
                showMeetingsTab(.meetings, route: .meetingTurn(meeting, turn))
            } else {
                revealAmbientTurn(hit)
            }
        case .macMoment:
            showAmbientTab()
            library.selectAmbientDay(hit.day)
            ambientNavigation.show(.meeting(hit.itemID))
        case .meetingTurn:
            guard let meeting = hit.sessionID, let turn = hit.itemUUID else { return }
            showMeetingsTab(.meetings, route: .meetingTurn(meeting, turn))
        case .meeting:
            showMeetingsTab(.meetings, route: .meeting(hit.itemID))
        case .visual:
            guard let id = hit.itemUUID else { return }
            showAmbientTab()
            ambientReveal = YapAmbientReveal(day: hit.day, itemID: "visual-\(id.uuidString)", opening: .photo(id))
        case .saved:
            guard let id = hit.itemUUID else { return }
            showAmbientTab()
            ambientReveal = YapAmbientReveal(day: hit.day, itemID: "saved-\(id.uuidString)", opening: .saved(id))
        case .note:
            guard let id = hit.itemUUID else { return }
            openNotes()
            meetingsNavigation.path.append(.note(id))
        case .dictation:
            open(.history(id: hit.itemUUID))
        case .person:
            showMeetingsTab(.meetings, route: .person(hit.itemID))
        }
    }

    /// The search sheet has left the screen.
    func globalSearchDismissed() {
        guard let hit = pendingSearchHit else { return }
        pendingSearchHit = nil
        jumpToSearchHit(hit)
    }

    private func revealAmbientTurn(_ hit: YapSearchHit) {
        showAmbientTab()
        // Moments are cut anew as lines come and go, so where a line is now is looked up now.
        for day in library.ambient.days {
            for episode in day.episodes where episode.turns.contains(where: { $0.id == hit.itemUUID }) {
                ambientReveal = YapAmbientReveal(day: day.key, itemID: episode.id, turnID: hit.itemUUID)
                return
            }
        }
        ambientReveal = YapAmbientReveal(day: hit.day)
    }
}
