import Foundation

// How single moments become spans, and how what two devices know becomes one timeline. No clock and
// no disk: times come in, so `docs/fixtures/trace-v1.json` can hold the Mac and the iPhone to the
// same answers.

// MARK: - Work

/// Turns "this is in front now" into spans of work. A look at something else is not a break, and
/// what was in front for a few seconds was never there.
public struct YapTraceWorkCoalescer: Sendable {
    /// In front for less than this is not kept.
    public static let minimum: Double = 5
    /// Left and come back to within this, with only such glances in between, counts as a switch.
    public static let flicker: Double = 20
    /// Come back to within this, with nothing kept in between, is still the same span.
    public static let resume: Double = 120

    public struct Focus: Equatable, Sendable {
        public var appId: String
        public var app: String
        public var title: String?
        public var host: String?

        public init(appId: String, app: String, title: String? = nil, host: String? = nil) {
            self.appId = appId
            self.app = app
            self.title = title
            self.host = host
        }

        /// The same work: the same app with the same document or site.
        public func isSame(as other: Focus) -> Bool {
            appId == other.appId && host == other.host && Self.name(title) == Self.name(other.title)
        }

        /// Without what changes by itself: a spinner, a dot for unsaved, a count of unread in front.
        private static func name(_ title: String?) -> String {
            var words = (title ?? "").lowercased().drop { !$0.isLetter && !$0.isNumber && $0 != "(" && $0 != "[" }
            if let open = words.first, open == "(" || open == "[", let end = words.firstIndex(of: open == "(" ? ")" : "]"),
               words[words.index(after: words.startIndex)..<end].allSatisfy({ $0.isNumber || $0 == "+" })
            {
                words = words[words.index(after: end)...]
            }
            return String(words.filter { $0.isLetter || $0.isNumber })
        }
    }

    public struct Span: Identifiable, Equatable, Sendable {
        public var id: String
        public var focus: Focus
        public var start: Double
        public var end: Double
        public var switches = 0
        public var topic: String?
    }

    private let calendar: Calendar
    private let makeID: @Sendable () -> String
    /// The span that is growing, or the last one there was, until it is too late to go on with it.
    private var span: Span?
    /// When it was left. Nil while it is in front.
    private var leftAt: Double?
    /// In front, but not for long enough yet.
    private var candidate: (focus: Focus, since: Double)?

    public init(
        calendar: Calendar = .current, makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.calendar = calendar
        self.makeID = makeID
    }

    /// The span that is in front now.
    public var current: Span? { leftAt == nil ? span : nil }

    /// The span that is in front, or that may still be gone on with.
    public var latest: Span? { span }

    /// Something is in front that may become a span, or already is one.
    public var isActive: Bool { candidate != nil || current != nil }

    /// When what is in front will have been there long enough.
    public var settlesAt: Double? { candidate.map { $0.since + Self.minimum } }

    // Each of these returns the spans that are new or different, to be written over what there was
    // under their ids.

    /// `next` came to the front.
    public mutating func focus(_ next: Focus, at time: Double) -> [Span] {
        let time = max(time, candidate?.since ?? leftAt ?? span?.start ?? time)
        var changed = settle(at: time)
        if let current {
            guard !current.focus.isSame(as: next) else { return changed }
            changed += extend(to: time)
            leftAt = time
            candidate = (next, time)
        } else if let left = leftAt, let last = span, last.focus.isSame(as: next), time - left <= Self.resume {
            // Only glances in between: anything longer is a span by now, and `span` is that one.
            if candidate != nil, time - left <= Self.flicker { span?.switches += 1 }
            leftAt = nil
            candidate = nil
            changed += extend(to: time)
        } else if candidate.map({ !$0.focus.isSame(as: next) }) ?? true {
            candidate = (next, time)
        }
        return changed
    }

