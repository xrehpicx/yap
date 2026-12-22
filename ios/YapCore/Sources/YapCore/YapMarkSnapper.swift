import Foundation

// Where a mark lands. People press Mark once they have heard the thing worth keeping, so
// the place they mean is where that thought began, not where their thumb came down. Plain
// arithmetic on when utterances started and ended: no audio, and nothing that was said.

/// One stretch of speech, in seconds into the session that is being marked.
public struct YapUtteranceWindow: Equatable, Sendable {
    public var startSeconds: Double
    /// `nil` while it is still being said.
    public var endSeconds: Double?
    /// When it began, on the wall.
    public var startedAt: Date?

    public init(startSeconds: Double, endSeconds: Double? = nil, startedAt: Date? = nil) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.startedAt = startedAt
    }
}

/// Where a mark goes, next to where it was made.
public struct YapSnappedMark: Equatable, Sendable {
    /// Where the thought starts, or the tap itself when nothing had been said just before it.
    public var offsetSeconds: Double
    /// Where the session was when Mark was pressed.
    public var rawTapOffsetSeconds: Double
    /// When the thought began, on the wall. `nil` when the mark stayed at the tap.
    public var startedAt: Date?

    public init(offsetSeconds: Double, rawTapOffsetSeconds: Double, startedAt: Date? = nil) {
        self.offsetSeconds = offsetSeconds
        self.rawTapOffsetSeconds = rawTapOffsetSeconds
        self.startedAt = startedAt
    }
}

public enum YapMarkSnapper {
    /// How long after somebody stopped talking a mark is still about what they said.
    public static let defaultLookbackSeconds = 10.0

    /// Moves a mark back to the start of the utterance being said when it was made. When
    /// nobody was talking it goes to the start of the last one, if that ended no more than
    /// `maxLookbackSeconds` before the tap. Otherwise it stays where it was made.
    ///
    /// An utterance in flight is followed to its start however long it has run: Yap cuts
    /// one after 18 seconds at the latest (`YapUtteranceSegmenterConfig.maxUtterance`).
    ///
    /// - Parameter sessionDurationSeconds: how long the session is, where that is known.
    ///   Neither the mark nor the tap is put past its end. While a session is running, the
    ///   tap is its end, and there is nothing to pass.
    public static func snap(
        tapOffsetSeconds: Double,
        utteranceWindows: [YapUtteranceWindow],
        maxLookbackSeconds: Double = defaultLookbackSeconds,
        sessionDurationSeconds: Double? = nil
    ) -> YapSnappedMark {
        // A length that is not a number says nothing about where the session ends.
        let end = sessionDurationSeconds.flatMap { $0.isFinite ? max(0, $0) : nil } ?? .greatestFiniteMagnitude
        func inSession(_ seconds: Double) -> Double { min(max(0, seconds), end) }
        let tap = tapOffsetSeconds.isFinite ? max(0, tapOffsetSeconds) : 0
        let begun = utteranceWindows.filter { $0.startSeconds.isFinite && $0.startSeconds <= tap }
        let inFlight = begun
            .filter { ($0.endSeconds ?? .infinity) >= tap }
            .max { $0.startSeconds < $1.startSeconds }
        let recent = begun
            .filter { window in window.endSeconds.map { tap - $0 <= maxLookbackSeconds } ?? false }
            .max { ($0.endSeconds ?? 0) < ($1.endSeconds ?? 0) }
        guard let thought = inFlight ?? recent else {
            return YapSnappedMark(offsetSeconds: inSession(tap), rawTapOffsetSeconds: inSession(tap))
        }
        return YapSnappedMark(
            offsetSeconds: inSession(thought.startSeconds),
            rawTapOffsetSeconds: inSession(tap),
            startedAt: thought.startedAt
        )
    }

    /// The utterances of a meeting on that meeting's own clock, which stands still while it
    /// is paused. They are counted back from the tap in recorded audio, so a pause between
    /// an utterance and the tap takes nothing away from where the utterance is.
    public static func windows(
        _ utterances: [YapRecentUtterance],
        inMeeting id: UUID,
        tapOffsetSeconds tap: Double
    ) -> [YapUtteranceWindow] {
        utterances.filter { $0.meetingId == id }.map {
            YapUtteranceWindow(
                startSeconds: tap - $0.recordedSecondsSinceStart,
                endSeconds: $0.recordedSecondsSinceEnd.map { tap - $0 },
                startedAt: $0.startedAt
            )
        }
    }

