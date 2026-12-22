import Foundation

// What the keyboard helpers in this folder share: where they may run at all, and a thin
// wrapper around `NSRegularExpression`. Nothing here, or in the files next to it, logs. The
// types that carry someone's words describe themselves by length only, so a stray
// interpolation into a log line cannot leak a draft or a clip.

/// The field the cursor is in, and whether Privacy Lock is on. Every helper takes one, and
/// decides for itself with it: a caller cannot forget to check.
public struct YapPsychicFieldContext: Equatable, Sendable {
    /// `UITextInputTraits.isSecureTextEntry`: a password field.
    public var isSecureTextEntry: Bool
    public var isPrivacyLockEnabled: Bool

    public init(isSecureTextEntry: Bool, isPrivacyLockEnabled: Bool = false) {
        self.isSecureTextEntry = isSecureTextEntry
        self.isPrivacyLockEnabled = isPrivacyLockEnabled
    }

    /// The chip repeats part of the draft in the keyboard's bar, so Privacy Lock hides it.
    public var allowsInlineUtilities: Bool { !isSecureTextEntry && !isPrivacyLockEnabled }

    /// An edit changes text that is already in the field and shows nothing that was stored,
    /// so Privacy Lock leaves it alone.
    public var allowsVoiceEdits: Bool { !isSecureTextEntry }

    /// Clips and Heard lines are stored words: hidden by Privacy Lock.
    public var allowsCollage: Bool { !isSecureTextEntry && !isPrivacyLockEnabled }

    public var allowsTechnicalFormatting: Bool { !isSecureTextEntry }
}

/// One regular expression, matched without regard to case.
struct YapPsychicPattern: @unchecked Sendable {
    private let regex: NSRegularExpression

    /// Patterns are literals in this folder; a broken one is a programming error that the
    /// tests catch.
    init(_ pattern: String, caseSensitive: Bool = false) {
        regex = try! NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
    }

    struct Match {
        let range: Range<String.Index>
        let groups: [Range<String.Index>?]
        private let source: String

        fileprivate init?(_ result: NSTextCheckingResult, in text: String) {
            guard let range = Range(result.range, in: text) else { return nil }
            self.range = range
            groups = (0..<result.numberOfRanges).map { Range(result.range(at: $0), in: text) }
            source = text
        }

        /// The text of a capture group, `nil` when it took no part in the match.
        subscript(_ group: Int) -> String? {
            groups[group].map { String(source[$0]) }
        }
    }

    func first(in text: String) -> Match? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { Match($0, in: text) }
    }

    func all(in text: String) -> [Match] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Match($0, in: text) }
    }

    func matches(_ text: String) -> Bool {
        first(in: text) != nil
    }

    /// An alternation of literal phrases, the longest first so "tokyo time" beats "tokyo".
    static func alternation(_ phrases: some Sequence<String>) -> String {
        phrases.sorted { ($0.count, $0) > ($1.count, $1) }
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
    }
}
