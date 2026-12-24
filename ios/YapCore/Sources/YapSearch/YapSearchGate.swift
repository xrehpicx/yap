import Foundation

/// Whether anything may be searched. The app says so, and so do the saved settings, which are read
/// again each time and count as locked when they cannot be.
@MainActor
public final class YapSearchGate {
    /// The app has heard of the lock, or has not opened yet.
    public var isShut = true
    private let isPrivacyLocked: @MainActor () -> Bool

    public init(isPrivacyLocked: @escaping @MainActor () -> Bool) { self.isPrivacyLocked = isPrivacyLocked }

    public var isLocked: Bool { isShut || isPrivacyLocked() }

    /// What `work` comes to, or `nil` under Privacy Lock: `work` is not begun then, and what it came to
    /// is dropped when the lock came on meanwhile.
    public func whileOpen<Value>(_ work: () -> Value) -> Value? {
        guard !isLocked else { return nil }
        let value = work()
        return isLocked ? nil : value
    }
}
