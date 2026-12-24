import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Privacy Lock for Chats, from any thread. Shut until somebody has said that it is open.
public final class YapMeshGate: @unchecked Sendable {
    private let lock = NSLock()
    private var said = true
    private let isPrivacyLocked: @Sendable () -> Bool

    /// - Parameter isPrivacyLocked: what is saved, read afresh every time. True when it cannot be told.
    public init(isPrivacyLocked: @escaping @Sendable () -> Bool) { self.isPrivacyLocked = isPrivacyLocked }

    /// The app has said so, or what is saved says so, or that cannot be read.
    public var isLocked: Bool { lock.withLock { said } || isPrivacyLocked() }

    public func say(_ locked: Bool) { lock.withLock { said = locked } }

    /// Nil under lock: `work` is not begun then, and what it came to is dropped when the lock came on
    /// meanwhile.
    public func whileOpen<T>(_ work: () throws -> T) rethrows -> T? {
        guard !isLocked else { return nil }
        let value = try work()
        return isLocked ? nil : value
    }
}
