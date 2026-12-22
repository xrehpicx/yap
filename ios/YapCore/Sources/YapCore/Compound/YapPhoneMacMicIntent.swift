import Foundation

// The Phone Is the Mac's Mic: text is selected on the Mac, its replacement is spoken into
// the iPhone. By the time the words arrive the Mac may be in another app, or the selection
// may have changed. What was selected is checked again at the last moment, and when it is
// not exactly that any more, the text goes to the clipboard and nothing is overwritten.

/// Replace what is selected on the Mac with a dictation made on the iPhone.
public struct YapPhoneMacMicIntent: Codable, Equatable, Identifiable, Sendable, YapRedactedDescription {
    /// The longest an intent may be acted on.
    public static let maxAge: TimeInterval = 60

    public var id: UUID
    public var replacementText: String
    public var expectedFrontmostAppBundleID: String
    /// `selectionHash(of:)` of what was selected. The selection itself is never sent.
    public var expectedSelectionHash: String
    /// When the selection was read, by the Mac's clock.
    public var capturedAt: Date

    public init(
        id: UUID = UUID(),
        replacementText: String,
        expectedFrontmostAppBundleID: String,
        expectedSelectionHash: String,
        capturedAt: Date
    ) {
        self.id = id
        self.replacementText = replacementText
        self.expectedFrontmostAppBundleID = expectedFrontmostAppBundleID
        self.expectedSelectionHash = expectedSelectionHash
        self.capturedAt = capturedAt
    }

    /// SHA-256 of the selection's UTF-8 bytes, in lowercase hex. Exact on purpose: a changed
    /// space is a changed selection.
    public static func selectionHash(of selection: String) -> String {
        YapCompoundHash.sha256Hex(selection)
    }

    var redactedSummary: String { "id: \(id)" }
}

public enum YapMacSelectionFallbackReason: String, Codable, CaseIterable, Sendable {
    /// Nothing was dictated: replacing would only delete.
    case emptyReplacement
    /// More than 60 seconds since the selection was read, or a time that makes no sense.
    case expired
    /// Another app is in front, or it is not known which.
    case appChanged
    /// Nothing is selected, or it cannot be read.
    case noSelection
    case selectionChanged
}

public enum YapMacSelectionReplaceDecision: Codable, Equatable, Sendable {
    case replaceDirectly
    case fallbackToClipboard(reason: YapMacSelectionFallbackReason)
}

public enum YapMacSelectionReplaceGuard {
    /// Two readings of the time may be this far out of order.
    static let clockTolerance: TimeInterval = 2

    /// Ask immediately before replacing, with the app and selection as they are then.
    public static func evaluate(
        intent: YapPhoneMacMicIntent,
        currentBundleID: String?,
        currentSelection: String?,
        now: Date = Date()
    ) -> YapMacSelectionReplaceDecision {
        guard !intent.replacementText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .fallbackToClipboard(reason: .emptyReplacement)
        }
        let age = now.timeIntervalSince(intent.capturedAt)
        guard age >= -clockTolerance, age <= YapPhoneMacMicIntent.maxAge else {
            return .fallbackToClipboard(reason: .expired)
        }
        guard let currentBundleID, !currentBundleID.isEmpty,
              currentBundleID == intent.expectedFrontmostAppBundleID else {
            return .fallbackToClipboard(reason: .appChanged)
        }
        guard let currentSelection, !currentSelection.isEmpty else {
            return .fallbackToClipboard(reason: .noSelection)
        }
        guard YapPhoneMacMicIntent.selectionHash(of: currentSelection)
            == intent.expectedSelectionHash.lowercased() else {
            return .fallbackToClipboard(reason: .selectionChanged)
        }
        return .replaceDirectly
    }
}
