import Foundation

public extension YapSharedStore {
    /// What is known of follow-ups, beside the keyboard's sentences. Nothing is read yet, so it can
    /// be made on the main thread.
    func makeFollowUpStore() -> YapFollowUpStore {
        // Stricter than `loadPrivacyLockEnabled()`, which has the lock off where nothing was saved:
        // every copy of the settings has to say that it is off, and there has to be one.
        YapFollowUpStore(storageURL: YapFollowUpStore.storageURL(inContainer: containerURL)) { [self] in
            !loadPrivacyLockEnabled() && isPrivacyLockConfirmedOff()
        }
    }
}
