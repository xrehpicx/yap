import Foundation

// The Ambient timeline as a page of a journal: what a day's rows are drawn as. Photos taken close
// together are one block, a silence under an hour is only the space between two cards, and whatever
// else there is to say about a stretch without anything in it is one line.
//
// All of it is worked out with the snapshot (`YapAmbientTimelineSnapshot`), never while drawing.

// MARK: - Blocks

public enum YapAmbientJournalBlock: Identifiable, Equatable, Sendable {
    case moment(YapAmbientEpisode)
    /// Oldest first, which is the order the viewer goes through them. Never empty.
    case photos([YapVisualMoment])
    case meeting(YapAmbientMeetingMarker)
    case saved(YapShareTimelineCard)
    case mark(YapMomentBookmark)
    case interlude(YapAmbientInterlude)
    /// In Activity, and in All when work is wanted there.
    case trace(YapAmbientTraceRow)

    /// One thing has the id it has everywhere else. A group of photos is named after its oldest, which
    /// stays the same while newer ones join it.
    public var id: String {
        switch self {
        case .photos(let moments): return "photos-" + (moments.first?.id.uuidString ?? "none")
        case .interlude(let interlude): return interlude.id
        case .trace(let row): return row.id
        case .moment, .meeting, .saved, .mark: return item?.id ?? ""
        }
    }

    /// What it is, when it is one thing that was kept.
    public var item: YapAmbientTimelineItem? {
        switch self {
        case .moment(let episode): return .episode(episode)
        case .photos(let moments): return moments.count == 1 ? .visual(moments[0]) : nil
        case .meeting(let meeting): return .meeting(meeting)
        case .saved(let card): return .saved(card)
        case .mark(let bookmark): return .bookmark(bookmark)
        case .interlude, .trace: return nil
        }
    }

    /// It says something about the day, and is not something that was kept from it.
    public var isAside: Bool {
        switch self {
        case .interlude, .trace: return true
        case .moment, .photos, .meeting, .saved, .mark: return false
        }
    }

    /// Photos and clips taken in Yap, which the wall of them has.
    public var isTakenInYap: Bool {
        if case .photos = self { return true }
        return false
    }

    /// A meeting has a title of its own under the lock. Of everything else not even the time is shown.
    public var isShownUnderPrivacyLock: Bool {
        if case .meeting = self { return true }
        return false
    }
}

// MARK: - Interludes

/// What there is to say about a stretch between two things that were kept: where this was, why nothing
/// was recorded, or that it was quiet for an hour or more. Two parts at most.
public struct YapAmbientInterlude: Identifiable, Equatable, Sendable {
    public enum Part: Equatable, Sendable {
        case arrived(String, at: Date)
        case left(String, at: Date)
        case notRecorded(YapRecordingPauseReason, seconds: Double)
        case quiet(seconds: Double)

        /// `Arrived at Office · 9:14 AM`, `On a call · 12 min`, `2 hr quiet`.
        public func text(time: (Date) -> String) -> String {
            switch self {
            case .arrived(let place, let date): return "Arrived at \(place) · \(time(date))"
            case .left(let place, let date): return "Left \(place) · \(time(date))"
            case .notRecorded(let reason, let seconds): return "\(reason.gapTitle) · \(YapEditorialFormat.duration(seconds))"
            case .quiet(let seconds): return "\(YapEditorialFormat.duration(seconds)) quiet"
            }
        }

        func spoken(time: (Date) -> String) -> String {
            switch self {
            case .arrived(let place, let date): return "Arrived at \(place) at \(time(date))"
            case .left(let place, let date): return "Left \(place) at \(time(date))"
            case .notRecorded(let reason, let seconds):
                return "Not recorded. \(reason.gapTitle), \(YapEditorialFormat.duration(seconds))"
            case .quiet(let seconds): return "\(YapAmbientJournal.spokenDuration(seconds)) quiet, nothing saved"
            }
        }
    }

    public let id: String
    /// Never empty.
    public let parts: [Part]

    public func text(time: (Date) -> String) -> String {
        parts.map { $0.text(time: time) }.joined(separator: " · ")
    }

    /// For VoiceOver, in full.
    public func accessibilityText(time: (Date) -> String) -> String {
        parts.map { $0.spoken(time: time) }.joined(separator: ". ")
    }

    /// Only that nothing was saved, without a reason.
    public var isQuiet: Bool {
        parts.allSatisfy { if case .quiet = $0 { return true } else { return false } }
    }

