import Foundation

// This Mac's side of `YapSeamlessPrivacy.swift` in YapCore, which yap-helper does not link. The types that
// cross the wire have the same fields and the same limits, and the tests of both packages read
// the same JSON. A change to one belongs in the other.

// What the seamless Mac and iPhone features ask before anything leaves a device or is said
// out loud. None of them logs what was said: the types that carry words describe themselves
// without them, so a stray `print` or log line shows only an identifier and a length.

/// The two locks, as this device knows them right now.
///
/// There is no default: whoever asks has to say how the locks stand. When that is not known,
/// `.locked` is the answer to give.
struct MacSeamlessPrivacyState: Equatable, Sendable {
    /// Privacy Lock, on the iPhone.
    var privacyLockEnabled: Bool
    /// The Ambient Vault, on the Mac.
    var vaultLocked: Bool

    init(privacyLockEnabled: Bool, vaultLocked: Bool) {
        self.privacyLockEnabled = privacyLockEnabled
        self.vaultLocked = vaultLocked
    }

    var isLocked: Bool { privacyLockEnabled || vaultLocked }

    static let locked = MacSeamlessPrivacyState(privacyLockEnabled: true, vaultLocked: true)
    static let unlocked = MacSeamlessPrivacyState(privacyLockEnabled: false, vaultLocked: false)
}

/// Checks shared by everything that comes in over the wire.
enum MacSeamlessWire {
    static let maxIdentifierLength = 128
    /// No session lasts a month. A time beyond that is damaged or made up.
    static let maxSessionSeconds = 31.0 * 86_400
    /// Leaves room to count on from any sequence number that is let in.
    static let maxSequence = Int.max - 1_000_000

    static func isValidIdentifier(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= maxIdentifierLength
            && !id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func isValidOffset(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds <= maxSessionSeconds
    }

    static func isValidSequence(_ sequence: Int) -> Bool {
        sequence >= 0 && sequence <= maxSequence
    }
}
