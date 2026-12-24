import Combine
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers
import YapCore

/// Puts the meetings recorded here, their marks and their whiteboards into the iPhone's search.
/// Never what was said: a title, a summary of a line or two, who was there, and what is written on
/// a whiteboard. What goes in is `YapSpotlightIndexPolicy`'s to say, and `YapSpotlightIndexer`
/// writes it.
///
/// With Privacy Lock on, or no telling whether it is, there is nothing of Yap's in there. In the app
/// only: no extension may link CoreSpotlight.
@MainActor
final class YapSpotlightService {
    static let shared = YapSpotlightService()

    /// Meetings change many times while one is saved, named and summed up.
    private static let settleTime: TimeInterval = 2

    private let lock = LockState()
    private var indexer: YapSpotlightIndexer?
    private weak var app: YapAppModel?
    private var changes: AnyCancellable?
    private var last: YapSpotlightContent?

    /// The lock as this app was told, and as it is saved: either one counts.
    private final class LockState: @unchecked Sendable {
        private let lock = NSLock()
        private var isLockedHere = true
        private var store: YapSharedStore?

        func attach(_ store: YapSharedStore) { lock.withLock { self.store = store } }
        func set(_ isLocked: Bool) { lock.withLock { isLockedHere = isLocked } }

        var isLocked: Bool {
            let (isLockedHere, store) = lock.withLock { (self.isLockedHere, self.store) }
            guard !isLockedHere, let store else { return true }
            // The second also has it on when the saved copies do not agree.
            return store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown
        }
    }

    func attach(to app: YapAppModel) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        self.app = app
        lock.attach(app.store)
        lock.set(app.settings.privacyLockEnabled)
        indexer = YapSpotlightIndexer(index: YapSystemSpotlightIndex()) { [lock] in lock.isLocked }
        changes = Publishers.Merge3(
            app.library.$entries.map { _ in () },
            app.$bookmarks.map { _ in () },
            YapVisualCaptureService.shared.$moments.map { _ in () }
        )
        .debounce(for: .seconds(Self.settleTime), scheduler: DispatchQueue.main)
        .sink { [weak self] in self?.refresh() }
        // Before anything else is waited for: it may have come on just before Yap was ended.
        if lock.isLocked { purge() }
    }

    /// In the turn the lock changes. Coming on, everything goes at once.
    func setPrivacyLocked(_ isLocked: Bool) {
        lock.set(isLocked)
        if isLocked { purge() } else { refresh() }
    }

    /// Yap came forward. Spotlight cannot be written to while the iPhone is locked, so what could not
    /// be done then is done now.
    func becameActive() {
        last = nil
        refresh()
    }

    /// Yap is being left: a meeting that was deleted a moment ago does not stay in there until it is
    /// opened again.
    func enteredBackground() { refresh() }

    /// Hands over what there is now.
    private func refresh() {
        guard let app, let indexer else { return }
        guard !lock.isLocked else { return purge() }
        let content = YapSpotlightContent(
            entries: app.library.entries, bookmarks: app.bookmarks, visualMoments: YapVisualCaptureService.shared.moments
        )
        guard content != last else { return }
        last = content
        inBackground { await indexer.update(content) }
    }

    private func purge() {
        guard let indexer else { return }
        last = nil
        inBackground { await indexer.purge() }
    }

    /// The user may leave Yap right after switching the lock on, or deleting something.
    private func inBackground(_ work: @escaping @Sendable () async -> Void) {
        let background = YapBackgroundHold(name: "Yap Spotlight")
        Task {
            await work()
            background.end()
        }
    }

    /// Where the entry that was tapped in Spotlight leads.
    static func link(of activity: NSUserActivity) -> URL? {
        (activity.userInfo?[CSSearchableItemActivityIdentifier] as? String).flatMap(YapSpotlightLink.url(forItemIdentifier:))
    }
}

/// An index of Yap's own, which cannot be read while the iPhone is locked.
private struct YapSystemSpotlightIndex: YapSpotlightIndex {
    /// How long Spotlight gets for one thing. On iOS 27.3 it can do as it is told and never say so.
    private static let patience: TimeInterval = 8

    // It takes calls from any thread.
    private nonisolated(unsafe) let index = CSSearchableIndex(name: "yap", protectionClass: .complete)

    func add(_ items: [YapSpotlightItem]) async throws {
        let entries = items.map { item in
            let attributes = CSSearchableItemAttributeSet(contentType: .text)
            attributes.title = item.title
            attributes.displayName = item.title
            attributes.contentDescription = item.contentDescription
            attributes.keywords = item.keywords
            attributes.contentCreationDate = item.timestamp
            let entry = CSSearchableItem(
                uniqueIdentifier: item.uniqueIdentifier, domainIdentifier: item.domainIdentifier, attributeSet: attributes
            )
            // Otherwise iOS lets go of it after a month.
            entry.expirationDate = .distantFuture
            return entry
        }
        try await answered { index.indexSearchableItems(entries, completionHandler: $0) }
    }

    func remove(_ identifiers: [String]) async throws {
        try await answered { index.deleteSearchableItems(withIdentifiers: identifiers, completionHandler: $0) }
    }

    func removeAll() async throws {
        try await answered { index.deleteAllSearchableItems(completionHandler: $0) }
    }

    private func answered(_ work: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        let answer = Answer()
        try await withCheckedThrowingContinuation { continuation in
            answer.wait(continuation)
            work { answer.give($0) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.patience) { answer.give(YapSpotlightNoAnswer()) }
        }
    }

    /// The first one counts.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?

        func wait(_ continuation: CheckedContinuation<Void, Error>) { lock.withLock { self.continuation = continuation } }

        func give(_ error: Error?) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            if let error { waiting?.resume(throwing: error) } else { waiting?.resume() }
        }
    }
}
