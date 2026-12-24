import Foundation

/// What this iPhone heard and is not to keep, because somebody nearby was in Ghost Mode. For the
/// words that are only made out later, and for the ones that have been written down already.
///
/// By when it was said, and nothing else. A sentence that goes on past the cutoff is kept up to
/// there: nothing older than the cutoff is ever touched. Who a turn is said to be from is not
/// looked at, and may be wrong. In memory only: that there was a window is not to be found
/// anywhere afterwards.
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

    /// What may be read of `utterance`: up to the cutoff when it goes on past one, all of it when
    /// it does not, and nil when no speech is left.
    public func kept(of utterance: YapUtterance, startedAt: Date) -> YapUtterance? {
        guard !contains(startedAt) else { return nil }
        // One that was cut already ends at the cutoff, give or take a sample.
        let end = startedAt.addingTimeInterval(utterance.duration - 0.001)
        guard let cutoff = windows.map(\.cutoff).filter({ $0 > startedAt && $0 < end }).min() else { return utterance }
        return utterance.cut(after: cutoff.timeIntervalSince(startedAt))
    }

    /// The turns that go: heard on this iPhone, from `cutoff` on. A turn is saved with the second it
    /// began in and no more: the ones that began in the second of the cutoff are told by the capture,
    /// which knows it exactly.
    public static func taken(from turns: [YapTranscriptTurn], since cutoff: Date) -> [YapTranscriptTurn] {
        turns.filter { $0.origin == nil && $0.timestamp >= cutoff }
    }

    /// How old a turn has to be, from when it began, before no window can reach into any of it: the
    /// longest there is, and the second it is saved in. A sync goes back a minute, so this is less.
    public static let settleTime = YapGhostWindowEngine.reach + YapUtteranceSegmenterConfig().maxUtterance + 2

    /// How long to wait until the first of these turns may be sent, or nil when there are none.
    public static func wait(for unsettled: [YapTranscriptTurn], settleTime: TimeInterval, at now: Date) -> TimeInterval? {
        unsettled.map(\.timestamp).min().map { oldest in
            // One from the future: the clock was set back.
            min(settleTime + 1, max(1, oldest.addingTimeInterval(settleTime).timeIntervalSince(now) + 0.1))
        }
    }
}
