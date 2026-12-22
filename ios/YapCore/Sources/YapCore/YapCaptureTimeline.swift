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

        func uptime(at other: TimeInterval) -> TimeInterval {
            uptime + other - position
        }
    }

    /// Audio that is this much later than what came before it lets on is not its
    /// continuation: the capture was paused, or some of it was lost.
    static let slack: TimeInterval = 0.05
    /// A microphone, Bluetooth included, hands audio over well within this time. A time
    /// stamp from longer ago than that says something else.
    static let maximumDelay: TimeInterval = 2
    /// Breaks to remember. An utterance never spans a pause, so it takes only a few.
    static let limit = 32

    private var anchors: [Anchor] = []

    public init() {}

    /// A capture begins: its audio is counted from zero again.
    public mutating func reset() {
        anchors.removeAll()
    }

    /// Audio is taken in.
    ///
    /// - Parameters:
    ///   - position: where its first sample goes.
    ///   - uptime: when the microphone says that sample was said; `nil` if it did not say.
    ///   - latest: the latest it can have been said: audio takes as long to say as it lasts,
    ///     and was all said by the time it arrived.
    public mutating func note(at position: TimeInterval, saidAt uptime: TimeInterval?, noLaterThan latest: TimeInterval) {
        var said = latest
        if let uptime, uptime <= latest, latest - uptime <= Self.maximumDelay {
            said = uptime
        }
        if let last = anchors.last, said <= last.uptime(at: position) + Self.slack {
            // Its continuation. Earlier than it could be, it is what came before it that was
            // put too late: that had waited on its way here.
            let early = last.uptime(at: position) - said
            if early > 0 {
                anchors[anchors.count - 1].uptime -= early
            }
            return
        }
        anchors.append(Anchor(position: position, uptime: said))
        if anchors.count > Self.limit {
            anchors.removeFirst(anchors.count - Self.limit)
        }
    }

    /// When the sample at `position` was said. `nil` before any audio has been noted.
    public func uptime(at position: TimeInterval) -> TimeInterval? {
        // Half a sample of slack: a place that was worked out twice is the same place.
        let anchor = anchors.last { $0.position <= position + 0.000_03 } ?? anchors.first
        return anchor?.uptime(at: position)
    }
}
