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
    /// Transcript-clock start time (seconds) inside `sessionId`, when known at capture time.
    let timestampSeconds: Double?
    /// Transcript-clock end time (seconds) inside `sessionId`, when known at capture time.
    let endSeconds: Double?

    init(
        id: String,
        kind: String,
        symbol: String,
        title: String,
        detail: String,
        at: Date,
        sessionId: String?,
        confidence: Double?,
        timestampSeconds: Double? = nil,
        endSeconds: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.at = at
        self.sessionId = sessionId
        self.confidence = confidence
        self.timestampSeconds = timestampSeconds
        self.endSeconds = endSeconds
    }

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
    /// A formal (non-ambient) meeting recorded that day. A one-line marker only: its transcript
    /// stays in MEETINGS, and its span never counts as "quiet".
    case meeting(MeetingSessionRecord)

    var id: String {
        switch self {
        case .moment(let m): return "m-\(m.id)"
        case .cue(let c): return "c-\(c.id)"
        case .quiet(let q): return q.id
        case .meeting(let r): return "mtg-\(r.id)"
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
        case .meeting(let r): return AmbientTimelineStore.meetingSpan(of: r).lowerBound
        }
    }

    var end: Date {
        switch self {
        case .moment(let m): return m.end
        case .cue(let c): return c.at
        case .quiet(let q): return q.end
        case .meeting(let r): return AmbientTimelineStore.meetingSpan(of: r).upperBound
        }
    }
}

struct AmbientDayStats: Equatable, Sendable {
    var moments: Int = 0
    var speechSeconds: Double = 0
    var quietSeconds: Double = 0
    var cues: Int = 0
    var openLoops: Int = 0
    /// Formal meetings recorded that day (shown as markers, not counted as speech).
    var meetings: Int = 0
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

    /// Serializes every read-modify-write of `cues.json` (live alerts vs. Forget pruning).
    private static let cueLock = NSRecursiveLock()

    static func loadCues(from url: URL = cuesURL) -> [AmbientTimelineCue] {
        cueLock.lock(); defer { cueLock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([AmbientTimelineCue].self, from: data)) ?? []
    }

