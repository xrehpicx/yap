import Combine
import Foundation
import YapCore

/// What was shared into Yap from other apps, for the Ambient timeline.
///
/// The share sheet (`YapShareExtension`) writes to the inbox in the App Group and says so. This
/// reads it, and half a minute after something was saved adds what was being said around it
/// (`YapShareRationaleSettler`), which the share sheet never gets to see.
///
/// Nothing that was shared, and nothing that was said about it, is ever logged.
@MainActor
final class YapShareInboxCoordinator: ObservableObject {
    static let shared = YapShareInboxCoordinator()

    /// The items, newest first, and what was being said as each was saved. For
    /// `YapShareTimelineProjector`, which leaves out what Privacy Lock hides: no view reads this.
    struct Shelf: Equatable {
        var items: [YapShareInboxItem] = []
        /// None while Privacy Lock is on.
        var rationales: [UUID: String] = [:]
    }

    @Published private(set) var shelf = Shelf()

    let inbox: YapShareInboxStore
    private let store: YapSharedStore
    private let rationales: YapShareRationaleStore
    /// Everything that reads or changes the files does so here, one after another: what is being
    /// written down about an item is never written after the item was deleted.
    private let files = DispatchQueue(label: "yap.share-inbox", qos: .utility)
    private var subscriptions = Set<AnyCancellable>()
    private var observation: UUID?
    private var ticking: Task<Void, Never>?
    /// Reads again once the newest item is old enough to be decided about, also when Yap is not
    /// listening.
    private var dueRefresh: Task<Void, Never>?
    private var isReading = false
    private var readsAgain = false
    /// Once, when Yap is started: what a share sheet that was cut short left behind goes.
    private var tidiesNext = true
    /// Goes up with every deletion, so that what was read before one is not shown after it.
    private var generation = 0
    /// There are items nothing has been decided about yet.
    private var hasUndecided = false
    private var lastChange: Date?

    /// Until it is told otherwise. Nothing is decided about before that.
    private var isLocked = true
    /// When Privacy Lock was on. What was said then is never quoted. Nobody can say any more when it
    /// was before Yap was started, so all of that time counts as well. That it came on after an
    /// item was saved is told by the item (`YapShareInboxItem.privacyLockGeneration`).
    private var lockedSince: Date? = .distantPast
    private var lockedSpans: [ClosedRange<Date>] = []

    static let tickSeconds: TimeInterval = 10

    init(store: YapSharedStore = .shared) {
        self.store = store
        inbox = YapShareInboxStore(sharedStore: store)
        rationales = YapShareRationaleStore(inbox: inbox)
    }

    /// Called once by the app model. From then on it reads the inbox when the share sheet says that
    /// it wrote to it, whenever Yap comes to the front (`YapApp`), and every ten seconds while Yap
    /// is listening.
    func attach(to app: YapAppModel) {
        subscriptions.removeAll()
        if observation == nil {
            observation = YapDarwinNotifier.shared.observe(.shareInboxChanged) {
                Task { @MainActor in YapShareInboxCoordinator.shared.refresh() }
            }
        }
        // Either says that it is on: the app's settings, or the saved ones (`isPrivacyLocked`).
        app.$settings.map(\.privacyLockEnabled)
            .combineLatest(YapVisualCaptureService.shared.$isPrivacyLocked) { $0 || $1 }
            .removeDuplicates()
            .sink { [weak self] in self?.privacyLockChanged(to: $0) }
            .store(in: &subscriptions)
        app.$isAmbientListening.combineLatest(app.$activeMeeting.map { $0 != nil }) { $0 || $1 }
            .removeDuplicates()
            .sink { [weak self] in self?.setTicking($0) }
            .store(in: &subscriptions)
        refresh()
    }

    private func privacyLockChanged(to locked: Bool) {
        let now = Date()
        isLocked = locked
        if locked {
            lockedSince = lockedSince ?? now
            shelf.rationales = [:]
            YapSavedPictureLoader.shared.forgetAll()
        } else {
            if let since = lockedSince { lockedSpans.append(since...max(since, now)) }
            lockedSince = nil
            // Nothing older than this is near an item that is still to be decided about by much.
            lockedSpans = Array(lockedSpans.suffix(50))
            refresh()
        }
    }

