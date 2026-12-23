import Foundation

/// A change to the text, as the moves, deletes and inserts that make it.
public struct YapHoldSpaceEditPlan: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Kind: String, Sendable {
        /// Another word took a doubtful one's place.
        case swap
        /// Something was carried to another place.
        case move
        /// Something was carried off the top.
        case discard
    }

    /// In grapheme clusters, as everything here.
    public enum Step: Equatable, Sendable {
        case move(Int)
        case delete(Int)
        case insert(String)
    }

    public var kind: Kind
    public var steps: [Step]
    /// The text round the cursor it was worked out for. It may be done on no other.
    public var before: String
    public var after: String
    public var removed: String
    public var inserted: String

    /// The text round the cursor once it is done. `nil` when a step goes past the text.
    public func applied() -> (before: String, after: String)? {
        var before = before, after = after
        for step in steps {
            switch step {
            case .move(let count) where count >= 0:
                guard count <= after.count else { return nil }
                before += after.prefix(count)
                after = String(after.dropFirst(count))
            case .move(let count):
                guard -count <= before.count else { return nil }
                after = before.suffix(-count) + after
                before = String(before.dropLast(-count))
            case .delete(let count):
                guard count >= 0, count <= before.count else { return nil }
                before = String(before.dropLast(count))
            case .insert(let text):
                before += text
            }
        }
        return (before, after)
    }

    public var redactedSummary: String {
        "YapHoldSpaceEditPlan(\(kind.rawValue), -\(removed.count) +\(inserted.count) graphemes)"
    }
}
