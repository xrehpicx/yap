import Foundation

// Why nothing was recorded for a while. A timeline that jumps from 2:10 to 2:22 looks like
// Yap missed something; "On a call · 12 min" says it did not. Times and reasons only.

/// A stretch of a meeting or of Ambient Listening in which nothing was taken in, and why.
public struct YapTimelineGapSpan: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var startDate: Date
    public var endDate: Date
    public var reason: YapRecordingPauseReason
    /// The meeting it interrupted; `nil` for Ambient Listening.
    public var sessionId: UUID?

    public init(
        id: UUID = UUID(),
        startDate: Date,
        endDate: Date,
        reason: YapRecordingPauseReason,
        sessionId: UUID? = nil
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = max(startDate, endDate)
        self.reason = reason
        self.sessionId = sessionId
    }

    public var duration: TimeInterval {
        max(0, endDate.timeIntervalSince(startDate))
    }

    /// "On a call · 12 min".
    public var label: String {
        "\(reason.gapTitle) · \(Self.durationLabel(duration))"
    }

    /// What VoiceOver says: "Not recorded. On a call, 12 min".
    public var accessibilityLabel: String {
        "Not recorded. \(reason.gapTitle), \(Self.durationLabel(duration))"
    }

    /// "45 sec", "12 min", "1 hr 5 min".
    public static func durationLabel(_ seconds: TimeInterval) -> String {
        let whole = Int(max(0, seconds.isFinite ? seconds : 0).rounded())
        if whole < 60 { return "\(whole) sec" }
        let minutes = Int((Double(whole) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) hr" : "\(minutes / 60) hr \(rest) min"
    }

    // MARK: Tidying

    /// Shorter gaps are not worth a line.
    public static let minimumDuration: TimeInterval = 15
    /// Two gaps for the same reason this close together are one: a call that dropped and
    /// was picked up again.
    public static let adjacencySlack: TimeInterval = 5

    /// The gaps a timeline shows, oldest first. Adjacent ones for the same reason are joined
    /// first, and only then are the short ones dropped, so that several short ones in a row
    /// still count for what they add up to.
    public static func coalesced(
        _ spans: [YapTimelineGapSpan],
        minimumDuration: TimeInterval = minimumDuration,
        adjacencySlack: TimeInterval = adjacencySlack
    ) -> [YapTimelineGapSpan] {
        var joined: [YapTimelineGapSpan] = []
        for span in spans.sorted(by: { $0.startDate < $1.startDate }) {
            if let last = joined.last, last.reason == span.reason, last.sessionId == span.sessionId,
               span.startDate.timeIntervalSince(last.endDate) <= adjacencySlack {
                joined[joined.count - 1].endDate = max(last.endDate, span.endDate)
            } else {
                joined.append(span)
            }
        }
        return joined.filter { $0.duration >= minimumDuration }
    }

    /// The gaps to keep once `gap` is over: those worth a line, and the short ones that
    /// ended just now. The next gap may carry on from one of those, and they may add up.
    static func kept(_ spans: [YapTimelineGapSpan], adding gap: YapTimelineGapSpan) -> [YapTimelineGapSpan] {
        coalesced(spans + [gap], minimumDuration: 0).filter {
            $0.duration >= minimumDuration || abs($0.endDate.timeIntervalSince(gap.endDate)) <= adjacencySlack
        }
    }
}

extension YapRecordingPauseReason {
    /// What a gap in the timeline says happened.
    public var gapTitle: String {
        switch self {
        case .user: return "Paused"
        case .dictation: return "Dictating"
        case .interruption: return "On a call"
        case .lidClosed: return "Lid closed"
        }
    }

    /// Which reason a gap is put down to when several begin to hold at once.
    fileprivate static let gapPrecedence: [YapRecordingPauseReason] = [.interruption, .lidClosed, .user, .dictation]
}

// MARK: - Recording Them

/// Turns what the capture is doing into gaps. It is told the whole state every time
/// something changes, and hands back a gap once that gap is over.
///
/// Several reasons can hold at once. A gap keeps the reason it began with for as long as
/// that one holds; if another still does after it, a new gap begins there. A call that is
/// followed by Pause reads "On a call", then "Paused", and never as one long call.
public struct YapTimelineGapRecorder: Equatable, Sendable {
    private struct Open: Equatable, Sendable {
        var startDate: Date
        /// The latest time at which it was known to hold.
        var lastSeen: Date
        var reason: YapRecordingPauseReason
        var sessionId: UUID?

        /// The gap, ending `now`, or when it was last seen if the clock has been set back
        /// since: what it was seen to last is certain. Set back to before it began, with
        /// nothing seen of it in between, it is left out.
        func closed(at now: Date) -> YapTimelineGapSpan? {
            let end = max(now, lastSeen)
            guard now >= startDate || end > startDate else { return nil }
            return YapTimelineGapSpan(startDate: startDate, endDate: end, reason: reason, sessionId: sessionId)
        }
    }

    private var open: Open?

    public init() {}

    /// Why nothing is being taken in right now.
    public var currentReason: YapRecordingPauseReason? {
        open?.reason
    }

    /// The timeline is being cleared. What has gone by of a gap that still holds goes with
    /// it: the gap begins again `now`, and ends as one that began here.
    public mutating func restart(at now: Date) {
        open?.startDate = now
        open?.lastSeen = now
    }

    /// - Parameters:
    ///   - isCapturing: a meeting or Ambient Listening is on, paused or not.
    ///   - sessionId: the meeting being recorded; `nil` for Ambient Listening.
    ///   - reasons: everything that keeps audio out right now.
    /// - Returns: the gap that ended with this change, however short it was. `nil` as well
    ///   when the clock was set back past its beginning and nobody can say how long it was.
    public mutating func update(
        isCapturing: Bool,
        sessionId: UUID?,
        reasons: Set<YapRecordingPauseReason>,
        at now: Date
    ) -> YapTimelineGapSpan? {
        let held = isCapturing ? reasons : []
        if let current = open, current.sessionId == sessionId, held.contains(current.reason) {
            open?.lastSeen = max(current.lastSeen, now)
            return nil
        }
        let closed = open?.closed(at: now)
        open = YapRecordingPauseReason.gapPrecedence.first(where: held.contains).map {
            Open(startDate: now, lastSeen: now, reason: $0, sessionId: sessionId)
        }
        return closed
    }
}
