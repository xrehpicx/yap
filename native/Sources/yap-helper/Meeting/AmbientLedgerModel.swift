import CoreGraphics
import Foundation

// MARK: - Ambient, laid out as a ledger with a contact sheet in the middle

/// How the Ambient tab is laid out: the three-column timeline, or the classic hardware deck
/// beside its rail of moments.
enum AmbientLayoutMode: String, CaseIterable, Identifiable {
    case timeline
    case deck

    static let storageKey = "yap.ambient.layout"

    var id: String { rawValue }
    var title: String { self == .timeline ? "Timeline" : "Deck" }
    var symbol: String { self == .timeline ? "square.grid.2x2" : "dial.medium" }

    static func resolve(_ raw: String) -> AmbientLayoutMode { AmbientLayoutMode(rawValue: raw) ?? .timeline }
}

/// What the timeline shows. `saved` spans every day; the others are the day in view.
enum AmbientLedgerKind: String, CaseIterable, Identifiable {
    case all, visuals, meetings, activity, saved

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .visuals: return "Visuals"
        case .meetings: return "Meetings"
        case .activity: return "Activity"
        case .saved: return "Saved"
        }
    }

    var symbol: String {
        switch self {
        case .all: return "list.bullet"
        case .visuals: return "photo.on.rectangle"
        case .meetings: return "person.2"
        case .activity: return "macwindow.on.rectangle"
        case .saved: return "bookmark"
        }
    }
}

/// The widths of the three columns in a pane. The rail leaves first; the inspector always stays,
/// since it holds what is open and the live controls.
struct AmbientLedgerMetrics: Equatable {
    /// Below this the rail folds away and opens from a button instead.
    static let railThreshold: CGFloat = 760

    var railWidth: CGFloat
    var inspectorWidth: CGFloat
    var canvasWidth: CGFloat
    /// The pane is too narrow for the rail, whatever the user chose.
    var railForcedAway: Bool
    var margin: CGFloat
    /// Every card and picture on a row of the contact sheet is this tall.
    var cardHeight: CGFloat

    var showsRail: Bool { railWidth > 0 }

    static func resolve(width: CGFloat, railFolded: Bool = false) -> AmbientLedgerMetrics {
        func ramp(_ low: CGFloat, _ high: CGFloat, from a: CGFloat, to b: CGFloat) -> CGFloat {
            (low + (high - low) * min(1, max(0, (width - a) / (b - a)))).rounded()
        }
        let forced = width < railThreshold
        let rail = forced || railFolded ? 0 : ramp(186, 205, from: railThreshold, to: 1040)
        let inspector = ramp(250, 275, from: 860, to: 1200)
        let canvas = max(0, width - rail - inspector)
        return AmbientLedgerMetrics(
            railWidth: rail, inspectorWidth: inspector, canvasWidth: canvas, railForcedAway: forced,
            margin: canvas < 420 ? 14 : 20, cardHeight: canvas < 420 ? 118 : (canvas > 760 ? 138 : 128))
    }
}

// MARK: - Cards

/// One thing on the contact sheet.
enum AmbientLedgerCard: Identifiable, Equatable {
    case moment(AmbientTimelineMoment)
    case meeting(MeetingSessionRecord)
    /// `owner` is the moment that holds it, or nil for one that stands by itself.
    case visual(DeckVisual, owner: String?)
    case cue(AmbientTimelineCue)
    case quote(MeetingMoment, in: AmbientTimelineMoment)
    /// What was worked on in an hour, on one line (`Ambient Trace`).
    case trace(AmbientTraceHour)

    var id: String {
        switch self {
        case .moment(let m): return "m-\(m.id)"
        case .meeting(let r): return "mtg-\(r.id)"
        case .visual(let v, _): return v.id
        case .cue(let c): return "c-\(c.id)"
        case .quote(let q, let m): return "q-\(m.id)-\(q.id)"
        case .trace(let hour): return hour.id
        }
    }

    var start: Date {
        switch self {
        case .moment(let m): return m.start
        case .meeting(let r): return AmbientTimelineStore.meetingSpan(of: r).lowerBound
        case .visual(let v, _): return v.capturedAt
        case .cue(let c): return c.at
        case .quote(let q, let m): return m.start.addingTimeInterval(q.timestampSeconds)
        case .trace(let hour): return hour.start
        }
    }
}

/// The words on a moment's card. A sealed moment that is not unlocked gives up nothing here but
/// when it was and how long it ran.
struct AmbientLedgerMomentFace: Equatable {
    var time: String
    var duration: String
    var isLocked = false
    var isLive = false
    var isSaved = false
    var title = ""
    var snippet = ""
    var people = ""
    var quotes = 0
    var openLoops = 0
    var mood: MeetingEmotion? = nil

