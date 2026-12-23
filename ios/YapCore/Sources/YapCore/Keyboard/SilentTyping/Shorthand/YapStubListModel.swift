import Combine
import Foundation

/// What "Your Stubs" in Yap shows. The stubs are read off the main thread, and only the last read
/// that was asked for counts: one from before Privacy Lock went on, or from before a change, never
/// comes back over what came after it.
@MainActor
public final class YapStubListModel: ObservableObject {
    public enum State: Equatable, Sendable {
        case loading
        case open(YapStubBook)
        /// Privacy Lock is on, or nobody can tell. The stubs are not kept here either.
        case locked
        /// There is a file, and it makes no sense. It is never written over without being asked.
        case damaged
    }

    @Published public private(set) var state = State.loading

    private let store: YapStubStore
    private let read: @Sendable () -> YapStubBook?
    private var reading: Task<Void, Never>?
    /// Goes up with every read, change and lock.
    private var generation = 0

    public convenience init(store: YapStubStore) {
        self.init(store: store) { store.load() }
    }

    init(store: YapStubStore, read: @escaping @Sendable () -> YapStubBook?) {
        self.store = store
        self.read = read
    }

    deinit { reading?.cancel() }

    /// Empty for as long as there is nothing to be shown.
    public var book: YapStubBook {
        if case .open(let book) = state { return book }
        return YapStubBook()
    }

    /// Reads the stubs again. What is shown stays until then, unless Privacy Lock is on.
    public func refresh() {
        guard store.isOpen else { return lock() }
        let read = read, mine = supersede()
        reading = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let book = read()
            guard !Task.isCancelled else { return }
            await self?.finish(book, of: mine)
        }
    }

    private func finish(_ book: YapStubBook?, of read: Int) {
        guard read == generation else { return }
        // It was off when the stubs were read. This is when they are shown.
        guard store.isOpen else { return lock() }
        reading = nil
        show(book.map(State.open) ?? .damaged)
    }

    /// Privacy Lock went on: the stubs go at once, with whatever is still being read.
    public func lock() {
        supersede()
        show(.locked)
    }

    /// Throws `YapDraftRejection.privacyLocked` with nothing done under Privacy Lock, and otherwise
    /// what `YapStubStore.change` does.
    public func change(_ change: (inout YapStubBook) throws -> Void) throws {
        guard let saved = try store.change(change), store.isOpen else {
            lock()
            throw YapDraftRejection.privacyLocked
        }
        supersede()
        show(.open(saved))
    }

    /// Every stub goes, also those that cannot be read.
    public func clear() throws {
        defer { refresh() }
        try store.clear()
    }

    @discardableResult
    private func supersede() -> Int {
        generation += 1
        reading?.cancel()
        reading = nil
        return generation
    }

    private func show(_ next: State) {
        if state != next { state = next }
    }
}
