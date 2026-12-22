import Foundation

/// Says when a place in a capture's audio was said, whenever that audio gets looked at.
///
/// The microphone's audio waits for a timer, and at times for longer than the timer takes.
/// Counting back from the moment an utterance is cut puts it as much too late as its audio
/// has waited. So every stretch is noted here with the time it was said at, and an utterance
/// is found by where it lies among the samples.
///
/// Places are seconds into the capture's audio, times are of the clock of
/// `ProcessInfo.systemUptime`. Numbers only: no audio, and nothing that was said.
public struct YapCaptureTimeline: Equatable, Sendable {
    /// From here on the audio runs on without a break, until the next one of these.
    private struct Anchor: Equatable, Sendable {
        var position: TimeInterval
        var uptime: TimeInterval
        /// The microphone said so. Otherwise it is the latest it can have been, and what
        /// comes after it can still show that it was earlier.
        var isTimed: Bool

        func uptime(at other: TimeInterval) -> TimeInterval {
            uptime + (other - position)
        }
    }

    /// Audio that is this much later than what came before it lets on is not its
    /// continuation: the capture was paused, or some of it was lost. This much earlier, and
    /// the clock was set back.
    static let slack: TimeInterval = 0.05
    /// A microphone, Bluetooth included, hands audio over well within this time. A time
    /// stamp from longer ago than that says something else.
    static let maximumDelay: TimeInterval = 2
    /// Breaks to remember. An utterance never spans a pause, so it takes only a few.
    static let limit = 32

    private var anchors: [Anchor] = []
    /// Where the audio noted last begins.
    private var newestPosition: TimeInterval?

    public init() {}

    /// A capture begins: its audio is counted from zero again.
    public mutating func reset() {
        anchors.removeAll()
        newestPosition = nil
    }

    /// Audio is taken in. Ignored when it cannot be placed: a position or a `latest` that is
    /// not a finite number, or a position before one that was noted already.
    ///
    /// - Parameters:
    ///   - position: where its first sample goes.
    ///   - uptime: when the microphone says that sample was said; `nil` if it did not say.
    ///   - latest: the latest it can have been said: audio takes as long to say as it lasts,
    ///     and was all said by the time it arrived.
    public mutating func note(at position: TimeInterval, saidAt uptime: TimeInterval?, noLaterThan latest: TimeInterval) {
        guard position.isFinite, latest.isFinite else { return }
        let before = newestPosition ?? position
        guard position >= before else { return }
        newestPosition = position

        var noted = Anchor(position: position, uptime: latest, isTimed: false)
        if let uptime, uptime.isFinite, uptime <= latest, latest - uptime <= Self.maximumDelay {
            noted = Anchor(position: position, uptime: uptime, isTimed: true)
        }
        if let last = anchors.last {
            let early = last.uptime(at: position) - noted.uptime
            if abs(early) <= Self.slack {
                // Its continuation.
                if !last.isTimed {
                    anchors[anchors.count - 1].uptime -= max(0, early)
                    anchors[anchors.count - 1].isTimed = noted.isTimed
                }
                return
            }
            // Earlier than it could be, it is what came before it that was put too late: that
            // had waited on its way here. Not when the microphone gave the time of that, nor
            // when this is from longer before it than audio waits: then the clock was set
            // back, which says nothing about what came before. That keeps its time. So it does
            // when the earlier time would be too large a number to be one.
            let moved = last.uptime - early
            if early > 0, moved.isFinite, !last.isTimed,
               last.uptime(at: before) - noted.uptime <= Self.maximumDelay {
                anchors[anchors.count - 1].uptime = moved
                anchors[anchors.count - 1].isTimed = noted.isTimed
                return
            }
        }
        // Nothing lies between two notes of the same place: the later one counts.
        if anchors.last?.position == position {
            anchors.removeLast()
        }
        anchors.append(noted)
        if anchors.count > Self.limit {
            anchors.removeFirst(anchors.count - Self.limit)
        }
    }

    /// When the sample at `position` was said, always a finite number. `nil` before any audio
    /// has been noted, and for a position that is not a finite number.
    public func uptime(at position: TimeInterval) -> TimeInterval? {
        guard position.isFinite else { return nil }
        // Half a sample of slack: a place that was worked out twice is the same place.
        let anchor = anchors.last { $0.position <= position + 0.000_03 } ?? anchors.first
        guard let uptime = anchor?.uptime(at: position), uptime.isFinite else { return nil }
        return uptime
    }
}