    /// The utterances of an Ambient session, whose offsets count time on the wall. What was
    /// said before the session began is not in it.
    public static func windows(
        _ utterances: [YapRecentUtterance],
        inAmbientSince start: Date
    ) -> [YapUtteranceWindow] {
        utterances.filter { $0.meetingId == nil && $0.startedAt >= start }.map {
            YapUtteranceWindow(
                startSeconds: $0.startedAt.timeIntervalSince(start),
                endSeconds: $0.endedAt.map { $0.timeIntervalSince(start) },
                startedAt: $0.startedAt
            )
        }
    }
}

// MARK: - What Was Just Said

/// When one of the latest utterances was said, seen from now. Times only.
public struct YapRecentUtterance: Equatable, Sendable {
    /// The meeting it was said in; `nil` for Ambient Listening.
    public var meetingId: UUID?
    public var startedAt: Date
    /// `nil` while it is still being said.
    public var endedAt: Date?
    /// Audio taken in since it began. Time spent paused is not in it.
    public var recordedSecondsSinceStart: Double
    /// Audio taken in since it ended; `nil` while it is still being said.
    public var recordedSecondsSinceEnd: Double?

    public init(
        meetingId: UUID?,
        startedAt: Date,
        endedAt: Date? = nil,
        recordedSecondsSinceStart: Double,
        recordedSecondsSinceEnd: Double? = nil
    ) {
        self.meetingId = meetingId
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.recordedSecondsSinceStart = recordedSecondsSinceStart
        self.recordedSecondsSinceEnd = recordedSecondsSinceEnd
    }
}

/// Remembers when the last few utterances of a capture were said, so that a mark can find
/// the start of the one it is about before it has been transcribed.
public struct YapUtteranceTrail: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        var meetingId: UUID?
        /// Seconds into the capture's audio.
        var streamStart: Double
        var streamEnd: Double
        var startedAt: Date
    }

    /// More than fit in the time a mark looks back.
    static let limit = 8

    private var entries: [Entry] = []

    public init() {}

    /// A capture begins: its audio is counted from zero again.
    public mutating func reset() {
        entries.removeAll()
    }

    /// An utterance is over. `startedAt` is the time its turn will carry.
    public mutating func note(_ utterance: YapUtterance, meetingId: UUID?, startedAt: Date) {
        entries.append(Entry(
            meetingId: meetingId,
            streamStart: utterance.startOffset,
            streamEnd: utterance.startOffset + utterance.duration,
            startedAt: startedAt
        ))
        if entries.count > Self.limit {
            entries.removeFirst(entries.count - Self.limit)
        }
    }

    /// The latest utterances, oldest first, with the one still being said at the end.
    ///
    /// - Parameter currentStartedAt: when that one began, if it is known. Counted back from
    ///   `now` otherwise.
    public func recent(
        at now: Date,
        in core: YapAmbientCaptureCore,
        currentStartedAt: Date? = nil
    ) -> [YapRecentUtterance] {
        let streamTime = core.streamTime
        var recent = entries.map { entry in
            YapRecentUtterance(
                meetingId: entry.meetingId,
                startedAt: entry.startedAt,
                endedAt: entry.startedAt.addingTimeInterval(entry.streamEnd - entry.streamStart),
                recordedSecondsSinceStart: max(0, streamTime - entry.streamStart),
                recordedSecondsSinceEnd: max(0, streamTime - entry.streamEnd)
            )
        }
        if let start = core.currentUtteranceStart {
            // A pause ends an utterance, so one in flight has run without a break until now.
            let running = max(0, streamTime - start)
            recent.append(YapRecentUtterance(
                meetingId: core.meetingId,
                startedAt: currentStartedAt ?? now.addingTimeInterval(-running),
                recordedSecondsSinceStart: running
            ))
        }
        return recent
    }
}
