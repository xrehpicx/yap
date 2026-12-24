import Foundation

/// What this iPhone heard and is not to keep, because somebody nearby was in Ghost Mode. For the
/// words that are only made out later, and for the ones that have been written down already.
///
/// By when it began being said, and nothing else. A sentence from before the cutoff stays whole,
/// also when it goes on past it: nothing older than the cutoff is ever touched. Who a turn is
/// said to be from is not looked at, and may be wrong. In memory only: that there was a window is
/// not to be found anywhere afterwards.
public struct YapGhostQuarantine: Equatable, Sendable {
    private struct Window: Equatable, Sendable {
        var cutoff: Date
        /// Nothing is taken in from here until the window closes, so whatever began later was
        /// said after it.
        var openedAt: Date
    }

    private static let limit = 32
    private var windows: [Window] = []

    public init() {}

    public mutating func open(from cutoff: Date, at now: Date) {
        windows.append(Window(cutoff: cutoff, openedAt: now))
        windows.removeFirst(max(0, windows.count - Self.limit))
    }

    /// Whether what began being said at `date` is not to be kept.
    public func contains(_ date: Date) -> Bool {
        windows.contains { date >= $0.cutoff && date < $0.openedAt }
    }

    /// The turns that go: heard on this iPhone, from `cutoff` on.
    public static func taken(from turns: [YapTranscriptTurn], since cutoff: Date) -> [YapTranscriptTurn] {
        turns.filter { $0.origin == nil && $0.timestamp >= cutoff }
    }
}