    /// Nothing that may be noted is in front any more. `resumable` when the same work going on
    /// shortly is the same span, as after the screen was locked. Not after a pause: time that was
    /// not to be noted is never covered by a span.
    public mutating func close(at time: Double, resumable: Bool) -> [Span] {
        var changed = settle(at: time)
        if current != nil {
            changed += extend(to: time)
            leftAt = span?.end
        }
        candidate = nil
        if !resumable {
            span = nil
            leftAt = nil
        }
        return changed
    }

    /// The span as it stands, so that no more than the time between two of these is ever lost.
    public mutating func checkpoint(at time: Double) -> [Span] {
        let changed = settle(at: time)
        return current == nil ? changed : extend(to: time)
    }

    /// What `id` was about, if it is still in front.
    public mutating func setTopic(_ topic: String, of id: String) -> [Span] {
        guard current?.id == id else { return [] }
        span?.topic = topic
        return span.map { [$0] } ?? []
    }

    private mutating func settle(at time: Double) -> [Span] {
        guard let candidate, time - candidate.since >= Self.minimum else { return [] }
        span = Span(id: makeID(), focus: candidate.focus, start: candidate.since, end: time)
        leftAt = nil
        self.candidate = nil
        return extend(to: time)
    }

    /// Moves the end, and starts a new span at every midnight on the way.
    private mutating func extend(to time: Double) -> [Span] {
        guard var last = span else { return [] }
        // Idle is noticed late, and may turn out to have begun before the span was one.
        last.end = max(time, last.start + Self.minimum)
        var changed: [Span] = []
        while let midnight = Self.midnight(after: last.start, calendar: calendar), midnight < last.end {
            var before = last
            before.end = midnight
            changed.append(before)
            last = Span(id: makeID(), focus: last.focus, start: midnight, end: last.end, topic: last.topic)
        }
        span = last
        return changed + [last]
    }

    private static func midnight(after time: Double, calendar: Calendar) -> Double? {
        calendar.dateInterval(of: .day, for: Date(timeIntervalSince1970: time))?.end.timeIntervalSince1970
    }
}

// MARK: - Places

/// Being somewhere, whichever devices noticed.
public struct YapTraceStay: Identifiable, Equatable, Sendable {
    /// The earliest event's.
    public var id: String
    public var placeId: String?
    public var label: String
    public var precision: YapTraceEvent.Precision
    public var start: Double
    /// Nil while it goes on.
    public var end: Double?
    public var devices: [String]
    public var eventIds: [String]

    func covers(_ from: Double, _ to: Double) -> Bool { start <= to && (end ?? .infinity) >= from }
}

public enum YapTraceCoalescer {
    /// Two stays at a place no further apart than this are one.
    public static let placeGap: Double = 10 * 60

    /// Place events as stays, earliest first. Two devices at the same place are one stay. Different
    /// places at the same time stay two.
    public static func stays(_ events: [YapTraceEvent]) -> [YapTraceStay] {
        var stays: [YapTraceStay] = []
        for event in events.filter({ $0.place != nil }).sorted(by: { ($0.start, $0.id) < ($1.start, $1.id) }) {
            guard let place = event.place else { continue }
            let same = stays.lastIndex { stay in
                let isSamePlace = (place.placeId != nil && place.placeId == stay.placeId)
                    || (place.precision == stay.precision && place.label.lowercased() == stay.label.lowercased())
                return isSamePlace && event.start <= (stay.end ?? .infinity) + placeGap
            }
            guard let same else {
                stays.append(YapTraceStay(
                    id: event.id, placeId: place.placeId, label: place.label, precision: place.precision,
                    start: event.start, end: event.end, devices: place.devices.sorted(), eventIds: [event.id]))
                continue
            }
            stays[same].placeId = stays[same].placeId ?? place.placeId
            if let end = event.end, let known = stays[same].end {
                stays[same].end = max(known, end)
            } else {
                stays[same].end = nil
            }
            stays[same].devices = Set(stays[same].devices).union(place.devices).sorted()
            stays[same].eventIds.append(event.id)
        }
        return stays
    }

    // MARK: Beside a moment

