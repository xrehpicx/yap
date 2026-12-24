import Foundation

/// When something said at a second of a meeting was really said.
///
/// A meeting's own clock stands still while it is paused and while the Mac sleeps, so counting back
/// from now puts everything before a pause too late by the length of it: "the last 5 minutes" of a
/// meeting that was paused for ten reached fifteen minutes back.
struct MeetingSessionClock: Equatable, Sendable {
    private struct Anchor: Equatable, Sendable {
        var seconds: Double
        var date: Date
    }

    /// From each on, the two clocks go at the same pace. Oldest first, never empty.
    private var anchors: [Anchor]
    /// The last second of the meeting that was looked at.
    private var lastSeconds: Double
    /// Less than this apart, it is only how the two are read one after the other.
    private static let tolerance = 1.0

    init(baseSeconds: Double = 0, startedAt: Date) {
        anchors = [Anchor(seconds: baseSeconds, date: startedAt)]
        lastSeconds = baseSeconds
    }

    /// A finished meeting, by the pauses that were written down.
    init(startedAt: Date, pauses: [MeetingPauseEvent]) {
        self.init(startedAt: startedAt)
        for pause in pauses.sorted(by: { $0.pausedAtSessionSeconds < $1.pausedAtSessionSeconds }) {
            guard let seconds = pause.resumedAtSessionSeconds, let date = QuickRecapCollector.parseISO8601(pause.resumedAt) else { continue }
            note(seconds: pause.pausedAtSessionSeconds, at: self.date(atSeconds: pause.pausedAtSessionSeconds))
            // In a room the clock runs on through a pause: then the two still agree.
            guard date.timeIntervalSince(self.date(atSeconds: seconds)) > Self.tolerance else { continue }
            anchors.append(Anchor(seconds: seconds, date: date))
        }
    }

    /// A recording that had come to `seconds` when it ended, counted back from there.
    init(endedAt: Date, seconds: Double, pauses: [MeetingPauseEvent] = []) {
        // How far the wall clock is ahead of the meeting's.
        var offset = endedAt.timeIntervalSince1970 - seconds
        var found: [Anchor] = []
        for pause in pauses.sorted(by: { $0.pausedAtSessionSeconds > $1.pausedAtSessionSeconds }) {
            guard let from = QuickRecapCollector.parseISO8601(pause.pausedAt), let to = QuickRecapCollector.parseISO8601(pause.resumedAt),
                  let resumed = pause.resumedAtSessionSeconds else { continue }
            let length = to.timeIntervalSince(from) - (resumed - pause.pausedAtSessionSeconds)
            guard length > Self.tolerance else { continue }
            found.insert(Anchor(seconds: resumed, date: Date(timeIntervalSince1970: resumed + offset)), at: 0)
            offset -= length
        }
        anchors = [Anchor(seconds: 0, date: Date(timeIntervalSince1970: offset))] + found
        lastSeconds = seconds
    }

    /// The saved part of a meeting that is recorded again.
    init?(saved document: MeetingTranscriptDocument) {
        let seconds = max(document.metrics.durationSeconds, document.segments.map(\.end).max() ?? 0)
        guard let ended = QuickRecapCollector.parseISO8601(document.endedAt)
            ?? QuickRecapCollector.parseISO8601(document.createdAt)?.addingTimeInterval(seconds) else { return nil }
        self.init(endedAt: ended, seconds: seconds, pauses: document.pauseEvents)
    }

    /// The meeting is at `seconds` now. Told once a second, and at a pause and after it. While it
    /// stands still nothing changes; once it goes on, what comes next is later by as long.
    mutating func note(seconds: Double, at now: Date) {
        guard seconds > lastSeconds + 0.001 else { return }
        if now.timeIntervalSince(date(atSeconds: seconds)) > Self.tolerance {
            anchors.append(Anchor(seconds: lastSeconds, date: now.addingTimeInterval(lastSeconds - seconds)))
        }
        lastSeconds = seconds
    }

    func date(atSeconds seconds: Double) -> Date {
        let anchor = anchors.last { $0.seconds <= seconds } ?? anchors[0]
        return anchor.date.addingTimeInterval(seconds - anchor.seconds)
    }

    /// The end of something that began at `start`: before a pause that began right then, not after it.
    func date(atEnd end: Double, startedAt start: Double) -> Date {
        let anchor = anchors.last { $0.seconds < end } ?? anchors[0]
        return max(date(atSeconds: start), anchor.date.addingTimeInterval(end - anchor.seconds))
    }
}
