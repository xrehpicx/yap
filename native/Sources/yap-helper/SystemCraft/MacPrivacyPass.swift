import Foundation

/// Goes up with every Privacy Mute, vault lock, screen lock and Forget, and never down: one that is
/// over again was still there. Any thread.
final class MacPrivacyEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var count: UInt64 { lock.withLock { value } }

    func advance() { lock.withLock { value += 1 } }
}

/// Leave to do one thing with something private. There is none while anything is locked, and the
/// first lock or Forget after it was given takes it back for good, also when that is over by the
/// time anybody looks.
struct MacPrivacyPass: Sendable {
    private let privacy: @Sendable () -> MacSystemPrivacy
    private let epoch: @Sendable () -> UInt64
    private let began: UInt64

    init?(privacy: @escaping @Sendable () -> MacSystemPrivacy, epoch: @escaping @Sendable () -> UInt64) {
        // Counted first: a lock between the two lines is then seen by either.
        began = epoch()
        guard !privacy().isClosed else { return nil }
        self.privacy = privacy
        self.epoch = epoch
    }

    var isValid: Bool { !privacy().isClosed && epoch() == began }
}

extension MacSystemActions {
    /// Nil while anything is locked. Any thread.
    var privacyPass: @Sendable () -> MacPrivacyPass? {
        { [privacy, privacyEpoch] in MacPrivacyPass(privacy: privacy, epoch: privacyEpoch) }
    }
}