    static func locked(_ m: AmbientTimelineMoment) -> AmbientLedgerMomentFace {
        AmbientLedgerMomentFace(
            time: AmbientFormat.time.string(from: m.start), duration: AmbientFormat.duration(m.durationSeconds),
            isLocked: true, title: "Locked moment")
    }
}

/// `Pooja, You +2`: up to two names, then how many more.
enum AmbientLedgerPeople {
    static func line(_ names: [String]) -> String {
        guard names.count > 2 else { return names.joined(separator: ", ") }
        return names.prefix(2).joined(separator: ", ") + " +\(names.count - 2)"
    }
}

// MARK: - Sections (the day, hour by hour)

/// A stretch of the day on the contact sheet: an hour, or a few quiet ones together.
struct AmbientLedgerSection: Identifiable, Equatable {
    /// Named for its earliest card, so a card landing later never makes it a different section.
    let id: String
    let label: String
    /// Newest first.
    let cards: [AmbientLedgerCard]
    /// How long it was quiet after it, when that was long enough to say.
    var quietAfter: TimeInterval? = nil
}

enum AmbientLedgerSections {
    /// A silence worth writing down.
    static let quietFloor: TimeInterval = 45 * 60
    /// A silence that always ends a section, however little is in it.
    static let longQuiet: TimeInterval = 2.5 * 3600

    /// The cards of one kind from a day's items, oldest first. `visuals` gives what may be shown of
    /// a moment: nothing at all for one that is locked. `foldedCues` are heard inside a moment and
    /// shown with it.
    static func cards(
        items: [AmbientTimelineItem], kind: AmbientLedgerKind, foldedCues: Set<String> = [],
        trace: [AmbientTraceHour] = [], visuals: (AmbientTimelineMoment) -> [DeckVisual]
    ) -> [AmbientLedgerCard] {
        // Activity is a list of its own, not cards.
        guard kind != .activity else { return [] }
        var out: [AmbientLedgerCard] = kind == .all ? trace.map(AmbientLedgerCard.trace) : []
        for item in items {
            switch item {
            case .moment(let m):
                if kind == .visuals {
                    out += visuals(m).map { .visual($0, owner: m.id) }
                } else if kind != .meetings {
                    out.append(.moment(m))
                }
            case .meeting(let r):
                if kind == .all || kind == .meetings { out.append(.meeting(r)) }
            case .photo(let p):
                if kind == .all || kind == .visuals { out.append(.visual(.photo(p), owner: nil)) }
            case .attachment(let a):
                if kind == .all || kind == .visuals { out.append(.visual(.attachment(a), owner: nil)) }
            case .cue(let c):
                if kind == .all, !foldedCues.contains(c.id) { out.append(.cue(c)) }
            case .quiet:
                break
            }
        }
        return out.sorted { $0.start != $1.start ? $0.start < $1.start : $0.id < $1.id }
    }

    /// `cards` (oldest first) cut into sections, newest first. A new hour starts a new section once
    /// the one before it can fill a row; a silence starts one sooner. Worked out from the start of
    /// the day, so what has already been laid out stays put as the day goes on.
    static func sections(
        _ cards: [AmbientLedgerCard], quiet: [AmbientQuietGap] = [], calendar: Calendar = .current
    ) -> [AmbientLedgerSection] {
        var groups: [(cards: [AmbientLedgerCard], quietAfter: TimeInterval?)] = []
        for card in cards {
            guard let last = groups.last, let previous = last.cards.last else {
                groups.append(([card], nil))
                continue
            }
            let gap = quiet.filter { $0.start >= last.cards[0].start && $0.end > previous.start && $0.end <= card.start }
                .map(\.durationSeconds).max() ?? 0
            let newHour = !calendar.isDate(previous.start, equalTo: card.start, toGranularity: .hour)
            if gap >= longQuiet || (gap >= quietFloor && last.cards.count >= 2) || (newHour && last.cards.count >= 3) {
                groups[groups.count - 1].quietAfter = gap >= quietFloor ? gap : nil
                groups.append(([card], nil))
            } else {
                groups[groups.count - 1].cards.append(card)
            }
        }
        return groups.reversed().map { group in
            AmbientLedgerSection(
                id: "s-\(group.cards[0].id)",
                label: hours(from: group.cards[0].start, to: group.cards[group.cards.count - 1].start, calendar: calendar),
                cards: group.cards.reversed(), quietAfter: group.quietAfter)
        }
    }

