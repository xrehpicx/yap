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
/// it, and waits for Spotlight, so that whatever is cleared later is cleared after. What Spotlight
/// does not finish in time can still come through after a clear: see `LateSpotlightWork`.
final class MeetingSpotlight {
    private static let batch = 100

    private let library: MeetingSurfaceLibrary
    private let index: any MeetingSpotlightIndex
    private let patience: TimeInterval
    private var indexed: [String: MeetingCard] = [:]
    /// At launch nobody knows what is in there, and after a failure neither.
    private var isUnsure = true
    private var hasSaidStuck = false
    private let late = LateSpotlightWork()

    /// Late work came through and was cleared away. Only now can Spotlight be told again. Any thread.
    var onLateWorkOver: (@Sendable () -> Void)? {
        get { late.onOver }
        set { late.onOver = newValue }
    }

    init(library: MeetingSurfaceLibrary, index: any MeetingSpotlightIndex, patience: TimeInterval = 20) {
        self.library = library
        self.index = index
        self.patience = patience
    }

    /// False when Spotlight could not be cleared, and may still have something or get it from work
    /// that is late. It stays unsure until then, and while it is, `sync` adds nothing.
    @discardableResult
    func clear() -> Bool {
        guard isUnsure || !indexed.isEmpty else { return true }
        isUnsure = true
        // Asked before: what is late when this clear begins may come through behind it.
        let isLast = late.isEmpty
        guard wait({ [index] in try await index.removeAll() }) else {
            if !hasSaidStuck { Log.info("spotlight: could not be cleared, will be tried again") }
            hasSaidStuck = true
            return false
        }
        hasSaidStuck = false
        indexed = [:]
        isUnsure = !isLast
        return isLast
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
    /// false does not know what Spotlight has. It is cleared away the moment it does, by its own
    /// task: this queue may be waiting for something else then, or nobody may use it any more.
    private func wait(_ work: @escaping @Sendable () async throws -> Void) -> Bool {
        let run = LateSpotlightWork.Run(), done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [late, index] in
            var isDone = true
            do { try await work() } catch { isDone = false }
            guard !late.finish(run, isDone: isDone) else {
                done.signal()
                return
            }
            do { try await index.removeAll() } catch { Log.info("spotlight: late work could not be cleared yet") }
            late.over()
        }
        _ = done.wait(timeout: .now() + patience)
        return late.giveUp(run)
    }
}

/// Counts the work Spotlight did not finish in time, until it has come through and is cleared away.
private final class LateSpotlightWork: @unchecked Sendable {
    /// One piece of work. Only touched under the lock below, so that it is either in time or late.
    final class Run: @unchecked Sendable {
        fileprivate var isDone: Bool?
        fileprivate var isLate = false
    }

    private let lock = NSLock()
    private var count = 0
    private var whenOver: (@Sendable () -> Void)?

    var isEmpty: Bool { lock.withLock { count == 0 } }

    var onOver: (@Sendable () -> Void)? {
        get { lock.withLock { whenOver } }
        set { lock.withLock { whenOver = newValue } }
    }

    /// False when nobody waits for it any more.
    func finish(_ run: Run, isDone: Bool) -> Bool {
        lock.withLock {
            run.isDone = isDone
            return !run.isLate
        }
    }

    /// What came of it. From here on it is late if nothing did.
    func giveUp(_ run: Run) -> Bool {
        lock.withLock {
            if let isDone = run.isDone { return isDone }
            run.isLate = true
            count += 1
            return false
        }
    }

    func over() {
        let whenOver = lock.withLock { () -> (@Sendable () -> Void)? in
            count -= 1
            return self.whenOver
        }
        whenOver?()
    }
}
