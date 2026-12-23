import Foundation

/// Whether a line of a saved recording may leave its page, by drag or by Force Click. Asked every
/// time, also half way through: a session can be sealed while a drag is on its way.
final class TranscriptGate: @unchecked Sendable {
    enum Refusal: Error, Equatable {
        /// The Ambient Vault has this session, or is about to.
        case sealed
        /// Privacy Lock is on, or this Mac is locked.
        case locked
        /// The session is not a folder of its own.
        case unavailable
    }

    static let shared = TranscriptGate()

    private let lock = NSLock()
    private var privacy: @Sendable () -> MacSystemPrivacy
    private let isSealed: @Sendable (URL) -> Bool

    /// Closed until it is told how to ask.
    init(
        privacy: @escaping @Sendable () -> MacSystemPrivacy = { .closed },
        isSealed: @escaping @Sendable (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) }
    ) {
        self.privacy = privacy
        self.isSealed = isSealed
    }

    func open(_ privacy: @escaping @Sendable () -> MacSystemPrivacy) {
        lock.withLock { self.privacy = privacy }
    }

    func close() {
        open { .closed }
    }

    func refusal(for session: URL, isAmbient: Bool) -> Refusal? {
        // Sealed counts also for one that is unlocked on screen: that was for looking.
        if isSealed(session) { return .sealed }
        let now = lock.withLock { privacy }()
        if now.macLocked || now.privacyLocked { return .locked }
        if isAmbient, now.vaultLocked { return .sealed }
        var info = stat()
        guard lstat(session.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return .unavailable }
        return nil
    }

    func check(_ session: URL, isAmbient: Bool) throws {
        if let refusal = refusal(for: session, isAmbient: isAmbient) { throw refusal }
    }
}