    /// `rows` hold nothing that was kept, newest first. `nil` when there is nothing worth a line.
    init?(_ rows: [YapAmbientTimelineRow]) {
        guard let first = rows.first else { return nil }
        var places: [Part] = []
        var gaps: [YapTimelineGapSpan] = []
        var quiet: Double = 0
        for row in rows {
            switch row {
            case .trace(.arrived(let stay)): places.append(.arrived(stay.label, at: Date(timeIntervalSince1970: stay.start)))
            case .trace(.left(let stay, let end)): places.append(.left(stay.label, at: Date(timeIntervalSince1970: end)))
            case .gap(let gap): gaps.append(gap)
            case .item(.quiet(let gap)): if gap.durationSeconds.isFinite { quiet = max(quiet, gap.durationSeconds) }
            case .item, .trace: break
            }
        }
        // The two latest places, in the order they were come to.
        var parts = Array(places.prefix(Self.partLimit).reversed())
        let reasons = Self.reasons(gaps)
        parts += reasons
        if reasons.isEmpty, quiet >= YapAmbientJournal.quietWorthALine { parts.append(.quiet(seconds: quiet)) }
        guard !parts.isEmpty else { return nil }
        id = "interlude-" + first.id
        self.parts = Array(parts.prefix(Self.partLimit))
    }

    static let partLimit = 2

    /// Each reason once, the longest first. Minutes that two gaps share count once.
    private static func reasons(_ gaps: [YapTimelineGapSpan]) -> [Part] {
        var seconds: [YapRecordingPauseReason: Double] = [:]
        for (reason, spans) in Dictionary(grouping: gaps, by: \.reason) {
            var reached = Date.distantPast
            for span in spans.sorted(by: { $0.startDate < $1.startDate }) {
                seconds[reason, default: 0] += max(0, span.endDate.timeIntervalSince(max(span.startDate, reached)))
                reached = max(reached, span.endDate)
            }
        }
        return seconds
            // A gap that ends where it began, or before, has nothing to say.
            .filter { $0.value > 0 }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.rawValue < $1.key.rawValue }
            .map { .notRecorded($0.key, seconds: $0.value) }
    }
}

private extension YapAmbientTraceRow {
    /// Coming to a place or leaving it, which goes into an interlude.
    var isMove: Bool {
        switch self {
        case .arrived, .left: return true
        case .place, .work: return false
        }
    }
}

// MARK: - Building It

public enum YapAmbientJournal {
    /// Photos no further apart than this are one group.
    public static let photoGap: TimeInterval = 10 * 60
    /// A shorter silence is only the space between two cards.
    public static let quietWorthALine: TimeInterval = 60 * 60
    /// The same person going on after a longer pause than this is named again.
    public static let runGap: TimeInterval = 2 * 60
    /// How long the transcript goes on before it says again what time it is. Nobody's run is longer.
    public static let runTimeGap: TimeInterval = 5 * 60
    /// How many turns are one run at most, so that an hour of one person is not one row.
    public static let runTurns = 10

    /// `rows` of one day as blocks, newest first as they are.
    public static func blocks(_ rows: [YapAmbientTimelineRow]) -> [YapAmbientJournalBlock] {
        var blocks: [YapAmbientJournalBlock] = []
        blocks.reserveCapacity(rows.count)
        var photos: [YapVisualMoment] = []
        var asides: [YapAmbientTimelineRow] = []

        // One line at most for everything between two things that were kept, and under it what was worked
        // on, when All has that. What was between two photos of a group comes after the group.
        func endStretch() {
            // In order also when the clock was set back between two of them.
            if !photos.isEmpty { blocks.append(.photos(photos.reversed().sorted { $0.capturedAt < $1.capturedAt })) }
            if let interlude = YapAmbientInterlude(asides) { blocks.append(.interlude(interlude)) }
            for case .trace(let row) in asides where !row.isMove { blocks.append(.trace(row)) }
            photos = []
            asides = []
        }

        for row in rows {
            switch row {
            case .gap, .item(.quiet), .trace:
                asides.append(row)
            case .item(.visual(let moment)):
                let goesOn = photos.last.map { abs($0.capturedAt.timeIntervalSince(moment.capturedAt)) <= photoGap } ?? false
                if !goesOn { endStretch() }
                photos.append(moment)
            case .item(let item):
                endStretch()
                switch item {
                case .episode(let episode): blocks.append(.moment(episode))
                case .meeting(let meeting): blocks.append(.meeting(meeting))
                case .saved(let card): blocks.append(.saved(card))
                case .bookmark(let bookmark): blocks.append(.mark(bookmark))
                case .visual, .quiet: break
                }
            }
        }
        endStretch()
        return blocks
    }

