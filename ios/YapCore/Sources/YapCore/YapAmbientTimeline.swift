import Foundation

// The Ambient tab's timeline. Turns are not shown one by one: the ones said in one stretch
// are a moment, with a headline, the people in it, its mood and what was left open. A
// recorded meeting is one row that leads to the meeting, a photo is one row, and a long
// silence between two of them is said out loud: nothing was saved in it.
//
// The grouping is the one Vibes uses (`LocalVibes.moments`), so a moment here is a moment
// there: turns without a session id that are less than ten minutes apart.

// MARK: - What Was Meant

/// What a sentence is, beyond what it says.
public enum YapTurnIntent: String, CaseIterable, Sendable {
    case decision
    case action
    case question

    public var label: String {
        switch self {
        case .decision: return "Decision"
        case .action: return "Action"
        case .question: return "Open Question"
        }
    }
}

/// Reads a decision, something to do, or a question off a turn: from the tags Yap gave it,
/// and from a short list of phrases for the turns it did not tag.
public enum YapTurnIntentReader {
    private static let actionPhrases = [
        "i will ", "i'll ", "i’ll ", "we need to ", "i need to ", "need to send", "next step", "action item",
        "follow up", "follow-up", "to-do", "todo", "remind me", "let me send", "let me check", "can you send",
        "could you send", "please send", "by monday", "by tuesday", "by wednesday", "by thursday", "by friday",
        "by tomorrow", "by end of", "by eod",
    ]
    private static let decisionPhrases = [
        "we decided", "decided to", "let's go with", "let’s go with", "we'll go with", "we’ll go with",
        "we're going with", "we’re going with", "agreed", "final decision", "let's lock", "let’s lock",
        "settled on", "signed off", "approved",
    ]

    public static func intents(of turn: YapTranscriptTurn) -> Set<YapTurnIntent> {
        intents(text: turn.text, tags: turn.soundTags)
    }

