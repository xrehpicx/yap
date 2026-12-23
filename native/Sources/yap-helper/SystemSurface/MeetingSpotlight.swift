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

/// Says that Spotlight has to be cleared, in memory and as an empty file, so that a Yap that quits
/// or crashes before it is done still knows at the next launch. Any thread.
final class SpotlightClearMarker: @unchecked Sendable {
    static let standard = Paths.support.appendingPathComponent("spotlight-needs-clear")

    /// An earlier run did not get to it. Anything under that name counts, whatever it is.
    let isLeftOver: Bool

    private let url: URL
    private let lock = NSLock()
    /// At launch nobody knows what is in there, file or not.
    private var isNeeded = true
    private var isWritten: Bool

    init(_ url: URL) {
        self.url = url
        isLeftOver = Self.inFolder(of: url, create: false) { name, folder in
            NoFollowFile.read(name, in: folder, maxBytes: 0) != .missing
        } ?? false
        isWritten = isLeftOver
    }

    var isSet: Bool { lock.withLock { isNeeded } }

    func set() {
        lock.withLock {
            isNeeded = true
            guard !isWritten else { return }
            isWritten = Self.inFolder(of: url, create: true) { NoFollowFile.replace($0, in: $1, with: Data()) } ?? false
            if !isWritten { Log.info("spotlight: could not note that it has to be cleared") }
        }
    }

    func remove() {
        lock.withLock {
            isNeeded = false
            guard isWritten else { return }
            // One that stays only means one clear too many at the next launch.
            isWritten = !(Self.inFolder(of: url, create: false) { NoFollowFile.remove($0, in: $1) } ?? false)
        }
    }

    private static func inFolder(of url: URL, create: Bool, _ body: (String, Int32) -> Bool) -> Bool? {
        guard let (above, name) = NoFollowFile.split(url.path),
              let folder = NoFollowFile.openFolder(above, create: create) else { return nil }
        defer { close(folder) }
        return body(name, folder)
    }
}

/// Keeps Spotlight at the meetings `MeetingSurfaceLibrary` shows.
///
/// Everything is done in one line, which waits for Spotlight, so that whatever is cleared later is
/// cleared after. What Spotlight does not finish in time is late, and may still come through behind
/// a clear. So it is cleared again once it has, and nothing is added before. A clear that is owed is
/// tried until it is done, also when nobody uses this any more: the line keeps it alive.
final class MeetingSpotlight: @unchecked Sendable {
    private static let batch = 100

    private let library: MeetingSurfaceLibrary
    private let index: any MeetingSpotlightIndex
    private let marker: SpotlightClearMarker
    private let patience: TimeInterval
    private let retryAfter: TimeInterval

    // Only touched in the line.
    private let line = DispatchQueue(label: "yap.spotlight", qos: .userInitiated)
    private var indexed: [String: MeetingCard] = [:]
    private var late = 0
    /// Those of them that are not clears, and may leave something.
    private var lateChanges = 0
    private var attempts = 0
    private var hasSaidStuck = false

    private let lock = NSLock()
    private var whenCleared: (@Sendable () -> Void)?

    /// A clear that was owed is done, without being asked for. Only now can Spotlight be told
    /// again. Any thread.
    var onCleared: (@Sendable () -> Void)? {
        get { lock.withLock { whenCleared } }
        set { lock.withLock { whenCleared = newValue } }
    }

    init(
        library: MeetingSurfaceLibrary, index: any MeetingSpotlightIndex, marker: SpotlightClearMarker,
        patience: TimeInterval = 20, retryAfter: TimeInterval = 30
    ) {
        self.library = library
        self.index = index
        self.marker = marker
        self.patience = patience
        self.retryAfter = retryAfter
        // Whether Spotlight is on or not, and before anything is added.
        if marker.isLeftOver { line.async { self.clearOwed() } }
    }

    /// A clear will be asked for. Noted right away, since the line may be busy. Any thread.
    func willClear() { marker.set() }

    /// False when Spotlight could not be cleared, and may still have something or get it from work
    /// that is late. It is owed until then, and while it is, `sync` adds nothing.
    @discardableResult
    func clear() -> Bool { line.sync { clearNow() } }

