import Foundation

// MARK: - Ambient Timeline: persisted room cues, day grouping, quiet gaps, promote / forget

/// A lightweight room-awareness cue (door knock, alarm, phone ring, name call) pinned to the
/// Ambient Timeline rail. Stored locally in `Paths.support/ambient/cues.json`.
struct AmbientTimelineCue: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let symbol: String
    let title: String
    let detail: String
    let at: Date
    /// Ambient session that was open when the cue was heard, if one had materialized.
    let sessionId: String?
    let confidence: Double?

    var isNameCall: Bool { kind == AmbientAlertEvent.Kind.nameCall.rawValue }
}

/// One spoken ambient moment on the timeline.
struct AmbientTimelineMoment: Identifiable, Equatable, Sendable {
    let record: MeetingSessionRecord
    let start: Date
    let end: Date
    let openLoops: [AmbientOpenLoop]

    var id: String { record.id }
    var durationSeconds: Double { max(0, end.timeIntervalSince(start)) }
}

/// A collapsed stretch of silence between two timeline items.
struct AmbientQuietGap: Identifiable, Equatable, Sendable {
    let start: Date
    let end: Date

    var id: String { "quiet-\(Int(start.timeIntervalSince1970))-\(Int(end.timeIntervalSince1970))" }
    var durationSeconds: Double { end.timeIntervalSince(start) }
}

enum AmbientTimelineItem: Identifiable, Equatable, Sendable {
    case moment(AmbientTimelineMoment)
    case cue(AmbientTimelineCue)
    case quiet(AmbientQuietGap)

    var id: String {
        switch self {
        case .moment(let m): return "m-\(m.id)"
        case .cue(let c): return "c-\(c.id)"
        case .quiet(let q): return q.id
        }
    }

    /// Newest-first ordering key. A quiet gap sorts at its midpoint so it always sits between
    /// the two items it separates, even when it shares an edge timestamp with a cue.
    var sortKey: Date {
        if case .quiet(let q) = self {
            return q.start.addingTimeInterval(q.durationSeconds / 2)
        }
        return start
    }

    /// Start of the item.
    var start: Date {
        switch self {
        case .moment(let m): return m.start
        case .cue(let c): return c.at
        case .quiet(let q): return q.start
        }
    }

    var end: Date {
        switch self {
        case .moment(let m): return m.end
        case .cue(let c): return c.at
        case .quiet(let q): return q.end
        }
    }
}

struct AmbientDayStats: Equatable, Sendable {
    var moments: Int = 0
    var speechSeconds: Double = 0
    var quietSeconds: Double = 0
    var cues: Int = 0
    var openLoops: Int = 0
}

enum AmbientTimelineStore {
    static let quietGapThreshold: TimeInterval = 5 * 60
    static let cueRetentionDays = 30
    static let maxCues = 600

    static var cuesURL: URL {
        Paths.support
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("cues.json")
    }

    // MARK: Cue persistence