    /// `While at Office · Xcode · MediaViewer.swift`: what was going on from `from` to `to`, in three
    /// parts at most. Nil when nothing is known. Where `deviceId` was comes before where others were.
    public static func context(
        from: Double, to: Double, deviceId: String? = nil, in events: [YapTraceEvent]
    ) -> String? {
        let there = stays(events).filter { $0.precision != .desk && $0.covers(from, to) }
        let place = there.last { stay in deviceId.map(stay.devices.contains) ?? false } ?? there.last
        func overlap(_ event: YapTraceEvent) -> Double { min(event.end ?? to, to) - max(event.start, from) }
        let work = events.filter { $0.work != nil && $0.start <= to && ($0.end ?? .infinity) >= from }
            .max { (overlap($0), $1.id) < (overlap($1), $0.id) }?.work
        let parts = [work?.app, work.flatMap { $0.title ?? $0.host }].compactMap { $0 }
        guard let place else { return parts.isEmpty ? nil : parts.joined(separator: " · ") }
        return (["While at \(place.label)"] + parts).joined(separator: " · ")
    }

    /// `Office · Xcode 41m · Safari 9m`: a stretch of the timeline on one line, the longest first.
    public static func summary(
        from: Double, to: Double, in events: [YapTraceEvent], apps limit: Int = 2
    ) -> String? {
        var seconds: [String: Double] = [:]
        for event in events {
            guard let work = event.work else { continue }
            let time = min(event.end ?? to, to) - max(event.start, from)
            if time > 0 { seconds[work.app, default: 0] += time }
        }
        let apps = seconds.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(limit)
            .map { "\($0.key) \(duration($0.value))" }
        let place = stays(events).last { $0.precision != .desk && $0.covers(from, to) }?.label
        let parts = [place].compactMap { $0 } + apps
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// `41m`, `2h`, `1h 5m`, and `<1m` for less than one.
    public static func duration(_ seconds: Double) -> String {
        let minutes = Int((max(0, seconds) / 60).rounded(.down))
        guard minutes > 0 else { return "<1m" }
        guard minutes >= 60 else { return "\(minutes)m" }
        return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }
}

// MARK: - The Activity list

/// A stretch of the Activity list: what was worked on at one place, newest first.
public struct YapTraceSection: Identifiable, Equatable, Sendable {
    public let id: String
    /// Nil where no place is known.
    public var stay: YapTraceStay?
    public var rows: [YapTraceEvent]
}

extension YapTraceCoalescer {
    /// Spans of work and what an iPhone made, under the places they were at.
    public static func sections(_ events: [YapTraceEvent]) -> [YapTraceSection] {
        let stays = stays(events).filter { $0.precision != .desk }
        let rows = events.filter { $0.kind != .place }.sorted { ($0.start, $0.id) > ($1.start, $1.id) }
        var sections: [YapTraceSection] = []
        var shown: Set<String> = []
        func addEmpty(after time: Double) {
            // A stay nothing was noted during still says when it was.
            for stay in stays.reversed() where stay.start > time && shown.insert(stay.id).inserted {
                sections.append(YapTraceSection(id: "stay-\(stay.id)", stay: stay, rows: []))
            }
        }
        for row in rows {
            let stay = stays.last { $0.start <= row.start && ($0.end ?? .infinity) >= row.start }
            if let last = sections.indices.last, sections[last].stay?.id == stay?.id, !sections[last].rows.isEmpty {
                sections[last].rows.append(row)
                continue
            }
            addEmpty(after: max(row.start, stay?.start ?? 0))
            if let stay { shown.insert(stay.id) }
            sections.append(YapTraceSection(id: "from-\(row.id)", stay: stay, rows: [row]))
        }
        addEmpty(after: -1)
        return sections
    }

