import Foundation

// What the six tactile dictation and presence engines share. The iPhone and the Mac follow the
// same rules, so every file in this folder exists twice, byte for byte:
//   ios/YapCore/Sources/YapCore/FableR3/
//   native/Sources/yap-helper/FableR3/
// The two packages do not depend on each other. A test in both compares the copies: change
// one, copy it over the other.

/// How the locks and the mute stand on this device right now.
///
/// Fails closed: one whose state is not known (`nil`) counts as on. An iPhone without a vault
/// says so with `vaultLocked: false`.
public struct YapFablePrivacy: Equatable, Sendable {
    public var privacyLocked: Bool?
    public var privacyMuted: Bool?
    public var vaultLocked: Bool?

    public init(privacyLocked: Bool?, privacyMuted: Bool?, vaultLocked: Bool?) {
        self.privacyLocked = privacyLocked
        self.privacyMuted = privacyMuted
        self.vaultLocked = vaultLocked
    }

    public static let open = YapFablePrivacy(privacyLocked: false, privacyMuted: false, vaultLocked: false)
    /// The answer to give before anything has been read.
    public static let unknown = YapFablePrivacy(privacyLocked: nil, privacyMuted: nil, vaultLocked: nil)

    /// What was said must not be shown, read out or learned from.
    public var hidesContent: Bool { privacyLocked != false || vaultLocked != false }
    /// The microphone must be off.
    public var silencesMicrophone: Bool { privacyMuted != false }
    public var isOpen: Bool { !hidesContent && !silencesMicrophone }
}

/// Times in seconds on a clock that only runs forward: `ProcessInfo.systemUptime`, or the
/// position in a session. Never the time of day, which can jump.
enum YapFableTime {
    /// Ten years. Past it a number is damaged, and a `Double` starts to lose milliseconds.
    static let maximum: TimeInterval = 10 * 366 * 86_400
    /// 100.45 - 100 is a little more than 0.45 in binary. A microsecond hides that.
    static let slack: TimeInterval = 0.000_001

    static func isValid(_ time: TimeInterval) -> Bool {
        time.isFinite && time >= 0 && time <= maximum
    }

    /// `value` inside `range`, or `fallback` for something that is not a number.
    static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard !value.isNaN else { return fallback }
        return min(range.upperBound, max(range.lowerBound, value))
    }
}

/// A type that holds something private: words, or how loudly somebody speaks. Printing,
/// dumping or logging one shows its name and nothing else.
protocol YapFablePrivate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension YapFablePrivate {
    public var description: String { "\(Self.self)(private)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