    /// False when Spotlight may have something it should not.
    @discardableResult
    func sync(isAllowed: () -> Bool) -> Bool { line.sync { syncNow(isAllowed) } }

    // MARK: In the line

    private func clearNow() -> Bool {
        guard marker.isSet || !indexed.isEmpty else { return true }
        marker.set()
        attempts += 1
        // Asked before: what is late when this clear begins may come through behind it.
        let isLast = lateChanges == 0
        guard wait(isLastClear: isLast, { [index] in try await index.removeAll() }) else {
            if !hasSaidStuck { Log.info("spotlight: could not be cleared, will be tried again") }
            hasSaidStuck = true
            let attempt = attempts
            line.asyncAfter(deadline: .now() + retryAfter) { [self] in
                // Unless somebody else has tried since.
                if attempts == attempt { clearOwed() }
            }
            return false
        }
        return isLast && settle()
    }

    /// Cleared for good, unless something is late: an old clear could take away what is added next.
    private func settle() -> Bool {
        guard late == 0 else { return false }
        hasSaidStuck = false
        indexed = [:]
        marker.remove()
        return true
    }

    private func clearOwed() {
        if marker.isSet, clearNow() { onCleared?() }
    }

    private func syncNow(_ isAllowed: () -> Bool) -> Bool {
        if marker.isSet, !clearNow() { return false }
        let cards = library.cards()
        let wanted = Set(cards.map(\.id))
        let gone = indexed.keys.filter { !wanted.contains($0) }
        if !gone.isEmpty {
            guard wait({ [index] in try await index.remove(gone) }) else {
                marker.set()
                return clearNow()
            }
            gone.forEach { indexed[$0] = nil }
        }
        let changed = cards.filter { indexed[$0.id] != $0 }
        for start in stride(from: 0, to: changed.count, by: Self.batch) {
            guard isAllowed() else { return clearNow() }
            // Asked again right before: a meeting can be sealed or forgotten since the list was made.
            let some = changed[start..<min(start + Self.batch, changed.count)].filter { library.meeting($0.id)?.card == $0 }
            guard !some.isEmpty else { continue }
            guard wait({ [index] in try await index.add(some) }) else {
                marker.set()
                return clearNow()
            }
            some.forEach { indexed[$0.id] = $0 }
        }
        return isAllowed() ? true : clearNow()
    }

    /// Whether `work` is done in time. One that is late may still come through, so whoever gets
    /// false does not know what Spotlight has. `isLastClear` is nil for what is not a clear.
    private func wait(isLastClear: Bool? = nil, _ work: @escaping @Sendable () async throws -> Void) -> Bool {
        let run = SpotlightRun(), done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [self] in
            var isDone = true
            do { try await work() } catch { isDone = false }
            guard run.finish(isDone) else {
                let isCleared = isDone && isLastClear == true
                line.async { self.cameThrough(isChange: isLastClear == nil, isCleared: isCleared) }
                return
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + patience)
        if let isDone = run.giveUp() { return isDone }
        late += 1
        if isLastClear == nil { lateChanges += 1 }
        marker.set()
        return false
    }

    /// Late work is over. A slow clear is as good as a quick one, since nothing was added meanwhile.
    private func cameThrough(isChange: Bool, isCleared: Bool) {
        late -= 1
        if isChange { lateChanges -= 1 }
        guard isCleared else { return clearOwed() }
        if settle() { onCleared?() }
    }
}

/// One piece of work, which is either in time or late.
private final class SpotlightRun: @unchecked Sendable {
    private let lock = NSLock()
    private var isDone: Bool?
    private var isLate = false

    /// False when nobody waits for it any more.
    func finish(_ isDone: Bool) -> Bool {
        lock.withLock {
            self.isDone = isDone
            return !isLate
        }
    }

    /// What came of it. When nothing did, it is late from here on.
    func giveUp() -> Bool? {
        lock.withLock {
            isLate = isDone == nil
            return isDone
        }
    }
}