    /// While Yap is listening, which is when there is something to add to an item.
    private func setTicking(_ isOn: Bool) {
        ticking?.cancel()
        ticking = nil
        guard isOn else { return }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.tickSeconds))
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        guard (hasUndecided && !isLocked) || inbox.lastChange != lastChange else { return }
        refresh()
    }

    // MARK: - Reading

    private struct Reading: Sendable {
        var items: [YapShareInboxItem]
        var rationales: [UUID: String]
        /// When each item was saved that nothing has been decided about.
        var undecided: [Date]
        var lastChange: Date?
    }

    /// Reads the inbox again, away from the main thread, and decides about what is due.
    func refresh() {
        guard !isReading else {
            readsAgain = true
            return
        }
        isReading = true
        let generation = generation
        let spans = lockedSpans
        let mayDecide = !isLocked
        let tidying = tidiesNext
        tidiesNext = false
        let (inbox, rationales, store) = (inbox, rationales, store)
        files.async { [weak self] in
            let reading = Self.read(inbox, rationales, store, mayDecide: mayDecide, lockedSpans: spans, tidying: tidying)
            Task { @MainActor in self?.show(reading, generation: generation) }
        }
    }

    private nonisolated static func read(
        _ inbox: YapShareInboxStore, _ rationales: YapShareRationaleStore, _ store: YapSharedStore,
        mayDecide: Bool, lockedSpans: [ClosedRange<Date>], tidying: Bool
    ) -> Reading {
        if tidying { try? inbox.tidy(rationales: rationales) }
        let lastChange = inbox.lastChange
        let items = inbox.items()
        YapShareRationaleSettler.settle(
            items, in: rationales,
            unlockedGeneration: { mayDecide ? store.confirmedUnlockedGeneration : nil },
            isStillThere: { inbox.item(id: $0) != nil },
            turns: { store.loadTurns() },
            meetings: { store.loadMeetings() },
            lockedSpans: lockedSpans
        )
        let records = items.map { rationales.load(id: $0.id) }
        let words = store.isPrivacyLockConfirmedOff()
            ? zip(items, records).compactMap { item, record in record?.rationale.map { (item.id, $0.text) } } : []
        return Reading(
            items: items, rationales: Dictionary(words, uniquingKeysWith: { first, _ in first }),
            undecided: zip(items, records).compactMap { $1 == nil ? $0.createdAt : nil }, lastChange: lastChange
        )
    }

    private func show(_ reading: Reading, generation: Int) {
        isReading = false
        if generation == self.generation {
            hasUndecided = !reading.undecided.isEmpty
            waitUntilDue(reading.undecided)
            lastChange = reading.lastChange
            let next = Shelf(items: reading.items, rationales: isLocked ? [:] : reading.rationales)
            if next != shelf { shelf = next }
        } else {
            readsAgain = true
        }
        if readsAgain {
            readsAgain = false
            refresh()
        }
    }

    private func waitUntilDue(_ savedAt: [Date]) {
        dueRefresh?.cancel()
        let now = Date()
        let waits = savedAt.filter { !YapShareRationaleSource.isDue(savedAt: $0, now: now) }
            .map { YapShareRationaleSource.settleSeconds - now.timeIntervalSince($0) }
        guard let next = waits.min() else { return }
        dueRefresh = Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(next, 3_600) + 0.5))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    // MARK: - Deleting

    /// Deletes one item: its record, its file and thumbnail, and what was said around it. Returns
    /// whether it is gone.
    @discardableResult
    func delete(_ id: UUID) -> Bool {
        generation += 1
        let (inbox, rationales) = (inbox, rationales)
        let paths = shelf.items.first { $0.id == id }?.localRelativePaths ?? []
        let isGone = files.sync { () -> Bool in
            if (try? inbox.deleteCompletely(id: id, rationales: rationales)) != nil { return true }
            // What is left of it leads nowhere, and goes the next time Yap is opened (`tidy`).
            return inbox.item(id: id) == nil
        }
        guard isGone else { return false }
        paths.forEach(YapSavedPictureLoader.shared.forget)
        shelf.items.removeAll { $0.id == id }
        shelf.rationales[id] = nil
        yapLog(.app, "share.deleted", [:])
        return true
    }

    /// These turns were deleted, and with them whatever was quoted from them. All that are gone, as
    /// `YapSharedStore.deleteTurns(ids:)` returns them: the quote may be from the version of a
    /// sentence that was hidden behind the one that was deleted.
    func forget(turns ids: [UUID]) {
        // Also while the shelf is still empty: the first reading may be quoting from them just now.
        guard !ids.isEmpty else { return }
        generation += 1
        let rationales = rationales
        files.async { [weak self] in
            _ = try? rationales.forget(turns: ids)
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Clear Timeline: all of the inbox goes, with every file and quote in it. Returns whether it
    /// is gone.
    @discardableResult
    func eraseAll() -> Bool {
        generation += 1
        let inbox = inbox
        let count = shelf.items.count
        guard files.sync(execute: { (try? inbox.eraseAll()) != nil }) else {
            yapLog(.app, "share.erase_failed", ["count": count])
            refresh()
            return false
        }
        YapSavedPictureLoader.shared.forgetAll()
        shelf = Shelf()
        hasUndecided = false
        lastChange = nil
        if count > 0 { yapLog(.app, "share.erased", ["count": count]) }
        return true
    }
}