    /// `10 AM`, `9 – 11 AM` or `11 AM – 1 PM`.
    static func hours(from first: Date, to last: Date, calendar: Calendar = .current) -> String {
        let end = hour.string(from: last)
        if calendar.isDate(first, equalTo: last, toGranularity: .hour) { return end }
        let sameHalf = (calendar.component(.hour, from: first) < 12) == (calendar.component(.hour, from: last) < 12)
        return "\((sameHalf ? bareHour : hour).string(from: first)) – \(end)"
    }

    private static let hour = formatter("h a")
    private static let bareHour = formatter("h")

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        return f
    }
}

// MARK: - The contact sheet's rows

/// How wide a card would like to be, and whether it may take the room left on its row.
struct AmbientSheetBasis: Equatable {
    var width: CGFloat
    /// Words can always use more width. A picture is only cropped so far.
    var stretches = false
}

/// Justified rows, all of one height, filled in order: pictures keep near their own shape, and
/// cards of words take what is left.
enum AmbientSheetArrangement {
    static let gap: CGFloat = 8
    /// How much wider than its own shape a picture is drawn, at most: enough to fill a row in the
    /// middle of the sheet, and less on the last one, which may end short.
    static let pictureStretch: CGFloat = 2
    static let lastRowStretch: CGFloat = 1.45
    /// A card is squeezed this much, at most, to fit on the row before it.
    static let squeeze: CGFloat = 0.88

    static func frames(_ cards: [AmbientSheetBasis], width: CGFloat, height: CGFloat) -> [CGRect] {
        guard width > 0 else { return cards.map { _ in .zero } }
        var rows: [Range<Int>] = []
        var start = 0
        while start < cards.count {
            var end = start
            var wanted: CGFloat = 0
            while end < cards.count {
                let next = wanted + min(width, cards[end].width)
                if end > start, next * squeeze + gap * CGFloat(end - start) > width { break }
                wanted = next
                end += 1
            }
            rows.append(start..<end)
            start = end
        }
        // Words never sit alone across the whole last row while the row above has cards to spare.
        if rows.count > 1, rows[rows.count - 1].count == 1, cards[cards.count - 1].stretches, rows[rows.count - 2].count > 2 {
            let split = cards.count - 2
            if (cards[split].width + cards[split + 1].width) * squeeze + gap <= width {
                rows[rows.count - 2] = rows[rows.count - 2].lowerBound..<split
                rows[rows.count - 1] = split..<cards.count
            }
        }
        var frames: [CGRect] = []
        for (i, row) in rows.enumerated() {
            var x: CGFloat = 0
            let room = width - gap * CGFloat(row.count - 1)
            let stretch = i == rows.count - 1 ? lastRowStretch : pictureStretch
            for w in widths(cards[row], in: room, limit: width, stretch: stretch) {
                frames.append(CGRect(x: x, y: CGFloat(i) * (height + gap), width: w, height: height))
                x += w + gap
            }
        }
        return frames
    }

    private static func widths(
        _ row: ArraySlice<AmbientSheetBasis>, in room: CGFloat, limit: CGFloat, stretch: CGFloat
    ) -> [CGFloat] {
        let ideal = row.map { min(limit, $0.width) }
        let scale = room / max(1, ideal.reduce(0, +))
        var out = zip(row, ideal).map { card, w in w * (card.stretches ? scale : min(scale, stretch)) }
        // What the pictures could not take goes to the words, in proportion.
        let left = room - out.reduce(0, +)
        let words = zip(row, ideal).reduce(CGFloat(0)) { $0 + ($1.0.stretches ? $1.1 : 0) }
        if left > 0.5, words > 0 {
            for (i, card) in row.enumerated() where card.stretches { out[i] += left * ideal[i] / words }
        }
        return out
    }

    static func height(of frames: [CGRect]) -> CGFloat { frames.last?.maxY ?? 0 }

    /// The most pictures a moment's card shows beside its words.
    static let cardPictures = 3

    static func basis(_ card: AmbientLedgerCard, height: CGFloat, pictures: Int = 0) -> AmbientSheetBasis {
        switch card {
        case .moment:
            let shown = CGFloat(min(cardPictures, pictures))
            return AmbientSheetBasis(width: 256 + shown * (pictureWidth(height) + 6), stretches: true)
        case .meeting: return AmbientSheetBasis(width: 236, stretches: true)
        case .quote: return AmbientSheetBasis(width: 256, stretches: true)
        case .cue: return AmbientSheetBasis(width: 132, stretches: false)
        case .trace: return AmbientSheetBasis(width: 196, stretches: false)
        case .visual(let visual, _): return AmbientSheetBasis(width: (height * visual.aspect).rounded())
        }
    }