    static func loadCues(from url: URL = cuesURL) -> [AmbientTimelineCue] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([AmbientTimelineCue].self, from: data)) ?? []
    }

    static func saveCues(_ cues: [AmbientTimelineCue], to url: URL = cuesURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(cues) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Appends a cue (newest first), dropping cues older than the retention window.
    @discardableResult
    static func recordCue(
        _ event: AmbientAlertEvent,
        sessionId: String?,
        now: Date = Date(),
        in url: URL = cuesURL
    ) -> [AmbientTimelineCue] {
        var cues = loadCues(from: url)
        // Whole seconds so the ISO-8601 file round-trips exactly.
        let at = Date(timeIntervalSince1970: event.at.timeIntervalSince1970.rounded(.down))
        let cue = AmbientTimelineCue(
            id: "\(Int(event.at.timeIntervalSince1970 * 1000))-\(event.kind.rawValue)-\(UUID().uuidString.prefix(6))",
            kind: event.kind.rawValue,
            symbol: event.symbol,
            title: event.title,
            detail: event.detail,
            at: at,
            sessionId: sessionId,
            confidence: event.confidence
        )
        cues.insert(cue, at: 0)
        let cutoff = now.addingTimeInterval(-Double(cueRetentionDays) * 86_400)
        cues.removeAll { $0.at < cutoff }
        if cues.count > maxCues { cues = Array(cues.prefix(maxCues)) }
        saveCues(cues, to: url)
        return cues
    }

    /// Privacy scrub: removes cues tied to forgotten sessions, heard at/after `since`, or inside `span`.
    @discardableResult
    static func pruneCues(
        sessionIds: Set<String> = [],
        since cutoff: Date? = nil,
        within span: ClosedRange<Date>? = nil,
        in url: URL = cuesURL
    ) -> [AmbientTimelineCue] {
        var cues = loadCues(from: url)
        let before = cues.count
        cues.removeAll { cue in
            if let sid = cue.sessionId, sessionIds.contains(sid) { return true }
            if let cutoff, cue.at >= cutoff { return true }
            if let span, span.contains(cue.at) { return true }
            return false
        }
        if cues.count != before { saveCues(cues, to: url) }
        return cues
    }

    // MARK: Moments

    /// Wall-clock span of an ambient session (created → last commit).
    static func span(of record: MeetingSessionRecord) -> ClosedRange<Date> {
        let iso = ISO8601DateFormatter()
        let start = iso.date(from: record.createdAt) ?? Date.distantPast
        var end = record.endedAt.flatMap { iso.date(from: $0) } ?? start
        if end < start { end = start }
        // Older ambient records may lack `endedAt`; fall back to a bounded duration.
        if end == start, record.durationSeconds > 0 {
            end = start.addingTimeInterval(min(record.durationSeconds, 30 * 60))
        }
        return start...end
    }

    static func moments(
        from sessions: [MeetingSessionRecord],
        loops: [AmbientOpenLoop] = []
    ) -> [AmbientTimelineMoment] {
        let loopsBySession = Dictionary(grouping: loops.filter { !$0.completed }, by: \.sessionId)
        return sessions
            .filter { $0.isAmbient && $0.status != .recording }
            .map { rec in
                let s = span(of: rec)
                return AmbientTimelineMoment(
                    record: rec,
                    start: s.lowerBound,
                    end: s.upperBound,
                    openLoops: loopsBySession[rec.id] ?? []
                )
            }
    }

    /// Start-of-day dates that have at least one moment or cue, newest first.
    static func activeDays(
        moments: [AmbientTimelineMoment],
        cues: [AmbientTimelineCue],
        calendar: Calendar = .current
    ) -> [Date] {
        var days = Set<Date>()
        for m in moments { days.insert(calendar.startOfDay(for: m.start)) }
        for c in cues { days.insert(calendar.startOfDay(for: c.at)) }
        return days.sorted(by: >)
    }

    /// Quiet gaps (>= threshold) between adjacent items, computed on an ascending sweep.
    static func quietGaps(
        between items: [AmbientTimelineItem],
        threshold: TimeInterval = quietGapThreshold
    ) -> [AmbientQuietGap] {
        let sorted = items.filter {
            if case .quiet = $0 { return false }
            return true
        }.sorted { $0.start < $1.start }
        guard sorted.count >= 2 else { return [] }
        var gaps: [AmbientQuietGap] = []
        var cursor = sorted[0].end
        for item in sorted.dropFirst() {
            if item.start.timeIntervalSince(cursor) >= threshold {
                gaps.append(AmbientQuietGap(start: cursor, end: item.start))
            }
            if item.end > cursor { cursor = item.end }
        }
        return gaps
    }

    /// The day's unified stream (newest first): moments, cues, and collapsed quiet stretches.
    static func dayItems(
        for day: Date,
        moments: [AmbientTimelineMoment],
        cues: [AmbientTimelineCue],
        calendar: Calendar = .current,
        quietThreshold: TimeInterval = quietGapThreshold
    ) -> [AmbientTimelineItem] {
        let dayStart = calendar.startOfDay(for: day)
        var base: [AmbientTimelineItem] = []
        for m in moments where calendar.isDate(m.start, inSameDayAs: dayStart) {
            base.append(.moment(m))
        }
        for c in cues where calendar.isDate(c.at, inSameDayAs: dayStart) {
            base.append(.cue(c))
        }
        let gaps = quietGaps(between: base, threshold: quietThreshold).map(AmbientTimelineItem.quiet)
        return (base + gaps).sorted { lhs, rhs in
            if lhs.sortKey != rhs.sortKey { return lhs.sortKey > rhs.sortKey }
            return lhs.id < rhs.id
        }
    }

    static func stats(for items: [AmbientTimelineItem]) -> AmbientDayStats {
        var s = AmbientDayStats()
        for item in items {
            switch item {
            case .moment(let m):
                s.moments += 1
                s.speechSeconds += m.durationSeconds
                s.openLoops += m.openLoops.count
            case .cue:
                s.cues += 1
            case .quiet(let q):
                s.quietSeconds += q.durationSeconds
            }
        }
        return s
    }

    // MARK: Promote / Forget

    /// Turns an ambient moment into a formal meeting (`isAmbient = false`) in transcript, summary and index.
    @discardableResult
    static func promoteToMeeting(id: String, root: URL = MeetingStore.rootDirectory) -> MeetingTranscriptDocument? {
        let dir = MeetingStore.sessionDirectory(id: id, root: root)
        guard var doc = MeetingStore.loadTranscript(in: dir) else { return nil }
        guard doc.isAmbient else { return doc }
        doc.isAmbient = false
        let trimmed = doc.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Ambient — ") {
            doc.title = "Conversation — " + trimmed.dropFirst("Ambient — ".count)
        }
        do {
            try MeetingStore.saveTranscript(doc, in: dir)
        } catch {
            Log.info("ambient: promote \(id) failed: \(error.localizedDescription)")
            return nil
        }
        Log.info("ambient: promoted \(id) to Meetings")
        return doc
    }

    /// Permanently unlinks one ambient moment and scrubs its open loops + cues heard during it.
    static func forgetMoment(
        id: String,
        span: ClosedRange<Date>?,
        root: URL = MeetingStore.rootDirectory,
        loopsURL: URL = AmbientOpenLoopStore.defaultURL,
        cuesURL: URL = cuesURL
    ) -> (loops: [AmbientOpenLoop], cues: [AmbientTimelineCue]) {
        MeetingRetentionManager.permanentlyDeleteSession(id: id, root: root)
        let loops = AmbientOpenLoopStore.prune(sessionIds: [id], in: loopsURL)
        let cues = pruneCues(sessionIds: [id], within: span, in: cuesURL)
        return (loops, cues)
    }
}

extension Array where Element == MeetingSessionRecord {
    /// The formal MEETINGS list: ambient moments live only on the Ambient Timeline.
    var formalMeetings: [MeetingSessionRecord] { filter { !$0.isAmbient } }
    var ambientMoments: [MeetingSessionRecord] { filter(\.isAmbient) }
}
