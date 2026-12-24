import Foundation

/// Privacy Lock for whatever runs off the main thread: as the app was told, and as it is saved.
/// Either one counts. It is read again each time, and is on when there is no telling.
public final class YapPrivacyLockState: @unchecked Sendable {
    private let lock = NSLock()
    private var isLockedHere: Bool
    private var store: YapSharedStore?

    /// On until there is a store to read, whatever it is told.
    public init(store: YapSharedStore? = nil, isLocked: Bool = true) {
        self.store = store
        isLockedHere = isLocked
    }

    public func attach(_ store: YapSharedStore) { lock.withLock { self.store = store } }

    /// What the app was told. A lock that could not be saved yet counts; one that is off here is
    /// still on when that is what is saved.
    public func set(_ isLocked: Bool) { lock.withLock { isLockedHere = isLocked } }

    public var isLocked: Bool {
        let (isLockedHere, store) = lock.withLock { (self.isLockedHere, self.store) }
        guard !isLockedHere, let store else { return true }
        // The second also has it on when the saved copies do not agree.
        return store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown
    }
}
