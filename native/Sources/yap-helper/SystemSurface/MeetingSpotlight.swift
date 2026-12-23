import AppIntents
import CoreSpotlight
import Foundation

/// The part of Spotlight Yap writes to. Yap is the only one that writes there.
protocol MeetingSpotlightIndex: Sendable {
    func add(_ cards: [MeetingCard]) async throws
    func remove(_ ids: [String]) async throws
    func removeAll() async throws
}

@available(macOS 15, *)
struct SystemSpotlightIndex: MeetingSpotlightIndex {
    func add(_ cards: [MeetingCard]) async throws {
        try await CSSearchableIndex.default().indexAppEntities(cards.map(MeetingEntity.init))
    }

    func remove(_ ids: [String]) async throws {
        try await CSSearchableIndex.default().deleteAppEntities(identifiedBy: ids, ofType: MeetingEntity.self)
    }

    func removeAll() async throws {
        // All of Yap's: meetings are the only thing it puts there.
        try await CSSearchableIndex.default().deleteAllSearchableItems()
        try await CSSearchableIndex.default().deleteAppEntities(ofType: MeetingEntity.self)
    }
}

/// Keeps Spotlight at the meetings `MeetingSurfaceLibrary` shows. Not thread safe: one queue uses
/// it, and waits for Spotlight, so that whatever is cleared later is cleared after.
final class MeetingSpotlight {
    private static let batch = 100

    private let library: MeetingSurfaceLibrary
    private let index: any MeetingSpotlightIndex
    private let patience: TimeInterval
    private var indexed: [String: MeetingCard] = [:]
    /// At launch nobody knows what is in there, and after a failure neither.
    private var isUnsure = true
    private var hasSaidStuck = false

    init(library: MeetingSurfaceLibrary, index: any MeetingSpotlightIndex, patience: TimeInterval = 20) {
        self.library = library
        self.index = index
        self.patience = patience
    }

    /// False when Spotlight could not be cleared, and may still have something.
    @discardableResult
    func clear() -> Bool {
        guard isUnsure || !indexed.isEmpty else { return true }
        isUnsure = true
        guard wait({ [index] in try await index.removeAll() }) else {
            if !hasSaidStuck { Log.info("spotlight: could not be cleared, will be tried again") }
            hasSaidStuck = true
            return false
        }
        hasSaidStuck = false
        indexed = [:]
        isUnsure = false
        return true
    }

    /// False when Spotlight may have something it should not.
    @discardableResult
    func sync(isAllowed: () -> Bool) -> Bool {
        if isUnsure, !clear() { return false }
        let cards = library.cards()
        let wanted = Set(cards.map(\.id))
        let gone = indexed.keys.filter { !wanted.contains($0) }
        if !gone.isEmpty {
            guard wait({ [index] in try await index.remove(gone) }) else {
                isUnsure = true
                return clear()
            }
            gone.forEach { indexed[$0] = nil }
        }
        let changed = cards.filter { indexed[$0.id] != $0 }
        for start in stride(from: 0, to: changed.count, by: Self.batch) {
            guard isAllowed() else { return clear() }
            // Asked again right before: a meeting can be sealed or forgotten since the list was made.
            let some = changed[start..<min(start + Self.batch, changed.count)].filter { library.meeting($0.id)?.card == $0 }
            guard !some.isEmpty else { continue }
            guard wait({ [index] in try await index.add(some) }) else {
                isUnsure = true
                return clear()
            }
            some.forEach { indexed[$0.id] = $0 }
        }
        return isAllowed() ? true : clear()
    }

    /// Whether `work` is done in time. One that is late may still come through, so whoever gets
    /// false does not know what Spotlight has.
    private func wait(_ work: @escaping @Sendable () async throws -> Void) -> Bool {
        let outcome = FirstAnswer<Bool>(), done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do {
                try await work()
                outcome.give(true)
            } catch {
                outcome.give(false)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + patience)
        outcome.give(false)
        return (outcome.given ?? nil) ?? false
    }
}
