import Foundation

// The Mac's twin of `YapRedactedDebugOutput` in YapCore.

/// A value that holds what somebody said or typed and must never print it. It describes itself
/// by counts alone, so a stray `print`, `dump` or failed assertion puts no words into a log.
public protocol RedactedDebugOutput: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var redactedSummary: String { get }
}

public extension RedactedDebugOutput {
    var description: String { redactedSummary }
    var debugDescription: String { redactedSummary }
    var customMirror: Mirror {
        Mirror(self, children: ["redacted": redactedSummary], displayStyle: .struct)
    }
}