    /// Which block each thing that was kept is in, by the thing's own id.
    static func places(in blocks: [YapAmbientJournalBlock]) -> [String: String] {
        var places: [String: String] = [:]
        for block in blocks {
            if case .photos(let moments) = block {
                for moment in moments { places[YapAmbientTimelineItem.visual(moment).id] = block.id }
            } else if let item = block.item {
                places[item.id] = block.id
            }
        }
        return places
    }

    /// The photo each day is known by, by `yyyy-MM-dd`: the one picked as its Vibes cover, or else the
    /// first photo that was taken. A clip stands for a day without photos, and a moment behind a lock of
    /// its own only for a day without either: neither is ever a cover, whatever its record says. Not to be
    /// asked for under Privacy Lock.
    public static func dayPhotos(_ moments: [YapVisualMoment], calendar: Calendar) -> [String: YapVisualMoment] {
        func rank(_ moment: YapVisualMoment) -> Int {
            if moment.isLocked { return 0 }
            if moment.isVideo { return 1 }
            return moment.useAsDayCover ? 3 : 2
        }
        var photos: [String: YapVisualMoment] = [:]
        for moment in moments {
            let key = YapVibesDates.dayKey(for: moment.capturedAt, calendar: calendar)
            guard let known = photos[key] else {
                photos[key] = moment
                continue
            }
            let isBetter = rank(moment) == rank(known)
                ? moment.capturedAt < known.capturedAt : rank(moment) > rank(known)
            if isBetter { photos[key] = moment }
        }
        return photos
    }

    // MARK: Words

    /// "2 hours 5 minutes".
    static func spokenDuration(_ seconds: Double) -> String {
        let minutes = Int((max(0, seconds.isFinite ? seconds : 0) / 60).rounded())
        let hours = minutes / 60
        let rest = minutes % 60
        var parts: [String] = []
        if hours > 0 { parts.append(YapEditorialFormat.count(hours, "hour")) }
        if rest > 0 || hours == 0 { parts.append(YapEditorialFormat.count(rest, "minute")) }
        return parts.joined(separator: " ")
    }

    /// The transcript as it is read: neighbouring turns of one person together, under their name once.
    /// Somebody who goes on and on is several runs, each a few minutes long at most.
    public static func speakerRuns(of turns: [YapTranscriptTurn]) -> [YapAmbientSpeakerRun] {
        var runs: [YapAmbientSpeakerRun] = []
        var lastTime: Date?
        for turn in turns {
            var goesOn = false
            if let run = runs.last, let last = run.turns.last,
               YapSpeakerPalette.normalized(run.speaker) == YapSpeakerPalette.normalized(turn.speaker),
               turn.timestamp.timeIntervalSince(last.timestamp) < runGap
            {
                if run.turns.count < runTurns, turn.timestamp.timeIntervalSince(run.turns[0].timestamp) < runTimeGap {
                    runs[runs.count - 1].turns.append(turn)
                    continue
                }
                goesOn = true
            }
            let saysTime = lastTime.map { turn.timestamp.timeIntervalSince($0) >= runTimeGap } ?? true
            if saysTime { lastTime = turn.timestamp }
            runs.append(YapAmbientSpeakerRun(speaker: turn.speaker, turns: [turn], time: saysTime ? turn.timestamp : nil, goesOn: goesOn))
        }
        return runs
    }
}

/// What one person said in one go.
public struct YapAmbientSpeakerRun: Identifiable, Equatable, Sendable {
    public var speaker: String
    /// Oldest first, never empty.
    public var turns: [YapTranscriptTurn]
    /// Beside the name, on the first run and then every five minutes or so.
    public var time: Date?
    /// The same person is still speaking, without a pause: the run before is only long enough. The name
    /// is said again when there is a time to go with it.
    public var goesOn = false

    public var id: UUID { turns[0].id }
}

