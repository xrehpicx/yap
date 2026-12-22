import Foundation

/// Turns the distance of a drag into whole steps, for Tape's ribbon and Stretch's chip.
///
/// The step is a function of how far the finger is from where it began, so dragging back to
/// the start always comes back to zero. A finger resting on the edge between two steps does
/// not rattle: a step, once taken, is only given back `slack` before the edge it was taken at.
enum YapDragDetents {
    /// Further than any drag goes, and well inside what `Int` can hold.
    private static let limit = 10_000.0

    /// - Parameters:
    ///   - translation: points from where the drag began. One that is not finite moves nothing.
    ///   - step: points per detent.
    ///   - slack: the part of a step, from 0 to 1, the finger goes back before it is undone.
    ///   - current: the detent the drag is on.
    static func detent(translation: Double, step: Double, slack: Double, current: Int) -> Int {
        guard translation.isFinite, step.isFinite, step > 0 else { return current }
        let raw = min(max(translation / step, -limit), limit)
        let reached = Int(raw)
        let isGivingBack = abs(reached) < abs(current) && reached * current >= 0
        guard isGivingBack else { return reached }
        return Int(raw + (current > 0 ? slack : -slack))
    }
}

/// What turns one text before the cursor into another: so many deletes, then an insertion.
enum YapTailDiff {
    /// How many characters the two begin with in common.
    static func commonPrefixCount(_ first: String, _ second: String) -> Int {
        var count = 0
        for (one, other) in zip(first, second) {
            guard one == other else { break }
            count += 1
        }
        return count
    }

    /// The shortest edit at the end of `old` that makes it `new`.
    static func edit(from old: String, to new: String) -> (removed: String, inserted: String) {
        let shared = commonPrefixCount(old, new)
        return (String(old.dropFirst(shared)), String(new.dropFirst(shared)))
    }
}
