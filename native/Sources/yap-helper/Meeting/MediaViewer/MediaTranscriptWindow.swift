import Foundation

// MARK: - What was said around a photo or a clip

/// One line of a transcript as the viewer's side rail shows it.
struct MediaTranscriptLine: Identifiable, Equatable, Sendable {
    let id: String
    let speaker: String
    let text: String
    /// Seconds on the session's own clock.
    let start: Double
    let end: Double
    var words: [MeetingWord] = []
}

/// The lines spoken around one photo or clip, and where it sits among them.
struct MediaTranscriptContext: Equatable, Sendable {
    let sessionId: String
    let isAmbient: Bool
    let lines: [MediaTranscriptLine]
    /// When the photo was taken, or the clip began, on the session's clock.
    let captureTime: Double
    let closestID: String?
    /// The session's audio starts at this time on its clock (`AmbientMomentClock`).
    var audioOrigin: Double = 0

    /// Where a line is in the session's kept audio, or nil when that part was not kept.
    func audioTime(_ line: MediaTranscriptLine) -> Double? {
        let time = line.start - audioOrigin
        return time < -0.05 ? nil : max(0, time)
    }
}

enum MediaTranscriptWindow {
    /// Seconds either side of a photo.
    static let radius: Double = 30

    /// The lines of `doc` that touch the `radius` seconds either side of `time`, or of a clip of
    /// `duration` that began then. A muted neighbour's placeholder says nothing and is left out.
    static func lines(
        in doc: MeetingTranscriptDocument, around time: Double, duration: Double = 0, radius: Double = radius
    ) -> [MediaTranscriptLine] {
        let from = time - radius, to = time + max(0, duration) + radius
        return doc.segments
            .filter { $0.end >= from && $0.start <= to && !$0.isPeerMuted }
            .sorted { $0.start != $1.start ? $0.start < $1.start : $0.id < $1.id }
            .compactMap { segment in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return MediaTranscriptLine(
                    id: segment.id, speaker: doc.resolvedLabel(for: segment.speakerId), text: text,
                    start: segment.start, end: segment.end, words: segment.words)
            }
    }

    /// The line being spoken at `time`, else the one nearest to it.
    static func closest(in lines: [MediaTranscriptLine], to time: Double) -> String? {
        func distance(_ line: MediaTranscriptLine) -> Double {
            if line.start <= time, time <= line.end { return 0 }
            return min(abs(line.start - time), abs(line.end - time))
        }
        // Of two that overlap, the one that began last is the one being said.
        return lines.min {
            let a = distance($0), b = distance($1)
            return a != b ? a < b : $0.start > $1.start
        }?.id
    }

    /// The line being spoken at `time`. Nil in a pause.
    static func active(in lines: [MediaTranscriptLine], at time: Double) -> String? {
        lines.last { $0.start <= time && time < max($0.end, $0.start + 0.2) }?.id
    }

    /// The word of `line` being spoken at `time`.
    static func activeWord(in line: MediaTranscriptLine, at time: Double) -> Int? {
        line.words.lastIndex { $0.start <= time && time < max($0.end, $0.start + 0.05) }
    }

    /// Where each phrase begins along a clip, `0...1`. Phrases outside the clip have no marker.
    static func markers(
        _ lines: [MediaTranscriptLine], clipStart: Double, duration: Double
    ) -> [(id: String, fraction: Double)] {
        guard duration > 0 else { return [] }
        return lines.compactMap { line in
            guard line.end > clipStart, line.start < clipStart + duration else { return nil }
            return (line.id, min(1, max(0, (line.start - clipStart) / duration)))
        }
    }

    /// Seconds on a meeting's clock at `date`, for a meeting that began at `start`. The clock
    /// stands still while a meeting is paused, so time is counted from the last mark before `date`.
    static func sessionSeconds(at date: Date, start: Date, pauses: [MeetingPauseEvent]) -> Double {
        var anchor = (wall: start, session: 0.0)
        var limit = Double.infinity
        for pause in pauses.sorted(by: { $0.pausedAtSessionSeconds < $1.pausedAtSessionSeconds }) {
            guard let paused = QuickRecapCollector.parseISO8601(pause.pausedAt), paused <= date else { continue }
            let session = pause.pausedAtSessionSeconds
            anchor = (paused, session)
            limit = pause.resumedAtSessionSeconds ?? session
            guard let resumed = pause.resumedAt.flatMap(QuickRecapCollector.parseISO8601), resumed <= date else { continue }
            anchor = (resumed, pause.resumedAtSessionSeconds ?? session)
            limit = .infinity
        }
        return max(0, min(limit, anchor.session + date.timeIntervalSince(anchor.wall)))
    }

