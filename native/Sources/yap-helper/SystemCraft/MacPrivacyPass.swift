import AppKit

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
struct MacPrivacyPass: Sendable, Equatable {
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

    /// Two of the same time are taken back by the same lock.
    static func == (a: MacPrivacyPass, b: MacPrivacyPass) -> Bool { a.began == b.began }
}

extension MacSystemActions {
    /// Nil while anything is locked. Any thread.
    var privacyPass: @Sendable () -> MacPrivacyPass? {
        { [privacy, privacyEpoch] in MacPrivacyPass(privacy: privacy, epoch: privacyEpoch) }
    }
}

/// What `replace` needs of a pasteboard.
protocol TextClipboard {
    @discardableResult func clearContents() -> Int
    @discardableResult func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool
}

extension NSPasteboard: TextClipboard {}

extension TextClipboard {
    /// Replaces what is on the clipboard, unless `pass` was taken back: then nothing is touched, and it
    /// is false. Asked here and not earlier, since a click can still be on its way when what it was on
    /// is gone. Without a pass the text is nobody's secret.
    func replace(with text: String, ifAllowedBy pass: MacPrivacyPass?) -> Bool {
        guard pass?.isValid ?? true else { return false }
        clearContents()
        setString(text, forType: .string)
        return true
    }
}
