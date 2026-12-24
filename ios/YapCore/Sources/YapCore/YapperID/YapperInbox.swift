import Foundation

/// A card that was opened from a link, a file or a QR code, on its way into the contacts.
///
/// One at a time, and in memory only. With Privacy Lock on it waits here, unread and with nothing
/// changed, until the lock is off. Somebody new is asked about first. A newer card of a contact, and
/// one who has signed that they moved, is taken in without asking.
public final class YapperInbox: @unchecked Sendable {
    public enum Result: Equatable, Sendable {
        /// Privacy Lock is on. `resume` when it is off.
        case held
        /// Somebody new: `accept` or `dismiss`.
        case asks(YapperCard, YapperTrust, namesakes: Int)
        case done(YapperBook.Outcome)
        case refused(YapperBook.Failure)
        /// The contacts cannot be read or written now.
        case failed
    }

    private let vault: YapperVault
    private let lock = NSLock()
    private var waiting: (share: YapperShare, trust: YapperTrust)?

    public init(vault: YapperVault) { self.vault = vault }

    public var isEmpty: Bool { lock.withLock { waiting == nil } }

    public func receive(_ share: YapperShare, trust: YapperTrust) -> Result {
        lock.withLock { waiting = (share, trust) }
        return resume() ?? .failed
    }

    /// Goes on with what is waiting. Nil when nothing is.
    public func resume() -> Result? {
        guard let (share, trust) = lock.withLock({ waiting }) else { return nil }
        return settle {
            let outcome = try vault.preview(share, trust: trust)
            if case .added(let contact, let namesakes) = outcome { return .asks(contact.card, trust, namesakes: namesakes) }
            return try .done(vault.take(share, trust: trust))
        }
    }

    /// The user wants them as a contact.
    public func accept() -> Result? {
        guard let (share, trust) = lock.withLock({ waiting }) else { return nil }
        return settle { try .done(vault.take(share, trust: trust)) }
    }

    public func dismiss() { lock.withLock { waiting = nil } }

    private func settle(_ body: () throws -> Result) -> Result {
        let result: Result
        do { result = try body() } catch YapperVault.Failure.locked { return .held } catch let failure as YapperBook.Failure {
            result = .refused(failure)
        } catch { result = .failed }
        if case .asks = result { return result }
        dismiss()
        return result
    }
}