public extension YapAmbientEpisode {
    /// "Shyam, Maya · 12 min". Names nobody gave are only counted, and not above four: more than that is
    /// mostly the same few people heard badly.
    var journalMeta: String {
        let length = YapEditorialFormat.duration(durationSeconds)
        if let names = YapEditorialFormat.namedSpeakers(speakers) { return "\(names) · \(length)" }
        guard !speakers.isEmpty else { return length }
        return "\(speakers.count >= 5 ? "Several voices" : YapEditorialFormat.count(speakers.count, "voice")) · \(length)"
    }
}

// MARK: - The Day in a Line

/// A piece of a day's summary. The nouns are drawn stronger than the words between them.
public struct YapJournalSummaryPart: Equatable, Sendable {
    public let text: String
    public let isStrong: Bool

    public init(_ text: String, isStrong: Bool = false) {
        self.text = text
        self.isStrong = isStrong
    }
}

public extension YapAmbientDay {
    /// "4 moments with Shyam, 1 meeting and 4 photos", in parts. It names at most two people somebody
    /// has named, never the user, and never counts voices without a name. Empty for a day with nothing in it.
    var journalSummary: [YapJournalSummaryPart] {
        var counts: [[YapJournalSummaryPart]] = []
        /// "with Shyam and Maya and 4 photos" would have the photos be one of them.
        var listsPeople = false
        if momentCount > 0 {
            var moments = [YapJournalSummaryPart(YapEditorialFormat.count(momentCount, "moment"), isStrong: true)]
            let named = people.filter { !YapEditorialFormat.isGenericSpeaker($0) && !YapSpeakerPalette.isYou($0) }
            if let first = named.first {
                moments += [YapJournalSummaryPart(" with "), YapJournalSummaryPart(first, isStrong: true)]
                if named.count > 1 {
                    listsPeople = true
                    moments += [
                        YapJournalSummaryPart(named.count > 2 ? ", " : " and "),
                        YapJournalSummaryPart(named[1], isStrong: true),
                    ]
                }
                if named.count > 2 { moments.append(YapJournalSummaryPart(" and others")) }
            }
            counts.append(moments)
        }
        func add(_ count: Int, _ singular: String, _ plural: String? = nil) {
            guard count > 0 else { return }
            counts.append([YapJournalSummaryPart(YapEditorialFormat.count(count, singular, plural), isStrong: true)])
        }
        var meetings = 0, marks = 0
        for item in items {
            if case .meeting = item { meetings += 1 }
            if case .bookmark = item { marks += 1 }
        }
        add(meetings, "meeting")
        add(visualCount, "photo")
        add(savedCount, "saved item")
        if counts.isEmpty { add(marks, "mark") }

        var parts: [YapJournalSummaryPart] = []
        for (index, count) in counts.enumerated() {
            if index > 0 {
                let and = index == 1 && listsPeople ? ", and " : " and "
                parts.append(YapJournalSummaryPart(index == counts.count - 1 ? and : ", "))
            }
            parts += count
        }
        return parts
    }

    /// The same, to be read out.
    var journalSummaryText: String {
        journalSummary.map(\.text).joined()
    }
}

// MARK: - Photos Together

/// Where the photos of a group are in it. The shapes are fixed: a photo's own is not known until it is
/// decoded, and by then the page would jump.
public enum YapPhotoCollage {
    public static let gap = 3.0

    /// How many of a group are seen. The last of them says how many more there are.
    public static func shown(of count: Int) -> Int { min(max(0, count), 4) }

    /// Width over height of the whole group.
    public static func aspect(count: Int) -> Double {
        switch count {
        case ...1: return 4.0 / 3
        case 2: return 2
        case 3: return 350.0 / 236
        case 4: return 3.0 / 2
        // One at 16:10 with three squares under it.
        default: return 1 / (10.0 / 16 + 1.0 / 3)
        }
    }

    /// One place for each photo that is seen. Together with the gaps they fill `size`.
    public static func tiles(count: Int, in size: CGSize) -> [CGRect] {
        let width = size.width, height = size.height
        guard width > 0, height > 0, count > 0 else { return [] }
        switch count {
        case 1:
            return [CGRect(origin: .zero, size: size)]
        case 2:
            let side = (width - gap) / 2
            return [0, side + gap].map { CGRect(x: $0, y: 0, width: side, height: height) }
        case 3:
            let small = (width - gap) / 3, large = width - gap - small, half = (height - gap) / 2
            return [
                CGRect(x: 0, y: 0, width: large, height: height),
                CGRect(x: large + gap, y: 0, width: small, height: half),
                CGRect(x: large + gap, y: half + gap, width: small, height: half),
            ]
        case 4:
            let across = (width - gap) / 2, down = (height - gap) / 2
            return [0, down + gap].flatMap { y in
                [0, across + gap].map { CGRect(x: $0, y: y, width: across, height: down) }
            }
        default:
            let side = (width - 2 * gap) / 3, top = height - gap - side
            return [CGRect(x: 0, y: 0, width: width, height: top)] + (0..<3).map {
                CGRect(x: Double($0) * (side + gap), y: top + gap, width: side, height: side)
            }
        }
    }
}