    /// The sessions that may hold what was said, best first: the one it was kept with, then a
    /// meeting being recorded at that time, then the Ambient moment that holds the time. So a
    /// silent clip filmed during a meeting borrows the meeting's words by the clock.
    ///
    /// A sealed session is left out unless it is the one unlocked right now, and so is all of
    /// Ambient while its vault is on.
    static func sessions(
        for item: MediaViewerItem, in records: [MeetingSessionRecord], ambientVaultLocked: Bool,
        unlockedSessionId: String?
    ) -> [MeetingSessionRecord] {
        func allowed(_ record: MeetingSessionRecord) -> Bool {
            if record.id == unlockedSessionId { return true }
            return !record.isEncrypted && !(record.isAmbient && ambientVaultLocked)
        }
        var found: [MeetingSessionRecord] = []
        func add(_ record: MeetingSessionRecord?) {
            guard let record, allowed(record), !found.contains(where: { $0.id == record.id }) else { return }
            found.append(record)
        }
        for id in [item.meetingId, item.ambientSessionId].compactMap({ $0 }) {
            add(records.first { PhoneSyncText.sameID($0.id, id) })
        }
        let taken = item.capturedAt
        records.filter { !$0.isAmbient && AmbientTimelineStore.meetingSpan(of: $0).contains(taken) }
            .sorted { $0.createdAt > $1.createdAt }
            .forEach(add)
        if item.ambientSessionId == nil {
            let moments = AmbientTimelineStore.moments(from: records)
            add(AmbientTimelineStore.owner(capturedAt: taken, sessionId: nil, in: moments)?.record)
        }
        return found
    }

    /// The words of `doc` around `item`, or nil when nothing was said nearby.
    static func context(
        for item: MediaViewerItem, record: MeetingSessionRecord, doc: MeetingTranscriptDocument, duration: Double = 0
    ) -> MediaTranscriptContext? {
        let time: Double
        var origin = 0.0
        if record.isAmbient {
            let start = AmbientTimelineStore.span(of: record).lowerBound
            let clock = AmbientMomentClock(doc: doc, fallbackDuration: record.durationSeconds)
            time = clock.base + max(0, item.capturedAt.timeIntervalSince(start))
            origin = clock.base + clock.audioOffset
        } else if let seconds = item.meetingSeconds, let id = item.meetingId, PhoneSyncText.sameID(id, record.id) {
            time = seconds
        } else {
            let start = AmbientTimelineStore.meetingSpan(of: record).lowerBound
            time = sessionSeconds(at: item.capturedAt, start: start, pauses: doc.pauseEvents)
        }
        let lines = lines(in: doc, around: time, duration: duration)
        guard !lines.isEmpty else { return nil }
        return MediaTranscriptContext(
            sessionId: record.id, isAmbient: record.isAmbient, lines: lines, captureTime: time,
            closestID: closest(in: lines, to: time), audioOrigin: origin)
    }

    /// Reads the first of `records` with anything to say near `item`. Off the main thread. A
    /// sealed session is never read from disk: only `unlocked`, already open in memory, is used.
    static func load(
        for item: MediaViewerItem, from records: [MeetingSessionRecord], duration: Double = 0,
        unlocked: MeetingTranscriptDocument? = nil
    ) -> MediaTranscriptContext? {
        for record in records {
            if Task.isCancelled { return nil }
            let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
            let doc: MeetingTranscriptDocument?
            if let unlocked, unlocked.id == record.id {
                doc = unlocked
            } else {
                doc = AmbientVault.isSessionEncrypted(in: directory) ? nil : MeetingStore.loadTranscript(in: directory)
            }
            if let doc, let context = context(for: item, record: record, doc: doc, duration: duration) { return context }
        }
        return nil
    }
}