    /// Which words of a search name an app, a document, a site or a place in the trace, when that was,
    /// and the words left to look for in what was said. Nil when none does.
    public static func search(_ query: String, in events: [YapTraceEvent]) -> (spans: [ClosedRange<Double>], rest: String)? {
        let ignored: Set<String> = ["at", "in", "on", "the", "a", "while", "when", "what", "did", "we", "i", "was", "about", "talk", "say"]
        var spans: [ClosedRange<Double>]?
        var rest: [String] = []
        for word in query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." }).map(String.init) {
            guard word.count > 2, !ignored.contains(word) else { continue }
            let named = events.filter { event in
                let names = [event.work?.app, event.work?.title, event.work?.host, event.work?.topic, event.place?.label]
                return names.compactMap { $0?.lowercased() }.contains { name in
                    name == word || name.split { !$0.isLetter && !$0.isNumber }.contains(Substring(word)) || name.hasPrefix(word)
                }
            }.map { $0.start...max($0.start, $0.end ?? .greatestFiniteMagnitude) }
            guard !named.isEmpty else {
                rest.append(word)
                continue
            }
            // `office xcode`: both at once.
            spans = spans.map { known in known.filter { span in named.contains { $0.overlaps(span) } } } ?? named
        }
        return spans.map { ($0, rest.joined(separator: " ")) }
    }
}

// MARK: - Two devices, one trace

/// What was forgotten on one device, for the others to forget as well. An id or a stretch of time,
/// and never what was there.
public struct YapTraceForgotten: Codable, Equatable, Sendable {
    public static let lifetime: Double = 45 * 86_400

    /// Event ids, and when each was forgotten.
    public var ids: [String: Double]
    public var ranges: [YapTraceRange: Double]

    public init(ids: [String: Double] = [:], ranges: [YapTraceRange: Double] = [:]) {
        self.ids = ids
        self.ranges = ranges
    }

    public func covers(_ event: YapTraceEvent) -> Bool {
        // An event forgotten by a range reaches into it. One that only touches its edge does not.
        ids[event.id] != nil || ranges.keys.contains {
            event.start < $0.to && (event.end ?? .infinity) > $0.from
                || (event.end == event.start || event.device != nil) && event.start >= $0.from && event.start < $0.to
        }
    }

    public mutating func add(ids new: [String] = [], ranges newRanges: [YapTraceRange] = [], at now: Double) {
        for id in new where ids[id] == nil { ids[id] = now }
        for range in newRanges where ranges[range] == nil { ranges[range] = now }
    }

    public mutating func expire(at now: Double) {
        ids = ids.filter { now - $0.value < Self.lifetime }
        ranges = ranges.filter { now - $0.value < Self.lifetime }
    }

    /// The newest ones, as many as go into one request.
    public var newest: (ids: [String], ranges: [YapTraceRange]) {
        let limit = YapTraceSyncRequest.maxForgotten
        return (
            ids.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(limit).map(\.key),
            ranges.sorted { ($1.value, $0.key.from) < ($0.value, $1.key.from) }.prefix(limit).map(\.key))
    }
}

public enum YapTraceMerge {
    /// The highest `rev` of each event, without what was forgotten or has had its time, earliest first.
    public static func events(
        _ lists: [YapTraceEvent]..., forgotten: YapTraceForgotten, now: Double
    ) -> [YapTraceEvent] {
        var newest: [String: YapTraceEvent] = [:]
        for event in lists.joined() where event.expires > now && event.rev >= (newest[event.id]?.rev ?? 0) {
            newest[event.id] = event
        }
        return newest.values.filter { !forgotten.covers($0) }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// The highest `rev` of each place, the deleted ones for as long as others may not have heard.
    public static func places(_ mine: [YapTracePlaceName], _ theirs: [YapTracePlaceName], now: Double) -> [YapTracePlaceName] {
        var newest: [String: YapTracePlaceName] = [:]
        for place in mine + theirs where place.rev > (newest[place.id]?.rev ?? 0) { newest[place.id] = place }
        return newest.values.filter { !$0.deleted || now - $0.rev < YapTraceForgotten.lifetime }
            .sorted { ($0.label.lowercased(), $0.id) < ($1.label.lowercased(), $1.id) }
    }
}