// MARK: - Weeks & Months

/// The first and the last day there are weeks and months for, as `yyyy-MM-dd`.
public struct YapAmbientDaySpan: Equatable, Sendable {
    public let first: String
    public let last: String

    static let yearsBack = 10

    /// The week the strip is on: the one `day` is in, or today's for a day the span does not reach.
    public func week(showing day: String, today: String, calendar: Calendar = .current) -> String? {
        YapAmbientWeek.id(holding: day >= first && day <= last ? day : today, calendar: calendar)
    }
}

/// Seven days of the strip over the timeline.
public struct YapAmbientWeek: Identifiable, Equatable, Sendable {
    /// Its first day, `yyyy-MM-dd`.
    public let id: String
    let start: Date
    let calendar: Calendar

    /// `yyyy-MM-dd`, in order.
    public var days: [String] {
        (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
            .map { YapVibesDates.dayKey(for: $0, calendar: calendar) }
    }

    init(holding date: Date, calendar: Calendar) {
        let past = (calendar.component(.weekday, from: date) - calendar.firstWeekday + 7) % 7
        self.init(start: calendar.date(byAdding: .day, value: -past, to: date) ?? date, calendar: calendar)
    }

    private init(start: Date, calendar: Calendar) {
        self.start = start
        self.calendar = calendar
        id = YapVibesDates.dayKey(for: start, calendar: calendar)
    }

    /// The week `key` is in.
    public static func id(holding key: String, calendar: Calendar = .current) -> String? {
        YapVibesDates.date(fromDayKey: key, calendar: calendar).map { YapAmbientWeek(holding: $0, calendar: calendar).id }
    }

    /// From the week of its first day to the week of its last. None when either is no day.
    public static func weeks(in span: YapAmbientDaySpan, calendar: Calendar) -> [YapAmbientWeek] {
        guard let from = YapVibesDates.date(fromDayKey: span.first, calendar: calendar),
              let to = YapVibesDates.date(fromDayKey: span.last, calendar: calendar) else { return [] }
        var weeks = [YapAmbientWeek(holding: from, calendar: calendar)]
        let end = YapAmbientWeek(holding: to, calendar: calendar).id
        while let week = weeks.last, week.id < end, weeks.count < 1_000,
              let next = calendar.date(byAdding: .day, value: 7, to: week.start)
        {
            weeks.append(YapAmbientWeek(start: next, calendar: calendar))
        }
        return weeks
    }
}

/// A month of the calendar.
public struct YapAmbientMonth: Identifiable, Equatable, Sendable {
    /// `yyyy-MM`.
    public let id: String
    /// Noon of its first day.
    public let start: Date
    /// Seven to a row. `nil` before the first of the month and after its last day.
    public let weeks: [[String?]]

    /// The month a day is in.
    public static func id(holding key: String) -> String { String(key.prefix(7)) }

    public static func months(in span: YapAmbientDaySpan, calendar: Calendar) -> [YapAmbientMonth] {
        var months: [YapAmbientMonth] = []
        var next = YapVibesDates.date(fromDayKey: id(holding: span.first) + "-01", calendar: calendar)
        let end = id(holding: span.last)
        while let start = next, months.count < 240 {
            let key = id(holding: YapVibesDates.dayKey(for: start, calendar: calendar))
            guard key <= end else { break }
            let blanks = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
            let count = calendar.range(of: .day, in: .month, for: start)?.count ?? 0
            var cells = [String?](repeating: nil, count: blanks)
            cells += (1...max(1, count)).map { String(format: "%@-%02d", key, $0) }
            while cells.count % 7 != 0 { cells.append(nil) }
            months.append(YapAmbientMonth(
                id: key, start: start, weeks: stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<$0 + 7]) }))
            next = calendar.date(byAdding: .month, value: 1, to: start)
        }
        return months
    }
}