    static func saveCues(_ cues: [AmbientTimelineCue], to url: URL = cuesURL) {
        cueLock.lock(); defer { cueLock.unlock() }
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
        cueLock.lock(); defer { cueLock.unlock() }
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
            confidence: event.confidence,
            timestampSeconds: event.timestampSeconds,
            endSeconds: event.endSeconds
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
        cueLock.lock(); defer { cueLock.unlock() }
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

    /// Backfills `sessionId` on cues recorded during an episode's first slice before the session ID
    /// was materialized on disk.
    @discardableResult
    static func assignSessionId(
        _ sessionId: String,
        toCueIds cueIds: Set<String>,
        in url: URL = cuesURL
    ) -> [AmbientTimelineCue] {
        guard !cueIds.isEmpty else { return loadCues(from: url) }
        cueLock.lock(); defer { cueLock.unlock() }
        var cues = loadCues(from: url)
        var changed = false
        for i in cues.indices where cueIds.contains(cues[i].id) {
            let c = cues[i]
            if c.sessionId != sessionId {
                cues[i] = AmbientTimelineCue(
                    id: c.id,
                    kind: c.kind,
                    symbol: c.symbol,
                    title: c.title,
                    detail: c.detail,
                    at: c.at,
                    sessionId: sessionId,
                    confidence: c.confidence,
                    timestampSeconds: c.timestampSeconds,
                    endSeconds: c.endSeconds
                )
                changed = true
            }
        }
        if changed { saveCues(cues, to: url) }
        return cues
    }

    /// Attaches exact episode-clock timestamps (and optional `sessionId`) to a recently emitted
    /// live cue whose audio was captured in a slice's flushed pre-roll.
    @discardableResult
    static func updateCueTiming(
        id cueId: String,
        sessionId: String?,
        timestampSeconds: Double,
        endSeconds: Double?,
        in url: URL = cuesURL
    ) -> [AmbientTimelineCue] {
        cueLock.lock(); defer { cueLock.unlock() }
        var cues = loadCues(from: url)
        guard let idx = cues.firstIndex(where: { $0.id == cueId }) else { return cues }
        let c = cues[idx]
        cues[idx] = AmbientTimelineCue(
            id: c.id,
            kind: c.kind,
            symbol: c.symbol,
            title: c.title,
            detail: c.detail,
            at: c.at,
            sessionId: sessionId ?? c.sessionId,
            confidence: c.confidence,
            timestampSeconds: timestampSeconds,
            endSeconds: endSeconds
        )
        saveCues(cues, to: url)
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

    /// Formal meetings (never ambient, never the one still recording) that started on `day`.
    static func formalMeetings(
        on day: Date,
        from sessions: [MeetingSessionRecord],
        calendar: Calendar = .current
    ) -> [MeetingSessionRecord] {
        let dayStart = calendar.startOfDay(for: day)
        return sessions.filter { rec in
            guard !rec.isAmbient, rec.status != .recording else { return false }
            return calendar.isDate(meetingSpan(of: rec).lowerBound, inSameDayAs: dayStart)
        }
    }

    /// Wall-clock span of a formal meeting. Unlike an ambient moment it is not capped at 30 min.
    static func meetingSpan(of record: MeetingSessionRecord) -> ClosedRange<Date> {
        let iso = ISO8601DateFormatter()
        let start = iso.date(from: record.createdAt) ?? Date.distantPast
        var end = record.endedAt.flatMap { iso.date(from: $0) } ?? start
        if end <= start, record.durationSeconds > 0 {
            end = start.addingTimeInterval(record.durationSeconds)
        }
        return start...max(start, end)
    }

    /// Quiet gaps (>= threshold) between adjacent items, computed on an ascending sweep. A
    /// `.meeting` item covers its whole span, so time recorded in a formal meeting is never quiet.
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
        meetings: [MeetingSessionRecord] = [],
        calendar: Calendar = .current,
        quietThreshold: TimeInterval = quietGapThreshold
    ) -> [AmbientTimelineItem] {
        let dayStart = calendar.startOfDay(for: day)
        var base: [AmbientTimelineItem] = []
        for m in moments where calendar.isDate(m.start, inSameDayAs: dayStart) {
            base.append(.moment(m))
        }
        for rec in formalMeetings(on: dayStart, from: meetings, calendar: calendar) {
            base.append(.meeting(rec))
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
            case .meeting:
                s.meetings += 1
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

/// Forget with no daemon running (`yap ambient forget` offline): deletes every ambient episode
/// whose span overlaps the window (`end >= cutoff`) and prunes cues, open loops, and `recent.md`.
enum AmbientOfflineForget {
    /// "Current episode" with no live daemon = the most recent episode that ended this recently.
    static let recentEpisodeSeconds: TimeInterval = 5 * 60

    /// Session ids a forget window covers.
    static func targetIds(
        window: AmbientRecordingController.ForgetWindow,
        records: [MeetingSessionRecord],
        now: Date = Date()
    ) -> (ids: Set<String>, cutoff: Date?, episodeStart: Date?) {
        let ambient = records.filter(\.isAmbient)
        if let secs = window.seconds {
            let cutoff = now.addingTimeInterval(-secs)
            let ids = Set(ambient.filter { AmbientTimelineStore.span(of: $0).upperBound >= cutoff }.map(\.id))
            return (ids, cutoff, nil)
        }
        let recentCutoff = now.addingTimeInterval(-recentEpisodeSeconds)
        guard let latest = ambient
            .map({ ($0, AmbientTimelineStore.span(of: $0)) })
            .filter({ $0.1.upperBound >= recentCutoff })
            .max(by: { $0.1.upperBound < $1.1.upperBound })
        else { return ([], nil, nil) }
        return ([latest.0.id], nil, latest.1.lowerBound)
    }

    @discardableResult
    static func run(
        window: AmbientRecordingController.ForgetWindow,
        now: Date = Date(),
        root: URL = MeetingStore.rootDirectory,
        loopsURL: URL = AmbientOpenLoopStore.defaultURL,
        cuesURL: URL = AmbientTimelineStore.cuesURL,
        agentContextURL: URL = AmbientAgentContextBridge.recentMarkdownURL
    ) -> Int {
        AmbientAgentContextBridge.clear(at: agentContextURL)
        let records = MeetingStore.listSessions(root: root, activeSessionId: "")
        let target = targetIds(window: window, records: records, now: now)
        for id in target.ids {
            MeetingRetentionManager.permanentlyDeleteSession(id: id, root: root)
        }
        AmbientOpenLoopStore.prune(sessionIds: target.ids, since: target.cutoff, in: loopsURL)
        AmbientTimelineStore.pruneCues(
            sessionIds: target.ids, since: target.cutoff ?? target.episodeStart, in: cuesURL)
        return target.ids.count
    }
}

/// One entry in the cross-day "Saved" reel: a Saved (pinned) moment and/or a moment holding
/// bookmarked quotes.
struct AmbientSavedItem: Identifiable, Equatable, Sendable {
    let record: MeetingSessionRecord
    /// Bookmarked turns / notes in `moments.json`, oldest first (empty for a Saved-only moment).
    let moments: [MeetingMoment]

    var id: String { record.id }
    /// The whole moment was saved (pinned), not just quotes inside it.
    var isSaved: Bool { record.isPinned }
    var start: Date { AmbientTimelineStore.span(of: record).lowerBound }
}

extension AmbientTimelineStore {
    static let soundCueDedupeWindow: TimeInterval = 3

    /// True when a live room cue title (e.g. `"Phone ringing"`, `"Alarm or siren"`, `"Doorbell or chime"`)
    /// corresponds to a CED-Tiny `MeetingSoundEvent.label` (e.g. `"Phone ring"`, `"Alarm / Siren"`, `"Notification"`).
    static func soundLabelMatches(cueTitle: String, eventLabel: String) -> Bool {
        func normalize(_ s: String) -> String {
            var out = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasSuffix(" detected") {
                out = String(out.dropLast(" detected".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return out
        }
        let normTitle = normalize(cueTitle)
        let normLabel = normalize(eventLabel)
        guard !normTitle.isEmpty, !normLabel.isEmpty else { return false }
        if normTitle.contains(normLabel) || normLabel.contains(normTitle) {
            return true
        }
        if let meta = AmbientRoomAwareness.actionableSoundLabels.first(where: {
            normalize($0.key) == normLabel
        }) {
            let mappedTitle = normalize(meta.value.title)
            if !mappedTitle.isEmpty && (normTitle.contains(mappedTitle) || mappedTitle.contains(normTitle)) {
                return true
            }
        }
        return false
    }

    /// Drops transcript sound events that duplicate a live room cue of the same kind heard within
    /// ±`window` seconds (e.g. a "Door knock" cue and the CED-Tiny "Door knock" event).
    /// `sessionStart` maps episode-relative event times onto wall clock.
    static func dedupeSoundEvents(
        _ events: [MeetingSoundEvent],
        sessionStart: Date,
        against cues: [AmbientTimelineCue],
        window: TimeInterval = soundCueDedupeWindow
    ) -> [MeetingSoundEvent] {
        let roomCues = cues.filter { !$0.isNameCall }
        guard !events.isEmpty, !roomCues.isEmpty else { return events }
        return events.filter { ev in
            let evStart = sessionStart.addingTimeInterval(ev.start - window)
            let evEnd = sessionStart.addingTimeInterval(ev.end + window)
            return !roomCues.contains { cue in
                guard soundLabelMatches(cueTitle: cue.title, eventLabel: ev.label) else { return false }
                if let ts = cue.timestampSeconds {
                    let cueEnd = cue.endSeconds ?? ts
                    return cueEnd >= ev.start - window && ts <= ev.end + window
                }
                return cue.at >= evStart && cue.at <= evEnd
            }
        }
    }

    /// Every Saved ambient item across all days, newest first: Saved (pinned) moments plus moments
    /// that contain bookmarked quotes. Reads `moments.json` only for records with `momentCount > 0`.
    static func savedItems(
        from sessions: [MeetingSessionRecord],
        root: URL = MeetingStore.rootDirectory
    ) -> [AmbientSavedItem] {
        sessions
            .filter { $0.isAmbient && $0.status != .recording && $0.isAudioProtected }
            .map { rec in
                let dir = rec.directoryPath.isEmpty
                    ? MeetingStore.sessionDirectory(id: rec.id, root: root)
                    : URL(fileURLWithPath: rec.directoryPath, isDirectory: true)
                let moments = rec.momentCount > 0 ? MeetingStore.loadMoments(in: dir) : []
                return AmbientSavedItem(record: rec, moments: moments)
            }
            .filter { $0.isSaved || !$0.moments.isEmpty }
            .sorted { $0.start > $1.start }
    }
}

// MARK: - Inline richness (mood, sounds) for timeline rows

extension AmbientTimelineStore {
    /// An expressive mood must cover at least this share of a moment's tagged turns to earn a dot.
    static let dominantMoodMinShare = 0.25

    /// The expressive mood that dominates a moment, or nil when none reaches `minShare` of the
    /// tagged turns. Plain Calm never earns a dot.
    static func dominantExpressiveMood(
        in segments: [MeetingSegment],
        minShare: Double = dominantMoodMinShare
    ) -> MeetingEmotion? {
        var counts: [MeetingEmotion: Int] = [:]
        var tagged = 0
        for seg in segments {
            guard let mood = seg.moodEmotion else { continue }
            tagged += 1
            if mood.isExpressive { counts[mood, default: 0] += 1 }
        }
        guard tagged > 0 else { return nil }
        // Ties break on the fixed mood order so the dot never flickers between reloads.
        let best = MeetingEmotion.allCases
            .compactMap { mood in counts[mood].map { (mood, $0) } }
            .max { $0.1 < $1.1 }
        guard let best, Double(best.1) / Double(tagged) >= minShare else { return nil }
        return best.0
    }

    /// Keyboard clatter is constant at a desk and says nothing about the moment.
    static func isWorkspaceTypingNoise(_ event: MeetingSoundEvent) -> Bool {
        event.category == "workspace" && event.label == "Keyboard typing"
    }

    /// Sound runs worth showing for one moment: typing noise dropped, events that duplicate a room
    /// cue (same kind within ±3 s) dropped, then consecutive same-label hits merged.
    static func soundRuns(
        for doc: MeetingTranscriptDocument,
        sessionStart: Date,
        cues: [AmbientTimelineCue]
    ) -> [MeetingSoundRun] {
        let kept = doc.soundEvents.filter { !isWorkspaceTypingNoise($0) }
        return MeetingSoundTimeline.runs(dedupeSoundEvents(kept, sessionStart: sessionStart, against: cues))
    }

    /// Room cues that belong inside a moment: tied to its session, or heard during its span.
    static func cues(
        inside moment: AmbientTimelineMoment,
        from cues: [AmbientTimelineCue]
    ) -> [AmbientTimelineCue] {
        cues.filter { $0.sessionId == moment.id || (moment.start...moment.end).contains($0.at) }
            .sorted { $0.at < $1.at }
    }
}

// MARK: - Moment clock (transcript time ↔ audio time) and transcript flow

/// Maps a moment's transcript clock onto what is shown and what can be played.
///
/// Zero-anchored (v2) moments play 1:1. Repaired legacy moments only kept the tail of their
/// audio, so transcript time `t` plays at `t - audioStartOffsetSeconds`, and anything earlier has
/// no audio. Unrepaired legacy transcripts still sit on the absolute daemon clock, so they are
/// shown relative to their first word.
struct AmbientMomentClock: Equatable, Sendable {
    /// Subtracted from transcript times for display (non-zero only for unrepaired legacy clocks).
    let base: Double
    /// Seconds of transcript at the start that have no audio.
    let audioOffset: Double
    /// Displayed length of the moment in seconds.
    let total: Double

    init(base: Double = 0, audioOffset: Double = 0, total: Double) {
        self.base = base
        self.audioOffset = max(0, audioOffset)
        self.total = max(1, total)
    }

    init(doc: MeetingTranscriptDocument, fallbackDuration: Double) {
        let starts = doc.segments.map(\.start) + doc.soundEvents.map(\.start)
        let ends = doc.segments.map(\.end) + doc.soundEvents.map(\.end)
        let legacy = doc.ambientClockVersion == nil
        let base = legacy ? max(0, (starts.min() ?? 0) - 0.5) : 0
        let lastEnd = (ends.max() ?? 0) - base
        let stored = legacy ? 0 : doc.metrics.durationSeconds
        self.init(
            base: base,
            audioOffset: doc.audioStartOffsetSeconds ?? 0,
            total: max(lastEnd, stored, lastEnd <= 0 && stored <= 0 ? fallbackDuration : 0))
    }

    /// Seconds from the start of the moment, for labels like `0:42`.
    func display(_ transcriptTime: Double) -> Double { max(0, transcriptTime - base) }

    /// Where `transcriptTime` sits in the kept audio, or nil when that audio was not kept.
    func audioTime(for transcriptTime: Double) -> Double? {
        let t = transcriptTime - base - audioOffset
        return t < -0.05 ? nil : max(0, t)
    }

    func hasAudio(at transcriptTime: Double) -> Bool { audioTime(for: transcriptTime) != nil }

    func transcriptTime(forAudio audioTime: Double) -> Double { audioTime + audioOffset + base }

    /// 0…1 position of `transcriptTime` along the moment.
    func fraction(_ transcriptTime: Double) -> Double {
        min(1, max(0, display(transcriptTime) / total))
    }

    /// Transcript time at a 0…1 position along the moment.
    func transcriptTime(atFraction fraction: Double) -> Double {
        base + min(1, max(0, fraction)) * total
    }
}

/// One line of an expanded moment: a spoken turn, a quiet margin note for a sound or room cue,
/// or a zero-text redacted placeholder when a nearby peer muted themselves.
enum AmbientTranscriptLine: Identifiable, Equatable {
    case turn(MeetingSegment)
    case peerMuted(MeetingSegment)
    case sound(MeetingSoundRun)
    case cue(AmbientTimelineCue, time: Double)

    var id: String {
        switch self {
        case .turn(let seg): return "t-\(seg.id)"
        case .peerMuted(let seg): return "m-\(seg.id)"
        case .sound(let run): return "s-\(run.id)"
        case .cue(let cue, _): return "c-\(cue.id)"
        }
    }

    /// Transcript-clock time the line starts at.
    var time: Double {
        switch self {
        case .turn(let seg): return seg.start
        case .peerMuted(let seg): return seg.start
        case .sound(let run): return run.start
        case .cue(_, let time): return time
        }
    }

    var isTurn: Bool {
        if case .turn = self { return true }
        return false
    }
}

extension AmbientTimelineStore {
    /// Turns, peer-muted margin notes, sound runs and in-span room cues of one moment merged into reading order.
    static func transcriptLines(
        doc: MeetingTranscriptDocument,
        runs: [MeetingSoundRun],
        cues: [AmbientTimelineCue],
        sessionStart: Date,
        clock: AmbientMomentClock
    ) -> [AmbientTranscriptLine] {
        var lines: [AmbientTranscriptLine] = doc.segments.compactMap { seg in
            if seg.isPeerMuted {
                return .peerMuted(seg)
            }
            guard !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .turn(seg)
        }
        lines += runs.map(AmbientTranscriptLine.sound)
        lines += cues.map { cue in
            let time = cue.timestampSeconds ?? (clock.base + max(0, cue.at.timeIntervalSince(sessionStart)))
            return .cue(cue, time: time)
        }
        // Stable: at equal times a note reads before the turn it was heard under.
        return lines.enumerated().sorted { a, b in
            if a.element.time != b.element.time { return a.element.time < b.element.time }
            if a.element.isTurn != b.element.isTurn { return !a.element.isTurn }
            return a.offset < b.offset
        }.map(\.element)
    }
}

extension Array where Element == MeetingSessionRecord {
    /// The formal MEETINGS list: ambient moments live only on the Ambient Timeline.
    var formalMeetings: [MeetingSessionRecord] { filter { !$0.isAmbient } }
    var ambientMoments: [MeetingSessionRecord] { filter(\.isAmbient) }
}

// MARK: - Conversation chapters inside one ambient episode

/// One conversation inside a long ambient episode. An episode can stay open for most of an hour
/// with several separate conversations in it; a silence of `gapThresholdSeconds` or more between
/// two turns starts a new chapter, so the reader can scope to just the one that was clicked.
struct AmbientConversationChapter: Identifiable, Equatable, Sendable {
    let id: String
    /// 0-based position within the episode, oldest first.
    let index: Int
    /// Transcript-clock start of the first turn.
    let startSeconds: Double
    /// Transcript-clock end of the last turn.
    let endSeconds: Double
    /// Wall-clock time the first turn was spoken.
    let wallClockStart: Date
    /// Unique, non-empty resolved speaker names, in order of first appearance.
    let speakers: [String]
    let segments: [MeetingSegment]
    /// The opening words, for a one-line preview.
    let preview: String

    var durationSeconds: Double { max(0, endSeconds - startSeconds) }
    var wallClockEnd: Date { wallClockStart.addingTimeInterval(durationSeconds) }

    func contains(_ transcriptTime: Double) -> Bool {
        transcriptTime >= startSeconds && transcriptTime <= endSeconds
    }
}

extension AmbientTimelineStore {
    /// Silence that splits one episode into separate conversations.
    static let chapterGapThreshold: Double = 90
    /// How far outside a chapter a timestamp may fall and still belong to it.
    static let chapterSnapSeconds: Double = 30
    static let chapterPreviewLimit = 90

    /// Splits an episode's finished turns into conversations separated by `gapThresholdSeconds`
    /// or more of silence (`prev.end` → `next.start`). Provisional and empty turns are ignored.
    /// `sessionStart` is the episode's wall-clock start (transcript time 0 on a v2 clock).
    static func chapters(
        for doc: MeetingTranscriptDocument,
        sessionStart: Date,
        gapThresholdSeconds: Double = chapterGapThreshold
    ) -> [AmbientConversationChapter] {
        let turns = doc.segments
            .filter { !$0.isProvisional && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end }
        guard !turns.isEmpty else { return [] }
        // Legacy transcripts sit on the absolute daemon clock: map them the way the moment clock does.
        let clockBase = AmbientMomentClock(doc: doc, fallbackDuration: 0).base

        var groups: [[MeetingSegment]] = []
        var current: [MeetingSegment] = []
        var lastEnd = -Double.infinity
        for seg in turns {
            if !current.isEmpty, seg.start - lastEnd >= gapThresholdSeconds {
                groups.append(current)
                current = []
            }
            current.append(seg)
            lastEnd = current.count == 1 ? seg.end : max(lastEnd, seg.end)
        }
        if !current.isEmpty { groups.append(current) }

        return groups.enumerated().map { index, segs in
            let start = segs.map(\.start).min() ?? 0
            let end = segs.map(\.end).max() ?? start
            var seen = Set<String>()
            var speakers: [String] = []
            for seg in segs {
                let name = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
                speakers.append(name)
            }
            let joined = segs.prefix(3).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: " ")
            let preview = joined.count > chapterPreviewLimit
                ? String(joined.prefix(chapterPreviewLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
                : joined
            return AmbientConversationChapter(
                id: "\(doc.id)-ch\(index)",
                index: index,
                startSeconds: start,
                endSeconds: end,
                wallClockStart: sessionStart.addingTimeInterval(max(0, start - clockBase)),
                speakers: speakers,
                segments: segs,
                preview: preview)
        }
    }

    /// The chapter holding `timestampSeconds`: an exact `[start, end]` hit, else the nearest
    /// chapter within `chapterSnapSeconds`, else nil.
    static func chapterIndex(
        containing timestampSeconds: Double,
        in chapters: [AmbientConversationChapter]
    ) -> Int? {
        if let exact = chapters.firstIndex(where: { $0.contains(timestampSeconds) }) { return exact }
        func distance(_ c: AmbientConversationChapter) -> Double {
            timestampSeconds < c.startSeconds ? c.startSeconds - timestampSeconds : timestampSeconds - c.endSeconds
        }
        guard let nearest = chapters.indices.min(by: { distance(chapters[$0]) < distance(chapters[$1]) }),
              distance(chapters[nearest]) <= chapterSnapSeconds
        else { return nil }
        return nearest
    }

    /// The turn an open loop (or any timestamp) points at: the one spoken over it, else the
    /// closest turn start within `chapterSnapSeconds`.
    static func segmentId(nearest timestampSeconds: Double, in segments: [MeetingSegment]) -> String? {
        let turns = segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let hit = turns.first(where: { timestampSeconds >= $0.start - 0.05 && timestampSeconds <= $0.end + 0.05 }) {
            return hit.id
        }
        guard let closest = turns.min(by: { abs($0.start - timestampSeconds) < abs($1.start - timestampSeconds) }),
              abs(closest.start - timestampSeconds) <= chapterSnapSeconds
        else { return nil }
        return closest.id
    }
}

// MARK: - Bounded section-only clip windows for Ambient cues & events

/// Computes bounded `[start, end]` audio clip windows and resolves transcript/audio targets
/// for `AmbientTimelineCue` rows so inline Play plays ONLY that specific section and stops cleanly.
enum AmbientCueClip {
    /// Natural lead-in context before the cue starts (seconds).
    static let leadInSeconds: Double = 1.5
    /// Natural tail context after the cue / segment ends (seconds).
    static let tailSeconds: Double = 2.0
    /// Fallback span after the cue timestamp when neither `endSeconds` nor a segment bound is known.
    static let defaultPostSeconds: Double = 8.0
    /// Minimum clip length (seconds), unless the entire recording is shorter.
    static let minDurationSeconds: Double = 4.0
    /// Maximum clip length (seconds) so inline playback stays tightly scoped to the event.
    static let maxDurationSeconds: Double = 15.0

    struct Target: Equatable, Sendable {
        /// Transcript-clock anchor time (used to jump/focus into the conversation).
        let transcriptTimestamp: Double
        /// Bounded audio-clock playback range, or `nil` when audio was not kept for this section.
        let audioRange: ClosedRange<Double>?
    }

    /// Pure bounded clip window computation in audio-clock seconds.
    ///
    /// - Parameters:
    ///   - timestampSeconds: Anchor start time of the cue in audio seconds.
    ///   - endSeconds: Optional explicit end time of the cue in audio seconds.
    ///   - segmentBounds: Optional surrounding transcript segment `start...end` in audio seconds.
    ///   - sessionDuration: Optional total duration of the session's audio file for upper clamping.
    static func clipRange(
        for timestampSeconds: Double,
        endSeconds: Double? = nil,
        segmentBounds: ClosedRange<Double>? = nil,
        sessionDuration: Double? = nil
    ) -> ClosedRange<Double> {
        let maxBound = sessionDuration.map { max(0, $0) }
        if let maxBound, maxBound <= 0 {
            return 0...0
        }

        let safeTimestamp: Double = {
            let nonNeg = max(0, timestampSeconds)
            if let maxBound { return min(nonNeg, maxBound) }
            return nonNeg
        }()

        // Use the surrounding transcript segment when its length fits inside the max clip window;
        // otherwise anchor directly on `safeTimestamp` so a long monologue never shifts the clip
        // away from the event itself.
        let anchorStart: Double
        let rawEnd: Double
        if let seg = segmentBounds {
            let segStart = max(0, seg.lowerBound)
            let segEnd = max(segStart, seg.upperBound)
            let segLength = segEnd - segStart
            if segLength <= (maxDurationSeconds - leadInSeconds) {
                anchorStart = min(safeTimestamp, segStart)
                let combinedEnd = max(endSeconds ?? segEnd, segEnd)
                rawEnd = combinedEnd + tailSeconds
            } else {
                anchorStart = safeTimestamp
                let candidateEnd = endSeconds ?? min(segEnd, safeTimestamp + defaultPostSeconds)
                rawEnd = max(safeTimestamp, candidateEnd) + tailSeconds
            }
        } else if let explicitEnd = endSeconds {
            anchorStart = safeTimestamp
            rawEnd = max(safeTimestamp, explicitEnd) + tailSeconds
        } else {
            anchorStart = safeTimestamp
            rawEnd = safeTimestamp + defaultPostSeconds
        }

        var clipStart = max(0, anchorStart - leadInSeconds)
        var clipEnd = max(clipStart, rawEnd)

        // Enforce sane [minDurationSeconds, maxDurationSeconds] bounds.
        let duration = clipEnd - clipStart
        if duration < minDurationSeconds {
            clipEnd = clipStart + minDurationSeconds
        } else if duration > maxDurationSeconds {
            clipEnd = clipStart + maxDurationSeconds
        }

        // Clamp to [0, sessionDuration] when total duration is known.
        if let maxBound {
            if clipEnd > maxBound {
                clipEnd = maxBound
                if clipEnd - clipStart < minDurationSeconds {
                    clipStart = max(0, clipEnd - minDurationSeconds)
                }
            }
            clipStart = min(clipStart, clipEnd)
        }

        return clipStart...clipEnd
    }

    /// Maximum seconds past `sessionDuration` tolerated for AAC frame-rounding before treating
    /// a cue as lying outside the spooled audio (e.g. a quiet-gap alert after the last slice).
    static let audioEndToleranceSeconds: Double = 2.0
    /// Minimum silence span (seconds) between consecutive recorded speech/sound spans in a
    /// multi-slice episode that indicates an unspooled silence-padded inter-slice gap.
    static let unspooledQuietGapMinSpanSeconds: Double = 40.0
    /// Margin (seconds) around recorded speech/sound spans inside which a wall-clock cue is still
    /// considered backed by spooled audio.
    static let recordedSpanMarginSeconds: Double = 5.0

    /// Finds the ambient moment owning `cue`: prefers an exact `sessionId` match, else (only when
    /// `sessionId == nil`) the moment whose wall-clock span contains `cue.at`.
    static func matchingMoment(
        for cue: AmbientTimelineCue,
        in moments: [AmbientTimelineMoment]
    ) -> AmbientTimelineMoment? {
        if let sid = cue.sessionId {
            return moments.first(where: { $0.id == sid })
        }
        return moments.first { ($0.start...$0.end).contains(cue.at) }
    }

    /// Resolves a cue to its transcript timestamp and bounded audio clip range, using explicit
    /// cue timestamps when present and falling back to sound-event / snippet / segment matching
    /// in `doc` or validated wall-clock offset from `sessionStart`.
    ///
    /// Returns `audioRange == nil` whenever the cue occurred before `audioStartOffsetSeconds`,
    /// outside the spooled audio bounds, or inside an unspooled quiet gap — never silently
    /// clamping into an unrelated section of audio.
    static func resolveTarget(
        for cue: AmbientTimelineCue,
        sessionStart: Date,
        doc: MeetingTranscriptDocument?,
        sessionDuration: Double?
    ) -> Target {
        let clock = doc.map { AmbientMomentClock(doc: $0, fallbackDuration: sessionDuration ?? 0) }
        let rawWallOffset = cue.at.timeIntervalSince(sessionStart)
        let wallTranscriptTime = (clock?.base ?? 0) + max(0, rawWallOffset)

        let transcriptStart: Double
        let transcriptEnd: Double?
        let transcriptSegBounds: ClosedRange<Double>?

        if let explicitStart = cue.timestampSeconds {
            transcriptStart = explicitStart
            if cue.isNameCall {
                let matchedSegment = doc.flatMap { matchingSegment(for: cue, in: $0, wallTime: explicitStart) }
                transcriptEnd = cue.endSeconds ?? matchedSegment?.end
                transcriptSegBounds = matchedSegment.map { $0.start...max($0.start, $0.end) }
            } else {
                // Room sound cues stay tightly centered on the sound itself — never widened to a
                // long surrounding speech turn.
                let nearbySound = doc.flatMap {
                    matchingSoundEvent(for: cue, in: $0, anchorTime: explicitStart, tolerance: 5.0)
                }
                transcriptEnd = cue.endSeconds ?? nearbySound?.end
                transcriptSegBounds = nil
            }
        } else if !cue.isNameCall {
            // Wall-clock room sound cue (legacy or pre-fix): prefer a matching CED-Tiny sound
            // event from the finalized spooled audio FIRST so quiet-gap drift never misaligns it.
            if let ev = doc.flatMap({ matchingSoundEvent(for: cue, in: $0, anchorTime: wallTranscriptTime, tolerance: 15.0) }) {
                transcriptStart = ev.start
                transcriptEnd = ev.end
                transcriptSegBounds = nil
            } else {
                // No finalized sound event matched: guard against cues heard before the episode
                // started or inside an unspooled quiet gap where no audio was recorded.
                if rawWallOffset < -recordedSpanMarginSeconds {
                    return Target(transcriptTimestamp: clock?.base ?? 0, audioRange: nil)
                }
                if let doc, let clock, isInUnspooledQuietGap(wallTranscriptTime, in: doc, clock: clock) {
                    return Target(transcriptTimestamp: wallTranscriptTime, audioRange: nil)
                }
                transcriptStart = wallTranscriptTime
                transcriptEnd = cue.endSeconds
                transcriptSegBounds = nil
            }
        } else {
            // Wall-clock name-call cue (legacy): prefer transcript snippet match first.
            if let seg = doc.flatMap({ matchingSegment(for: cue, in: $0, wallTime: wallTranscriptTime) }) {
                transcriptStart = seg.start
                transcriptEnd = seg.end
                transcriptSegBounds = seg.start...max(seg.start, seg.end)
            } else {
                if rawWallOffset < -recordedSpanMarginSeconds {
                    return Target(transcriptTimestamp: clock?.base ?? 0, audioRange: nil)
                }
                if let doc, let clock, isInUnspooledQuietGap(wallTranscriptTime, in: doc, clock: clock) {
                    return Target(transcriptTimestamp: wallTranscriptTime, audioRange: nil)
                }
                transcriptStart = wallTranscriptTime
                transcriptEnd = cue.endSeconds
                transcriptSegBounds = nil
            }
        }

        let audioStart: Double?
        let audioEnd: Double?
        let audioSegBounds: ClosedRange<Double>?
        if let clock {
            audioStart = clock.audioTime(for: transcriptStart)
            audioEnd = transcriptEnd.flatMap { clock.audioTime(for: $0) }
            if let bounds = transcriptSegBounds,
               let lo = clock.audioTime(for: bounds.lowerBound),
               let hi = clock.audioTime(for: bounds.upperBound)
            {
                audioSegBounds = lo...max(lo, hi)
            } else {
                audioSegBounds = nil
            }
        } else {
            audioStart = max(0, transcriptStart)
            audioEnd = transcriptEnd.map { max(0, $0) }
            audioSegBounds = transcriptSegBounds
        }

        guard let audioStart else {
            return Target(transcriptTimestamp: transcriptStart, audioRange: nil)
        }
        // Never silently clamp a cue that occurred past the end of the spooled audio file into
        // the last 4 seconds of an unrelated earlier conversation.
        if let maxDur = sessionDuration, maxDur <= 0 || audioStart > maxDur + audioEndToleranceSeconds {
            return Target(transcriptTimestamp: transcriptStart, audioRange: nil)
        }
        let range = clipRange(
            for: audioStart,
            endSeconds: audioEnd,
            segmentBounds: audioSegBounds,
            sessionDuration: sessionDuration
        )
        return Target(transcriptTimestamp: transcriptStart, audioRange: range.upperBound > range.lowerBound ? range : nil)
    }

    /// True when `transcriptTime` falls past the episode's recorded content or inside a long
    /// silence-padded inter-slice gap where Ambient wrote zeros instead of live mic audio.
    static func isInUnspooledQuietGap(
        _ transcriptTime: Double,
        in doc: MeetingTranscriptDocument,
        clock: AmbientMomentClock
    ) -> Bool {
        var spans: [(start: Double, end: Double)] = []
        for seg in doc.segments where !seg.isProvisional && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            spans.append((seg.start, max(seg.start, seg.end)))
        }
        for ev in doc.soundEvents {
            spans.append((ev.start, max(ev.start, ev.end)))
        }
        if spans.isEmpty {
            let maxRecorded = clock.base + doc.metrics.durationSeconds
            return doc.metrics.durationSeconds > 0 && transcriptTime > maxRecorded + audioEndToleranceSeconds
        }

        spans.sort { $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end }
        var merged: [(start: Double, end: Double)] = []
        for s in spans {
            if let last = merged.last, s.start <= last.end + 1.0 {
                merged[merged.count - 1].end = max(last.end, s.end)
            } else {
                merged.append(s)
            }
        }

        let lastRecordedEnd = max(merged.last!.end, clock.base + doc.metrics.durationSeconds)
        if transcriptTime > lastRecordedEnd + recordedSpanMarginSeconds {
            return true
        }

        for s in merged {
            if transcriptTime >= s.start - recordedSpanMarginSeconds
                && transcriptTime <= s.end + recordedSpanMarginSeconds
            {
                return false
            }
        }

        if merged.count >= 2 {
            for i in 0..<(merged.count - 1) {
                let prev = merged[i]
                let next = merged[i + 1]
                let gap = next.start - prev.end
                if gap >= unspooledQuietGapMinSpanSeconds
                    && transcriptTime > prev.end + recordedSpanMarginSeconds
                    && transcriptTime < next.start - recordedSpanMarginSeconds
                {
                    return true
                }
            }
        }

        return false
    }

    /// True when `sessionDir` contains playable audio on disk (`audio.m4a`, `audio.wav`,
    /// `mic.m4a`/`sys.m4a`, or raw chunks in `mic/*.wav` / `sys/*.wav`).
    static func hasPlayableAudio(in sessionDir: URL) -> Bool {
        let fm = FileManager.default
        let m4aFiles = ["audio.m4a", "mic.m4a", "sys.m4a"]
        for name in m4aFiles {
            let url = sessionDir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 256
            {
                return true
            }
        }
        let wavFiles = ["audio.wav", "mic.wav", "sys.wav"]
        for name in wavFiles {
            let url = sessionDir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 44
            {
                return true
            }
        }
        for sub in ["mic", "sys"] {
            let dir = sessionDir.appendingPathComponent(sub, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
            {
                for item in items where item.pathExtension.lowercased() == "wav" {
                    let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if size > 44 { return true }
                }
            }
        }
        return false
    }

    private static func matchingSegment(
        for cue: AmbientTimelineCue,
        in doc: MeetingTranscriptDocument,
        wallTime: Double
    ) -> MeetingSegment? {
        let turns = doc.segments.filter {
            !$0.isProvisional && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !turns.isEmpty else { return nil }

        if let explicitStart = cue.timestampSeconds {
            if let hit = turns.first(where: { explicitStart >= $0.start - 0.15 && explicitStart <= $0.end + 0.15 }) {
                return hit
            }
            if let nearest = turns.min(by: { abs($0.start - explicitStart) < abs($1.start - explicitStart) }),
               abs(nearest.start - explicitStart) <= 5.0
            {
                return nearest
            }
        }

        if cue.isNameCall {
            let snippet = normalizedSnippet(cue.detail)
            if snippet.count >= 4 {
                let prefix = String(snippet.prefix(40))
                let matches = turns.filter { seg in
                    let norm = normalizedSnippet(seg.text)
                    return norm.contains(snippet) || (prefix.count >= 12 && norm.contains(prefix))
                }
                if let best = matches.min(by: { abs($0.start - wallTime) < abs($1.start - wallTime) }) {
                    return best
                }
            }
        }

        if let hit = turns.first(where: { wallTime >= $0.start - 0.5 && wallTime <= $0.end + 0.5 }) {
            return hit
        }
        if let nearest = turns.min(by: { abs($0.start - wallTime) < abs($1.start - wallTime) }),
           abs(nearest.start - wallTime) <= 3.0
        {
            return nearest
        }
        return nil
    }

    private static func matchingSoundEvent(
        for cue: AmbientTimelineCue,
        in doc: MeetingTranscriptDocument,
        anchorTime: Double,
        tolerance: Double
    ) -> MeetingSoundEvent? {
        guard !cue.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return doc.soundEvents
            .filter { ev in
                AmbientTimelineStore.soundLabelMatches(cueTitle: cue.title, eventLabel: ev.label)
                    && abs(ev.start - anchorTime) <= tolerance
            }
            .min { abs($0.start - anchorTime) < abs($1.start - anchorTime) }
    }

    private static func normalizedSnippet(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: "“”\"'…")
        s = s.trimmingCharacters(in: trimChars)
        while s.hasSuffix("...") { s = String(s.dropLast(3)) }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