    /// A picture inside a moment's card.
    static func pictureWidth(_ height: CGFloat) -> CGFloat { ((height - 16) * 1.12).rounded() }
}

extension DeckVisual {
    /// The shape it is drawn in: the usual one for what it is, so no picture has to be read first.
    var aspect: CGFloat {
        switch self {
        case .photo(let photo): return photo.kind == .whiteboard || photo.kind == .slide ? 1.5 : 1.33
        case .attachment(let attachment):
            switch attachment.media {
            case .image: return 1.5
            case .movie: return 1.6
            case .pdf, .audio, .other: return 1.12
            }
        }
    }

    /// `Whiteboard`, `Screen grab`, `PDF`…
    var kindLabel: String {
        switch self {
        case .photo(let photo): return photo.kindLabel
        case .attachment(let attachment): return attachment.kindLabel
        }
    }

    var kindSymbol: String {
        switch self {
        case .photo(let photo): return photo.kindSymbol
        case .attachment(let attachment): return attachment.symbol
        }
    }

    /// A page or a file, drawn whole with its name under it rather than cropped.
    var isDocument: Bool {
        guard case .attachment(let attachment) = self else { return false }
        return attachment.media == .pdf || attachment.media == .audio || attachment.media == .other
    }

    /// Its caption or its name, else what kind it is.
    var title: String {
        switch self {
        case .photo(let photo): return photo.displaySummary.isEmpty ? photo.kindLabel : photo.displaySummary
        case .attachment(let attachment): return attachment.displayName
        }
    }

    var sourceLabel: String {
        if case .photo = self { return "iPhone" }
        return "This Mac"
    }
}

// MARK: - Days

/// A month as six rows of seven, so moving between months never moves what is under it.
enum AmbientMonthGrid {
    static func days(of month: Date, calendar: Calendar = .current) -> [Date?] {
        guard let interval = calendar.dateInterval(of: .month, for: month),
              let count = calendar.range(of: .day, in: .month, for: month)?.count
        else { return Array(repeating: nil, count: 42) }
        let lead = (calendar.component(.weekday, from: interval.start) - calendar.firstWeekday + 7) % 7
        let days = (0..<count).map { calendar.date(byAdding: .day, value: $0, to: interval.start) }
        return Array(repeating: nil, count: lead) + days + Array(repeating: nil, count: max(0, 42 - lead - count))
    }

    static func weekdays(calendar: Calendar = .current) -> [String] {
        let names = calendar.veryShortStandaloneWeekdaySymbols
        let first = calendar.firstWeekday - 1
        return Array(names[first...] + names[..<first])
    }
}

/// How much happened on each day, for the marks in the rail: moments, meetings, and the pictures
/// and files that may be shown.
enum AmbientLedgerDays {
    static func counts(
        moments: [AmbientTimelineMoment], meetings: [MeetingSessionRecord] = [], photos: [AmbientSyncedPhoto],
        attachments: [AmbientLocalAttachment], calendar: Calendar = .current
    ) -> [Date: Int] {
        var counts: [Date: Int] = [:]
        for r in meetings where !r.isAmbient && r.status != .recording {
            counts[calendar.startOfDay(for: AmbientTimelineStore.meetingSpan(of: r).lowerBound), default: 0] += 1
        }
        for m in moments { counts[calendar.startOfDay(for: m.start), default: 0] += 1 }
        for p in photos { counts[calendar.startOfDay(for: p.capturedAt), default: 0] += 1 }
        for a in attachments where !a.isMeetings { counts[calendar.startOfDay(for: a.capturedAt), default: 0] += 1 }
        return counts
    }

    /// Everything kept in a day: the same number the rail gives for it.
    static func total(_ s: AmbientDayStats) -> Int { s.moments + s.meetings + s.photos + s.attachments }

    /// `5 moments · 58m speech · 7 visuals`, leaving out what there was none of. `parts` keeps
    /// that many, for a narrow header.
    static func summary(_ s: AmbientDayStats, parts limit: Int = 3) -> String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var parts = [count(s.moments, "moment")]
        if s.speechSeconds > 0 { parts.append("\(AmbientFormat.duration(s.speechSeconds)) speech") }
        let visuals = s.photos + s.attachments
        if visuals > 0 { parts.append(count(visuals, "visual")) }
        return parts.prefix(max(1, limit)).joined(separator: " · ")
    }
}
