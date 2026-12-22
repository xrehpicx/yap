import Foundation

// The Literal Key: the next take, or every take while the key is down, is written exactly as
// it was recognized. For passwords, codes, IDs and command line flags, which is also why
// nothing is learned from such a take and none of it is kept.

/// What may be done with a take.
public struct YapLiteralTakePolicy: Equatable, Sendable {
    public let isLiteral: Bool
    /// The locks and the mute were all known to be off when the take ended.
    private let isOpen: Bool

    fileprivate init(isLiteral: Bool, isOpen: Bool) {
        self.isLiteral = isLiteral
        self.isOpen = isOpen
    }

    public static let literal = YapLiteralTakePolicy(isLiteral: true, isOpen: false)

    public var formatsText: Bool { !isLiteral }
    public var capitalizes: Bool { !isLiteral }
    public var insertsPunctuation: Bool { !isLiteral }
    public var expandsEmoji: Bool { !isLiteral }
    public var rewritesRelativeDates: Bool { !isLiteral }
    /// Vocabulary corrections and spoken shortcuts.
    public var appliesVocabularyAndSnippets: Bool { !isLiteral }

    /// These two only say that this take has no objection. The user's own settings still count.
    public var mayLearnVocabulary: Bool { !isLiteral && isOpen }
    public var mayKeepHistorySnippet: Bool { !isLiteral && isOpen }

    /// The text to write. For a literal take that is `recognized`, byte for byte, and `format`
    /// is never called, so it cannot see the text either.
    public func text(recognized: String, format: (String) -> String) -> String {
        isLiteral ? recognized : format(recognized)
    }
}

public struct YapLiteralKey: Equatable, Sendable {
    private struct Take: Equatable, Sendable {
        var id: Int
        var isLiteral: Bool
    }

    /// Set by a tap, and used up by one take.
    public private(set) var isArmed = false
    public private(set) var isHeld = false
    private var take: Take?

    public init() {}

    /// Whether to show that literal mode is on: for the take being recorded, or the next one.
    public var isActive: Bool { take?.isLiteral ?? (isArmed || isHeld) }

    /// Literal for one take: the one being recorded, or else the next. Again to change one's
    /// mind, as long as no take has started with it.
    public mutating func toggleOnce() {
        if take != nil {
            take?.isLiteral = true
        } else {
            isArmed.toggle()
        }
    }

    /// Held at any time during a take, all of that take is literal. The secret may have been
    /// said before the key was down or after it was up again, and there is no telling which.
    public mutating func keyDown() {
        isHeld = true
        take?.isLiteral = true
    }

    /// The mode ends here. A take it was held in stays literal until it ends.
    public mutating func keyUp() {
        isHeld = false
    }

    public mutating func beginTake(_ id: Int) {
        // Told twice about one take: the tap was used up the first time, and still counts.
        guard take?.id != id else { return }
        take = Take(id: id, isLiteral: isArmed || isHeld)
        isArmed = false
    }

    /// Ends the take and says what may be done with it. Keep the answer with the take: the
    /// engine forgets it. A take it does not know, or was already asked about, is literal.
    public mutating func endTake(_ id: Int, privacy: YapFablePrivacy) -> YapLiteralTakePolicy {
        guard let ended = take, ended.id == id else { return .literal }
        take = nil
        return YapLiteralTakePolicy(isLiteral: ended.isLiteral, isOpen: privacy.isOpen)
    }

    /// The key's release may never arrive when Yap goes to the background or the event tap is
    /// turned off. Lets go of it, and of a tap nobody used. A running take keeps its answer.
    public mutating func reset() {
        isArmed = false
        isHeld = false
    }
}