    public static func intents(text: String, tags: [YapSoundTag] = []) -> Set<YapTurnIntent> {
        var found = Set<YapTurnIntent>()
        if tags.contains(.decision) { found.insert(.decision) }
        if tags.contains(.actionItem) { found.insert(.action) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if tags.contains(.question) || trimmed.hasSuffix("?") { found.insert(.question) }
        // A question is not also a promise: "Can you send it by Friday?" is still open.
        guard !found.contains(.question) else { return found }
        let lower = " " + trimmed.lowercased()
        if !found.contains(.action), actionPhrases.contains(where: lower.contains) { found.insert(.action) }
        if !found.contains(.decision), decisionPhrases.contains(where: lower.contains) { found.insert(.decision) }
        return found
    }

    /// The first sentence of `text`, at most `limit` characters, with what makes it a note
    /// instead of a quote taken off the front ("Next step: ", "Action item - ").
    public static func line(_ text: String, limit: Int = 120) -> String {
        var flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for prefix in ["Next step:", "Action item:", "Action:", "Decision:", "Todo:", "To-do:"] {
            if flat.lowercased().hasPrefix(prefix.lowercased()) {
                flat = String(flat.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if let first = flat.first, first.isLowercase {
            flat = first.uppercased() + flat.dropFirst()
        }
        return flat.count > limit ? String(flat.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : flat
    }
}

// MARK: - Timeline Items

/// A run of Ambient turns that belong together.
public struct YapAmbientEpisode: Identifiable, Equatable, Sendable {
    /// Stable while the episode grows: named after its first turn.
    public var id: String
    /// Oldest first.
    public var turns: [YapTranscriptTurn]
    public var start: Date
    public var end: Date
    /// In the order they first spoke.
    public var speakers: [String]
    public var wordCount: Int
    public var dominantMood: YapVibeMood?
    public var headline: String
    /// What else was said, for the two lines under the headline. Empty for a single turn.
    public var preview: String
    /// Things to do, and a question nobody answered.
    public var openLoops: [String]
    public var decisions: [String]
    /// The moments marked while it was being said.
    public var bookmarks: [YapMomentBookmark]

    public var durationSeconds: Double {
        max(0, end.timeIntervalSince(start))
    }

    /// "4m · 3 speakers · Maya, You".
    public var metaLine: String {
        var parts = [YapEditorialFormat.compactDuration(durationSeconds)]
        if speakers.count > 1 {
            parts.append(YapEditorialFormat.count(speakers.count, "speaker"))
        }
        if let names = YapEditorialFormat.namedSpeakers(speakers) {
            parts.append(names)
        }
        return parts.joined(separator: " · ")
    }

    /// Everything said, a line a turn, for Copy and Share.
    public var shareableText: String {
        turns.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
    }
}

/// A meeting that was recorded on this iPhone, where it sits in the day.
public struct YapAmbientMeetingMarker: Identifiable, Equatable, Sendable {
    /// The meeting's id in the library: `iphone-<uuid>`.
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var turnCount: Int
    public var isRecording: Bool

    public var durationSeconds: Double {
        max(0, end.timeIntervalSince(start))
    }
}

/// A stretch in which nothing was saved.
public struct YapAmbientQuietGap: Identifiable, Equatable, Sendable {
    public var start: Date
    public var end: Date

    public var id: String {
        "quiet-\(Int(start.timeIntervalSince1970))"
    }

    public var durationSeconds: Double {
        max(0, end.timeIntervalSince(start))
    }

    /// "42m quiet · nothing saved".
    public var label: String {
        "\(YapEditorialFormat.compactDuration(durationSeconds)) quiet · nothing saved"
    }
}

public enum YapAmbientTimelineItem: Identifiable, Equatable, Sendable {
    case episode(YapAmbientEpisode)
    case meeting(YapAmbientMeetingMarker)
    case visual(YapVisualMoment)
    /// Something shared into Yap from another app.
    case saved(YapShareTimelineCard)
    /// A mark with nothing said around it.
    case bookmark(YapMomentBookmark)
    case quiet(YapAmbientQuietGap)

    public var id: String {
        switch self {
        case .episode(let episode): return episode.id
        case .meeting(let meeting): return "meeting-" + meeting.id
        case .visual(let moment): return "visual-" + moment.id.uuidString
        case .saved(let card): return "saved-" + card.id.uuidString
        case .bookmark(let bookmark): return "mark-" + bookmark.id.uuidString
        case .quiet(let gap): return gap.id
        }
    }

    public var start: Date {
        switch self {
        case .episode(let episode): return episode.start
        case .meeting(let meeting): return meeting.start
        case .visual(let moment): return moment.capturedAt
        case .saved(let card): return card.savedAt
        case .bookmark(let bookmark): return bookmark.timestamp
        case .quiet(let gap): return gap.start
        }
    }

    public var end: Date {
        switch self {
        case .episode(let episode): return episode.end
        case .meeting(let meeting): return meeting.end
        case .visual(let moment): return moment.capturedAt
        case .saved(let card): return card.savedAt
        case .bookmark(let bookmark): return bookmark.timestamp
        case .quiet(let gap): return gap.end
        }
    }

    public var isQuiet: Bool {
        if case .quiet = self { return true }
        return false
    }

    /// A photo taken in Yap, or a picture shared into it.
    public var isPicture: Bool {
        switch self {
        case .visual: return true
        case .saved(let card): return card.isPicture
        case .episode, .meeting, .bookmark, .quiet: return false
        }
    }
}

/// One day of the timeline.
public struct YapAmbientDay: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public var key: String
    /// Newest first, quiet gaps between them.
    public var items: [YapAmbientTimelineItem]

    public var id: String { key }

    public init(key: String, items: [YapAmbientTimelineItem]) {
        self.key = key
        self.items = items
    }

    public var episodes: [YapAmbientEpisode] {
        items.compactMap { item in
            if case .episode(let episode) = item { return episode }
            return nil
        }
    }

    public var momentCount: Int { episodes.count }

    /// Photos taken in Yap, and pictures shared into it.
    public var visualCount: Int {
        items.reduce(0) { $0 + ($1.isPicture ? 1 : 0) }
    }

    /// Links, texts and documents shared into Yap.
    public var savedCount: Int {
        items.reduce(0) { count, item in
            if case .saved(let card) = item, !card.isPicture { return count + 1 }
            return count
        }
    }

    /// Moments with a mark in them, and marks standing alone.
    public var bookmarkedCount: Int {
        items.reduce(0) { count, item in
            switch item {
            case .episode(let episode): return count + (episode.bookmarks.isEmpty ? 0 : 1)
            case .bookmark: return count + 1
            default: return count
            }
        }
    }

    /// How long people were talking, all moments together.
    public var spokenSeconds: Double {
        episodes.reduce(0) { $0 + $1.durationSeconds }
    }

    /// Everyone heard that day, each once.
    public var people: [String] {
        var seen = Set<String>()
        var people: [String] = []
        for episode in episodes.reversed() {
            for speaker in episode.speakers where seen.insert(YapSpeakerPalette.normalized(speaker)).inserted {
                people.append(speaker)
            }
        }
        return people
    }

    /// "6 moments · 14m · 3 people". Empty for a day with nothing in it.
    public var statsLine: String {
        var parts: [String] = []
        if momentCount > 0 {
            parts.append(YapEditorialFormat.count(momentCount, "moment"))
            parts.append(YapEditorialFormat.compactDuration(spokenSeconds))
            if people.count > 1 {
                parts.append(YapEditorialFormat.count(people.count, "person", "people"))
            }
        }
        let meetings = items.reduce(0) { count, item in
            if case .meeting = item { return count + 1 }
            return count
        }
        if meetings > 0 { parts.append(YapEditorialFormat.count(meetings, "meeting")) }
        if visualCount > 0 { parts.append(YapEditorialFormat.count(visualCount, "photo")) }
        if savedCount > 0 { parts.append("\(YapEditorialFormat.grouped(savedCount)) saved") }
        return parts.joined(separator: " · ")
    }

    public var isEmpty: Bool {
        items.isEmpty
    }
}

/// A line of the timeline: something from the day, or a stretch in which nothing was
/// recorded that says why. Only the rail has the second kind. A day's counts, its scrubber
/// and the search are about what was kept.
public enum YapAmbientTimelineRow: Identifiable, Equatable, Sendable {
    case item(YapAmbientTimelineItem)
    case gap(YapTimelineGapSpan)
    /// From Ambient Trace: where this was, and what was being worked on.
    case trace(YapAmbientTraceRow)

    /// An item's own id, so that scrolling to an item finds its row.
    public var id: String {
        switch self {
        case .item(let item): return item.id
        case .gap(let gap): return "gap-" + gap.id.uuidString
        case .trace(let row): return row.id
        }
    }

    public var isGap: Bool {
        if case .gap = self { return true }
        return false
    }

    /// It says something about the day, and is not something that was kept from it: a day with
    /// nothing else is an empty one.
    public var isAside: Bool {
        if case .item = self { return false }
        return true
    }
}

/// A line of the timeline that comes from Ambient Trace.
public enum YapAmbientTraceRow: Identifiable, Equatable, Sendable {
    /// "Arrived at Office", among the day's moments.
    case arrived(YapTraceStay)
    /// "Left Office".
    case left(YapTraceStay, at: Double)
    /// `Office · 9:14 AM – 6:40 PM`, over what was done there. Only in Activity.
    case place(YapTraceStay, section: String)
    /// `Xcode · MediaViewer.swift · 14m`.
    case work(YapTraceEvent)

    public var id: String {
        switch self {
        case .arrived(let stay): return "trace-arrived-" + stay.id
        case .left(let stay, _): return "trace-left-" + stay.id
        case .place(_, let section): return "trace-place-" + section
        case .work(let event): return "trace-" + event.id
        }
    }

    public var start: Date {
        switch self {
        case .arrived(let stay), .place(let stay, _): return Date(timeIntervalSince1970: stay.start)
        case .left(_, let time): return Date(timeIntervalSince1970: time)
        case .work(let event): return Date(timeIntervalSince1970: event.start)
        }
    }
}

/// What Trace has of one day, and how much of it goes among the day's moments.
public struct YapAmbientTraceDay: Equatable, Sendable {
    public var events: [YapTraceEvent]
    public var showsPlacesInAll: Bool
    public var showsWorkInAll: Bool

    public init(events: [YapTraceEvent], showsPlacesInAll: Bool = true, showsWorkInAll: Bool = false) {
        self.events = events
        self.showsPlacesInAll = showsPlacesInAll
        self.showsWorkInAll = showsWorkInAll
    }

    /// Spans of work and what this iPhone made. Places are where those were.
    public var count: Int { events.lazy.filter { $0.kind != .place }.count }
}

// MARK: - Building It

public enum YapAmbientTimeline {
    /// Two things this far apart, or further, have a quiet row between them. Ten minutes:
    /// the silence that ends an Ambient moment (`YapLocalVibesBuilder.sessionGap`), so
    /// wherever the timeline starts a new moment for the quiet, it says the quiet as well.
    /// It was fifteen, and a gap of ten to fourteen minutes split the moment and said nothing.
    public static let quietGap: TimeInterval = 10 * 60
    /// A mark made this close to a moment belongs to it.
    public static let bookmarkSlack: TimeInterval = 90
    public static let headlineLength = 72
    public static let previewLength = 220
    public static let openLoopLimit = 3

    /// Every day that has something in it, newest first.
    ///
    /// - Parameters:
    ///   - savedItems: what was shared into Yap (`YapShareTimelineProjector.cards`), redacted
    ///     already under Privacy Lock.
    ///   - sessions: the meetings recorded on this iPhone, for their titles.
    ///   - recordingMeeting: the meeting being recorded right now, so its row says so.
    public static func days(
        turns: [YapTranscriptTurn],
        bookmarks: [YapMomentBookmark] = [],
        visualMoments: [YapVisualMoment] = [],
        savedItems: [YapShareTimelineCard] = [],
        sessions: [YapMeetingSession] = [],
        recordingMeeting: UUID? = nil,
        calendar: Calendar = .current
    ) -> [YapAmbientDay] {
        var byDay: [String: [YapAmbientTimelineItem]] = [:]
        func add(_ item: YapAmbientTimelineItem) {
            byDay[YapVibesDates.dayKey(for: item.start, calendar: calendar), default: []].append(item)
        }

        let titles = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var episodes: [YapAmbientEpisode] = []
        // A sentence the Mac and this iPhone both heard is read once. A meeting recorded here
        // is a marker and not its words, so it keeps all of its turns, and its place.
        let told = turns.withoutOneRoomDuplicates
        let toldIDs = Set(told.map(\.id))
        let recorded = turns.filter { $0.source == .meeting && $0.sessionId != nil && !toldIDs.contains($0.id) }
        for moment in LocalVibes.moments(in: told + recorded) {
            guard let first = moment.turns.first, let last = moment.turns.last else { continue }
            if moment.isAmbient {
                episodes.append(episode(of: moment.turns))
            } else {
                let session = moment.sessionId.flatMap { titles[$0] }
                let name = session?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                add(.meeting(YapAmbientMeetingMarker(
                    id: YapMeetingLibrary.localID(moment.sessionId ?? first.id),
                    title: name.isEmpty ? "Meeting" : name,
                    start: session?.startedAt ?? first.timestamp,
                    end: session?.endedAt ?? last.timestamp,
                    turnCount: moment.turns.count,
                    isRecording: moment.sessionId != nil && moment.sessionId == recordingMeeting
                )))
            }
        }

        // A mark goes to the moment it was made in, or the one nearest to it within reach.
        var loose: [YapMomentBookmark] = []
        for bookmark in bookmarks where bookmark.source == .ambient {
            let reach = episodes.enumerated().compactMap { index, episode -> (Int, TimeInterval)? in
                let from = episode.start.addingTimeInterval(-bookmarkSlack)
                let until = episode.end.addingTimeInterval(bookmarkSlack)
                guard bookmark.timestamp >= from, bookmark.timestamp <= until else { return nil }
                let middle = episode.start.addingTimeInterval(episode.durationSeconds / 2)
                return (index, abs(bookmark.timestamp.timeIntervalSince(middle)))
            }
            if let nearest = reach.min(by: { $0.1 < $1.1 }) {
                episodes[nearest.0].bookmarks.append(bookmark)
            } else {
                loose.append(bookmark)
            }
        }
        episodes.forEach { add(.episode($0)) }
        loose.forEach { add(.bookmark($0)) }
        visualMoments.forEach { add(.visual($0)) }
        savedItems.forEach { add(.saved($0)) }

        return byDay.keys.sorted(by: >).map { key in
            YapAmbientDay(key: key, items: withQuietGaps(byDay[key] ?? []))
        }
    }

    /// One moment from the turns of one stretch, oldest first.
    public static func episode(of turns: [YapTranscriptTurn]) -> YapAmbientEpisode {
        let sorted = turns.sorted { $0.timestamp < $1.timestamp }
        let first = sorted.first
        let start = first?.timestamp ?? Date(timeIntervalSince1970: 0)
        let lastWords = sorted.last.map { YapLocalVibesBuilder.wordCount($0.text) } ?? 0
        // The last turn takes as long as its words do: a moment of one sentence is not 0s.
        let end = (sorted.last?.timestamp ?? start)
            .addingTimeInterval(Double(lastWords) / YapLocalVibesBuilder.wordsPerSecond)

        var speakers: [String] = []
        var seen = Set<String>()
        var moods = MoodTally()
        var words = 0
        for turn in sorted {
            if seen.insert(YapSpeakerPalette.normalized(turn.speaker)).inserted { speakers.append(turn.speaker) }
            if let tag = turn.moodTag { moods.add(YapVibeMood(tag)) }
            words += YapLocalVibesBuilder.wordCount(turn.text)
        }

        var openLoops: [String] = []
        var decisions: [String] = []
        for (index, turn) in sorted.enumerated() {
            let intents = YapTurnIntentReader.intents(of: turn)
            if intents.contains(.action) {
                openLoops.append(YapTurnIntentReader.line(turn.text))
            } else if intents.contains(.question), index == sorted.count - 1 {
                // Asked last, so nobody answered it here.
                openLoops.append(YapTurnIntentReader.line(turn.text))
            }
            if intents.contains(.decision) {
                decisions.append(YapTurnIntentReader.line(turn.text))
            }
        }

        let lead = headlineTurn(in: sorted)
        let rest = sorted.filter { $0.id != lead?.id }.map(\.text).joined(separator: " ")
        return YapAmbientEpisode(
            id: "episode-" + (first?.id.uuidString.lowercased() ?? "empty"),
            turns: sorted,
            start: start,
            end: end,
            speakers: speakers,
            wordCount: words,
            dominantMood: moods.dominant,
            headline: lead.map { YapTurnIntentReader.line($0.text, limit: headlineLength) } ?? "",
            preview: YapLocalVibesBuilder.line(rest, limit: previewLength),
            openLoops: Array(openLoops.prefix(openLoopLimit)),
            decisions: Array(decisions.prefix(openLoopLimit)),
            bookmarks: []
        )
    }

    /// The turn a moment is named after: the first decision or key point in it, or else the
    /// first thing said that is a sentence and not an "okay".
    private static func headlineTurn(in turns: [YapTranscriptTurn]) -> YapTranscriptTurn? {
        if let tagged = turns.first(where: { turn in
            turn.soundTags.contains { $0 == .decision || $0 == .focus }
        }) {
            return tagged
        }
        return turns.first { YapLocalVibesBuilder.wordCount($0.text) >= 4 } ?? turns.first
    }

    /// Newest first, with a quiet row wherever two neighbours are `quietGap` apart or more.
    static func withQuietGaps(_ items: [YapAmbientTimelineItem]) -> [YapAmbientTimelineItem] {
        let sorted = items.sorted { $0.start != $1.start ? $0.start > $1.start : $0.id < $1.id }
        var out: [YapAmbientTimelineItem] = []
        for (index, item) in sorted.enumerated() {
            out.append(item)
            guard index + 1 < sorted.count else { continue }
            let older = sorted[index + 1]
            if item.start.timeIntervalSince(older.end) >= quietGap {
                out.append(.quiet(YapAmbientQuietGap(start: older.end, end: item.start)))
            }
        }
        return out
    }

    /// What the day's filter shows. Quiet rows only make sense in the whole day.
    public static func filtered(_ items: [YapAmbientTimelineItem], by filter: YapAmbientFilter) -> [YapAmbientTimelineItem] {
        switch filter {
        case .all:
            return items
        case .bookmarked:
            return items.filter { item in
                switch item {
                case .episode(let episode): return !episode.bookmarks.isEmpty
                case .bookmark: return true
                default: return false
                }
            }
        case .visuals:
            return items.filter(\.isPicture)
        // What Trace has is not an item of the day: `traceRows`.
        case .activity:
            return []
        }
    }

    // MARK: Ambient Trace

    /// What Trace has, by day.
    ///
    /// None at all under Privacy Lock, as with gaps: this is the only way it gets to the Ambient tab.
    public static func traceByDay(
        _ events: [YapTraceEvent],
        isPrivacyLocked: Bool,
        showsPlacesInAll: Bool = true,
        showsWorkInAll: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [String: YapAmbientTraceDay] {
        guard !isPrivacyLocked else { return [:] }
        var days: [String: [YapTraceEvent]] = [:]
        for event in events {
            var day = calendar.dateInterval(of: .day, for: Date(timeIntervalSince1970: event.start))
            // A stay is on every day it reaches into. Everything else is on the day it began.
            let end = event.kind == .place ? event.end ?? now.timeIntervalSince1970 : event.start
            while let current = day {
                days[YapVibesDates.dayKey(for: current.start, calendar: calendar), default: []].append(event)
                guard current.end.timeIntervalSince1970 < end else { break }
                day = calendar.dateInterval(of: .day, for: current.end)
            }
        }
        return days.mapValues {
            YapAmbientTraceDay(events: $0, showsPlacesInAll: showsPlacesInAll, showsWorkInAll: showsWorkInAll)
        }
    }

    /// The Activity list of a day: places, and under each what was done there, newest first.
    static func activityRows(_ trace: YapAmbientTraceDay) -> [YapAmbientTimelineRow] {
        YapTraceCoalescer.sections(trace.events).flatMap { section -> [YapAmbientTimelineRow] in
            let head = section.stay.map { [YapAmbientTimelineRow.trace(.place($0, section: section.id))] } ?? []
            return head + section.rows.map { .trace(.work($0)) }
        }
    }

    /// `rows` with the day's arrivals and departures, and its work if that is wanted, where they were.
    static func rows(_ rows: [YapAmbientTimelineRow], with trace: YapAmbientTraceDay, on day: DateInterval) -> [YapAmbientTimelineRow] {
        var added: [YapAmbientTraceRow] = []
        if trace.showsPlacesInAll {
            for stay in YapTraceCoalescer.stays(trace.events) where stay.precision != .desk {
                added.append(.arrived(stay))
                if let end = stay.end { added.append(.left(stay, at: end)) }
            }
        }
        if trace.showsWorkInAll { added += trace.events.filter { $0.kind == .work }.map(YapAmbientTraceRow.work) }
        // A stay that began the day before did not begin today.
        added = added.filter { day.contains($0.start) }.sorted { $0.start != $1.start ? $0.start > $1.start : $0.id < $1.id }
        guard !added.isEmpty else { return rows }
        func start(_ row: YapAmbientTimelineRow) -> Date {
            switch row {
            case .item(let item): return item.start
            case .gap(let gap): return gap.startDate
            case .trace(let row): return row.start
            }
        }
        var out: [YapAmbientTimelineRow] = []
        out.reserveCapacity(rows.count + added.count)
        var next = 0
        for row in rows {
            while next < added.count, added[next].start >= start(row) {
                out.append(.trace(added[next]))
                next += 1
            }
            out.append(row)
        }
        return out + added[next...].map(YapAmbientTimelineRow.trace)
    }

    /// The gaps of each day, by the day they began on, like everything else here.
    ///
    /// None at all under Privacy Lock: when somebody was on a call is theirs to know. This is
    /// the only way gaps get to the Ambient tab, so nothing there has to ask again.
    public static func gapsByDay(
        _ gaps: [YapTimelineGapSpan],
        isPrivacyLocked: Bool,
        calendar: Calendar = .current
    ) -> [String: [YapTimelineGapSpan]] {
        guard !isPrivacyLocked else { return [:] }
        return Dictionary(grouping: gaps) { YapVibesDates.dayKey(for: $0.startDate, calendar: calendar) }
    }

    /// The rail of one day: its items as the filter shows them, newest first, and with
    /// nothing filtered away its gaps between them, where they began.
    ///
    /// A quiet row says nothing was saved. Where gaps already say why, and leave less than
    /// `quietGap` of it unexplained, it would only say the same silence twice, and is left out.
    ///
    /// Not for a page being drawn: `YapAmbientTimelineSnapshot` has the rows ready. The gaps are
    /// put in order once, and from there both lists are walked once from the top.
    public static func rows(
        _ items: [YapAmbientTimelineItem],
        gaps: [YapTimelineGapSpan],
        filter: YapAmbientFilter = .all
    ) -> [YapAmbientTimelineRow] {
        let shown = filtered(items, by: filter)
        guard filter == .all, !gaps.isEmpty else { return shown.map(YapAmbientTimelineRow.item) }

        var rows: [YapAmbientTimelineRow] = []
        rows.reserveCapacity(shown.count + gaps.count)
        let newestFirst = gaps.sorted { $0.startDate > $1.startDate }
        var gapIndex = 0
        var explained = ExplainedTime(newestFirst: newestFirst)
        for item in shown {
            while gapIndex < newestFirst.count, newestFirst[gapIndex].startDate >= item.start {
                rows.append(.gap(newestFirst[gapIndex]))
                gapIndex += 1
            }
            if case .quiet(let quiet) = item {
                let seconds = explained.seconds(in: quiet)
                if seconds > 0, quiet.durationSeconds - seconds < quietGap { continue }
            }
            rows.append(.item(item))
        }
        rows.append(contentsOf: newestFirst[gapIndex...].map(YapAmbientTimelineRow.gap))
        return rows
    }

    /// How much of each quiet stretch gaps account for. The stretches have to be asked about
    /// newest first, as a day has them: no gap is then gone past twice.
    private struct ExplainedTime {
        /// Newest first. Gaps that overlap are one stretch here, so no second counts twice.
        private var stretches: [(start: Date, end: Date)] = []
        private var index = 0

        init(newestFirst gaps: [YapTimelineGapSpan]) {
            for gap in gaps {
                // It began before all of these, and may reach over several of them.
                var end = gap.endDate
                while let last = stretches.last, last.start <= end {
                    end = max(end, last.end)
                    stretches.removeLast()
                }
                stretches.append((gap.startDate, end))
            }
        }

        mutating func seconds(in quiet: YapAmbientQuietGap) -> TimeInterval {
            while index < stretches.count, stretches[index].start >= quiet.end { index += 1 }
            var sum: TimeInterval = 0
            while index < stretches.count, stretches[index].end > quiet.start {
                let (start, end) = stretches[index]
                sum += min(end, quiet.end).timeIntervalSince(max(start, quiet.start))
                // One that began before this stretch may account for the one before it as well.
                guard start >= quiet.start else { break }
                index += 1
            }
            return sum
        }
    }

    /// Moments, meetings and photos whose words contain `query`. Nothing is matched under
    /// an empty query: the caller shows the day as it is.
    ///
    /// With `trace`, `redaction at the office` also finds what was said about redaction while there.
    /// With `tags` (`YapShelfTags.words`, by the moment's id) a moment is found by those too.
    public static func search(
        _ items: [YapAmbientTimelineItem], for query: String, trace: [YapTraceEvent] = [], tags: [String: [String]] = [:]
    ) -> [YapAmbientTimelineItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        if let during = trace.isEmpty ? nil : YapTraceCoalescer.search(needle, in: trace) {
            let words = during.rest.split(separator: " ").map(String.init)
            let found = items.filter { item in
                guard !item.isQuiet else { return false }
                let from = item.start.timeIntervalSince1970
                let span = from...max(from, item.end.timeIntervalSince1970)
                return during.spans.contains { $0.overlaps(span) } && words.allSatisfy { !search([item], for: $0, tags: tags).isEmpty }
            }
            // And whatever has the words as they were typed.
            let ids = Set(found.map(\.id))
            let typed = Set(search(items, for: needle, tags: tags).map(\.id))
            return items.filter { ids.contains($0.id) || typed.contains($0.id) }
        }
        func has(_ text: String?) -> Bool {
            text?.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return items.filter { item in
            switch item {
            case .episode(let episode):
                return has(episode.headline) || episode.turns.contains { has($0.text) || has($0.speaker) }
                    || (tags[episode.id] ?? []).contains(where: has)
            case .meeting(let meeting):
                return has(meeting.title)
            case .visual(let moment):
                return has(moment.caption) || has(moment.ocrText) || has(moment.kind.displayLabel)
            case .saved(let card):
                return card.contains(needle)
            case .bookmark, .quiet:
                return false
            }
        }
    }
}

public enum YapAmbientFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case bookmarked = "Bookmarked"
    case visuals = "Visuals"
    case activity = "Activity"

    public var id: String { rawValue }
}
