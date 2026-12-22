import Foundation

/// A tap on the suggestion bar, matched to what the bar showed when the thumb set out.
public struct YapSuggestionTap<Suggestion: Equatable & Sendable>: Equatable, Sendable {
    public var suggestion: Suggestion
    /// The word the suggestion was made for, as the caller numbered it. When it is not the word
    /// at the cursor now, the suggestion must not replace that word.
    public var wordRevision: Int
    /// The bar had changed under the thumb, and this is not what the slot shows now.
    public var wasHeldBack: Bool

    public init(suggestion: Suggestion, wordRevision: Int, wasHeldBack: Bool) {
        self.suggestion = suggestion
        self.wordRevision = wordRevision
        self.wasHeldBack = wasHeldBack
    }
}

/// Keeps the suggestion bar from changing under a thumb on its way down.
///
/// A thumb takes about a tenth of a second to land, and the bar may change in that time. What
/// was tapped is what was there when the thumb set out, so the last few states of the bar are
/// kept and a tap is looked up in them.
///
/// Every time is seconds since startup: `UITouch.timestamp` and `ProcessInfo.systemUptime`.
public struct YapSuggestionStabilityGate<Suggestion: Equatable & Sendable>: Sendable, YapRedactedDebugOutput {
    /// How long before touch-down the bar is taken from.
    public static var stabilizationWindow: TimeInterval { 0.10 }
    /// How many states of the bar are kept.
    public static var capacity: Int { 8 }
    /// Two clock readings a window apart may subtract to a hair less.
    private static var clockTolerance: TimeInterval { 1e-6 }

    private struct Snapshot: Sendable {
        var slots: [Suggestion?]
        var wordRevision: Int
        var uptime: TimeInterval
    }

    /// Oldest first.
    private var snapshots: [Snapshot] = []

    public init() {}

    public var count: Int { snapshots.count }

    /// The bar shows `slots` from `uptime` on. The same slots again are not a change, so fast
    /// typing that leaves the bar as it is does not push out what came before.
    public mutating func record(_ slots: [Suggestion?], wordRevision: Int = 0, at uptime: TimeInterval) {
        guard uptime.isFinite else { return }
        if let last = snapshots.last, last.slots == slots, last.wordRevision == wordRevision { return }
        let time = max(uptime, snapshots.last?.uptime ?? uptime)
        snapshots.append(Snapshot(slots: slots, wordRevision: wordRevision, uptime: time))
        if snapshots.count > Self.capacity { snapshots.removeFirst() }
    }

    /// What a tap that went down at `touchDownTimestamp` meant.
    ///
    /// A slot that was still empty when the thumb set out takes the first suggestion that
    /// filled it before the thumb landed: nothing was swapped. What came later never counts.
    ///
    /// - Returns: `nil` when the slot was empty until the thumb landed.
    public func resolveTap(slot: Int, touchDownTimestamp: TimeInterval) -> YapSuggestionTap<Suggestion>? {
        guard slot >= 0, touchDownTimestamp.isFinite, !snapshots.isEmpty else { return nil }
        let landed = touchDownTimestamp + Self.clockTolerance
        let setOut = landed - Self.stabilizationWindow
        // With nothing that old, the oldest state there is comes closest.
        let start = snapshots.lastIndex { $0.uptime <= setOut } ?? 0
        for snapshot in snapshots[start...] {
            if snapshot.uptime > landed { return nil }
            guard slot < snapshot.slots.count, let suggestion = snapshot.slots[slot] else { continue }
            let current = snapshots[snapshots.count - 1]
            let shown = slot < current.slots.count ? current.slots[slot] : nil
            return YapSuggestionTap(
                suggestion: suggestion, wordRevision: snapshot.wordRevision,
                wasHeldBack: shown != suggestion || current.wordRevision != snapshot.wordRevision
            )
        }
        return nil
    }

    /// Another field, or the bar went away.
    public mutating func reset() {
        snapshots.removeAll(keepingCapacity: true)
    }

    public var redactedSummary: String { "YapSuggestionStabilityGate(\(snapshots.count) snapshots)" }
}
