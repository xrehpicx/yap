import Foundation

// Pure, view-free math behind the meeting timeline: interval lookup, zoom viewport, ruler ticks,
// speaker lane folding, sound grouping, hover snippets, and search stepping. Everything here is
// deterministic and unit-tested so the SwiftUI layer stays a thin renderer.

// MARK: - Interval Index (O(log N + k) turn lookup)

/// Turns sorted by start with a running maximum of `end`, so "which turns are being spoken at
/// `t`" is a binary search plus a short backward walk instead of a full scan. Built once per
/// transcript layout and reused for every 30 Hz playhead tick and every hover move.
struct MeetingTimelineIndex {
    static let lead: Double = 0.05
    static let tail: Double = 0.08

    let segments: [MeetingSegment]
    private let starts: [Double]
    /// `prefixMaxEnd[i]` = max end of `segments[0...i]` (non-decreasing).
    private let prefixMaxEnd: [Double]

    init(_ input: [MeetingSegment]) {
        var sorted = input
        var isSorted = true
        if sorted.count > 1 {
            for i in 1..<sorted.count where sorted[i].start < sorted[i - 1].start {
                isSorted = false
                break
            }
        }
        if !isSorted {
            sorted = input.enumerated()
                .sorted { $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset }
                .map(\.element)
        }
        segments = sorted
        starts = sorted.map(\.start)
        var running = -Double.infinity
        prefixMaxEnd = sorted.map { seg in
            running = max(running, seg.end)
            return running
        }
    }

    var isEmpty: Bool { segments.isEmpty }

    /// Index of the last turn whose `start <= t`, or nil when every turn starts after `t`.
    func lastIndex(startingAtOrBefore t: Double) -> Int? {
        let idx = Self.upperBound(starts, t) - 1
        return idx >= 0 ? idx : nil
    }

    /// Indices (ascending by start) of every turn spoken at `t`, with a small lead/tail margin.
    func activeIndices(at t: Double, lead: Double = Self.lead, tail: Double = Self.tail) -> [Int] {
        guard !segments.isEmpty, t >= 0 else { return [] }
        var j = Self.upperBound(starts, t + lead) - 1
        var out: [Int] = []
        while j >= 0, prefixMaxEnd[j] + tail >= t {
            if segments[j].end + tail >= t { out.append(j) }
            j -= 1
        }
        return out.reversed()
    }

    func activeSegmentID(at t: Double) -> String? {
        activeIndices(at: t).first.map { segments[$0].id }
    }

    func activeSegmentIDs(at t: Double) -> Set<String> {
        Set(activeIndices(at: t).map { segments[$0].id })
    }

    /// The turn under the pointer at `t` (no lead/tail margin), preferring turns by `speakerIds`
    /// (the lane being hovered) when given.
    func segment(at t: Double, preferring speakerIds: Set<String>? = nil) -> MeetingSegment? {
        let hits = activeIndices(at: t, lead: 0, tail: 0).map { segments[$0] }
        if let speakerIds, let preferred = hits.last(where: { speakerIds.contains($0.speakerId) }) {
            return preferred
        }
        return hits.last
    }

    /// Best transcript turn to reveal for a seek to `t`: the turn being spoken, else the most
    /// recent one before `t`, else the first turn.
    func nearestSegment(to t: Double) -> MeetingSegment? {
        if let idx = activeIndices(at: t).first { return segments[idx] }
        if let idx = lastIndex(startingAtOrBefore: t) { return segments[idx] }
        return segments.first
    }

    /// First index whose value is `> x` in an ascending array.
    static func upperBound(_ values: [Double], _ x: Double) -> Int {
        var lo = 0
        var hi = values.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if values[mid] <= x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

// MARK: - Zoom Viewport

/// The visible time window of the timeline: `[start, start + span]` out of `duration`.
struct MeetingTimelineViewport: Equatable {
    /// Never zoom tighter than this many seconds across the lanes.
    static let minSpan: Double = 20

    var duration: Double
    var start: Double
    var span: Double

    static func fit(duration: Double) -> MeetingTimelineViewport {
        let d = max(0.5, duration)
        return MeetingTimelineViewport(duration: d, start: 0, span: d)
    }

    static func maxZoom(duration: Double) -> Double {
        max(1, duration / minSpan)
    }

    var end: Double { start + span }
    var zoom: Double { duration / max(0.001, span) }
    var isZoomed: Bool { span < duration - 0.01 }

    /// Clamps span to `[min(minSpan, duration), duration]` and start inside the meeting.
    func clamped() -> MeetingTimelineViewport {
        let d = max(0.5, duration)
        let s = min(d, max(min(Self.minSpan, d), span))
        let st = min(max(0, start), d - s)
        return MeetingTimelineViewport(duration: d, start: st, span: s)
    }

    /// Zooms to `zoom`× keeping `anchor` (seconds) at the same screen fraction.
    func zoomed(to zoom: Double, anchor: Double? = nil) -> MeetingTimelineViewport {
        let z = min(Self.maxZoom(duration: duration), max(1, zoom))
        let newSpan = duration / z
        let a = anchor ?? (start + span / 2)
        let fraction = span > 0 ? min(1, max(0, (a - start) / span)) : 0.5
        return MeetingTimelineViewport(duration: duration, start: a - fraction * newSpan, span: newSpan).clamped()
    }

    func zoomed(by factor: Double, anchor: Double? = nil) -> MeetingTimelineViewport {
        zoomed(to: zoom * factor, anchor: anchor)
    }

    func panned(by seconds: Double) -> MeetingTimelineViewport {
        MeetingTimelineViewport(duration: duration, start: start + seconds, span: span).clamped()
    }

    func centered(on t: Double) -> MeetingTimelineViewport {
        MeetingTimelineViewport(duration: duration, start: t - span / 2, span: span).clamped()
    }

    /// Shows the range `[a, b]` (at least `minSpan` wide).
    func showing(from a: Double, to b: Double) -> MeetingTimelineViewport {
        let lo = min(a, b)
        let hi = max(a, b)
        let width = max(min(Self.minSpan, duration), hi - lo)
        let mid = (lo + hi) / 2
        return MeetingTimelineViewport(duration: duration, start: mid - width / 2, span: width).clamped()
    }

    /// Page-turn follow: when `t` leaves the window (or reaches its last 4 %), turn the page so
    /// `t` sits 10 % in from the left. Re-rasterizes lanes only once per page, not every tick.
    func revealing(_ t: Double) -> MeetingTimelineViewport {
        guard isZoomed else { return self }
        if t >= start && t <= end - span * 0.04 { return self }
        return MeetingTimelineViewport(duration: duration, start: t - span * 0.1, span: span).clamped()
    }

    func contains(_ t: Double) -> Bool { t >= start && t <= end }

    func x(for t: Double, width: Double) -> Double {
        (t - start) / max(0.001, span) * width
    }

    func time(forX x: Double, width: Double) -> Double {
        let ratio = min(1, max(0, x / max(1, width)))
        return start + ratio * span
    }
}

// MARK: - Ruler Ticks

enum MeetingTimelineRuler {
    static let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200]

    /// Smallest "nice" step whose labels sit at least `minSpacing` points apart.
    static func majorStep(span: Double, width: Double, minSpacing: Double = 58) -> Double {
        guard width > 0, span > 0 else { return 60 }
        let secondsPerPoint = span / width
        for step in steps where step / secondsPerPoint >= minSpacing {
            return step
        }
        return steps.last ?? 3600
    }

    static func minorStep(for major: Double) -> Double {
        switch major {
        case 1: return 0.5
        case 2: return 1
        case 5: return 1
        case 10: return 2
        case 15: return 5
        case 30: return 10
        case 60: return 15
        case 120: return 30
        case 300: return 60
        case 600: return 120
        case 900: return 300
        case 1800: return 600
        case 3600: return 900
        default: return major / 4
        }
    }

    /// Multiples of `step` inside `[start, end]`.
    static func ticks(from start: Double, to end: Double, step: Double) -> [Double] {
        guard step > 0, end > start else { return [] }
        var t = (start / step).rounded(.up) * step
        var out: [Double] = []
        while t <= end + 1e-6 {
            out.append(t)
            t += step
            if out.count > 2_000 { break }
        }
        return out
    }

    static func label(_ t: Double) -> String {
        MeetingFormatting.clock(t)
    }
}

// MARK: - Speaker Lane Folding

/// Which speakers get their own lane and which fold into one "minor speakers" lane.
struct MeetingSpeakerLanePlan: Equatable {
    struct Entry: Equatable, Identifiable {
        var id: String { speakerId }
        let speakerId: String
        /// Index into `doc.speakers` (colour slot), never the display order.
        let originalIndex: Int
        let isYou: Bool
        let speakingSeconds: Double
        let turnCount: Int
        /// Share of all speaking time (0...1).
        let share: Double
    }

    /// Fold only when a meeting has more speakers than this.
    static let foldAboveCount = 5
    /// Speakers under this much speaking time are "minor".
    static let minorSeconds: Double = 30
    /// Always keep at least this many lanes visible.
    static let minPrimary = 3

    var primary: [Entry]
    var minor: [Entry]

    var all: [Entry] { primary + minor }
    var isFolding: Bool { !minor.isEmpty }

    static func make(
        speakers: [MeetingSpeaker],
        segments: [MeetingSegment],
        pinned: Set<String> = []
    ) -> MeetingSpeakerLanePlan {
        var seconds: [String: Double] = [:]
        var turns: [String: Int] = [:]
        for seg in segments {
            seconds[seg.speakerId, default: 0] += max(0, seg.end - seg.start)
            turns[seg.speakerId, default: 0] += 1
        }
        let entriesUnsorted: [Entry] = speakers.enumerated().map { idx, spk in
            let s = max(seconds[spk.id] ?? 0, spk.totalSpeakingSeconds)
            return Entry(
                speakerId: spk.id, originalIndex: idx, isYou: spk.isYou, speakingSeconds: s,
                turnCount: max(turns[spk.id] ?? 0, spk.turnCount), share: 0)
        }
        let total = max(0.001, entriesUnsorted.reduce(0) { $0 + $1.speakingSeconds })
        let entries = entriesUnsorted.map {
            Entry(
                speakerId: $0.speakerId, originalIndex: $0.originalIndex, isYou: $0.isYou,
                speakingSeconds: $0.speakingSeconds, turnCount: $0.turnCount, share: $0.speakingSeconds / total)
        }

        // Small meetings keep the stable transcript order: nothing to fold, nothing to re-learn.
        guard entries.count > foldAboveCount else {
            return MeetingSpeakerLanePlan(primary: entries, minor: [])
        }

        let ranked = entries.sorted { a, b in
            if a.isYou != b.isYou { return a.isYou }
            if a.speakingSeconds != b.speakingSeconds { return a.speakingSeconds > b.speakingSeconds }
            return a.originalIndex < b.originalIndex
        }
        var primary: [Entry] = []
        var minor: [Entry] = []
        for entry in ranked {
            let keep = entry.isYou
                || pinned.contains(entry.speakerId)
                || primary.count < minPrimary
                || entry.speakingSeconds >= minorSeconds
            if keep { primary.append(entry) } else { minor.append(entry) }
        }
        // Folding a single speaker saves nothing; give it its lane back.
        if minor.count < 2 {
            return MeetingSpeakerLanePlan(primary: ranked, minor: [])
        }
        return MeetingSpeakerLanePlan(primary: primary, minor: minor)
    }
}

// MARK: - Sound Events

/// A category chip: `Music 187`.
struct MeetingSoundGroup: Equatable, Identifiable {
    var id: String { category }
    let category: String
    let title: String
    let symbolName: String
    let count: Int
}

/// Consecutive same-label events (e.g. 12 `Music` hits 7 s apart) merged into one span so the
/// lane draws one calm bar and the stepper jumps section to section instead of hit to hit.
struct MeetingSoundRun: Equatable, Identifiable {
    let id: String
    let label: String
    let category: String
    let symbolName: String
    let start: Double
    let end: Double
    let count: Int
}

enum MeetingSoundTimeline {
    /// Events of the same label closer than this merge into one run.
    static let runGap: Double = 20

    static func categoryTitle(_ category: String) -> String {
        switch category {
        case "reaction": return "Reactions"
        case "alert": return "Alerts"
        case "workspace": return "Workspace"
        case "music": return "Music"
        case "animal": return "Animals"
        case "environment": return "Ambience"
        case "other", "": return "Other"
        default: return category.prefix(1).uppercased() + category.dropFirst()
        }
    }

    static func categorySymbol(_ category: String) -> String {
        switch category {
        case "reaction": return "face.smiling"
        case "alert": return "bell.badge.fill"
        case "workspace": return "keyboard"
        case "music": return "music.note"
        case "animal": return "pawprint.fill"
        case "environment": return "wind"
        default: return "sparkles"
        }
    }

    /// Category chips, most frequent first.
    static func groups(_ events: [MeetingSoundEvent]) -> [MeetingSoundGroup] {
        var counts: [String: Int] = [:]
        for ev in events { counts[ev.category, default: 0] += 1 }
        return counts
            .map { MeetingSoundGroup(category: $0.key, title: categoryTitle($0.key), symbolName: categorySymbol($0.key), count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.title < $1.title }
    }

    static func runs(_ events: [MeetingSoundEvent], maxGap: Double = runGap) -> [MeetingSoundRun] {
        let sorted = events.sorted { $0.start < $1.start }
        var open: [String: (first: MeetingSoundEvent, end: Double, count: Int)] = [:]
        var out: [MeetingSoundRun] = []
        func close(_ key: String) {
            guard let r = open.removeValue(forKey: key) else { return }
            out.append(MeetingSoundRun(
                id: r.first.id, label: r.first.label, category: r.first.category, symbolName: r.first.symbolName,
                start: r.first.start, end: max(r.end, r.first.start), count: r.count))
        }
        for ev in sorted {
            let key = "\(ev.category)|\(ev.label)"
            if let r = open[key], ev.start - r.end <= maxGap {
                open[key] = (r.first, max(r.end, ev.end), r.count + 1)
            } else {
                close(key)
                open[key] = (ev, ev.end, 1)
            }
        }
        for key in Array(open.keys) { close(key) }
        return out.sorted { $0.start != $1.start ? $0.start < $1.start : $0.id < $1.id }
    }

    /// The run being heard at `t`, else the most recent one before `t`, else the first.
    static func current(in runs: [MeetingSoundRun], at t: Double) -> MeetingSoundRun? {
        if let live = runs.last(where: { t >= $0.start - 0.05 && t <= $0.end + 0.05 }) { return live }
        return runs.last(where: { $0.start <= t }) ?? runs.first
    }

    /// Next/previous run strictly after/before `t` (no wrap, so the stepper can disable at ends).
    static func step(in runs: [MeetingSoundRun], from t: Double, forward: Bool) -> MeetingSoundRun? {
        forward ? runs.first(where: { $0.start > t + 0.25 }) : runs.last(where: { $0.start < t - 0.25 })
    }
}

// MARK: - Hover Snippet

enum MeetingTimelineSnippet {
    /// A short window of the words being said at `t` inside `seg`, with `…` where it is cut.
    static func snippet(for seg: MeetingSegment, at t: Double, maxWords: Int = 11) -> String {
        let tokens: [String]
        var focus: Int
        if !seg.words.isEmpty {
            tokens = seg.words.map(\.text)
            focus = MeetingAudioPlayer.activeWordIndex(in: seg.words, at: t) ?? 0
        } else {
            tokens = seg.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
            let span = max(0.001, seg.end - seg.start)
            let ratio = min(1, max(0, (t - seg.start) / span))
            focus = Int((ratio * Double(max(0, tokens.count - 1))).rounded())
        }
        guard !tokens.isEmpty else { return "" }
        guard tokens.count > maxWords else { return tokens.joined(separator: " ") }
        focus = min(max(0, focus), tokens.count - 1)
        var lo = max(0, focus - maxWords / 3)
        let hi = min(tokens.count, lo + maxWords)
        lo = max(0, hi - maxWords)
        let body = tokens[lo..<hi].joined(separator: " ")
        return (lo > 0 ? "…" : "") + body + (hi < tokens.count ? "…" : "")
    }
}

// MARK: - Search Stepping

enum MeetingTimelineSearch {
    /// Index of the next (or previous) match start relative to `t`, wrapping around.
    static func step(starts: [Double], from t: Double, forward: Bool) -> Int? {
        guard !starts.isEmpty else { return nil }
        if forward {
            return starts.firstIndex(where: { $0 > t + 0.25 }) ?? 0
        }
        return starts.lastIndex(where: { $0 < t - 0.25 }) ?? (starts.count - 1)
    }

    /// 1-based ordinal of the match at or just before `t` (nil before the first match).
    static func ordinal(starts: [Double], at t: Double) -> Int? {
        let idx = MeetingTimelineIndex.upperBound(starts, t + 0.3)
        return idx > 0 ? idx : nil
    }
}

// MARK: - Mood ribbon

/// One column of the Mood ribbon: the mood that dominates a slice of time and how strongly.
struct MeetingMoodBin: Equatable {
    let start: Double
    let end: Double
    let emotion: MeetingEmotion
    /// 0…1: how much of the bin the mood covers, weighted by model confidence.
    let intensity: Double
}

/// Pure helpers behind the Mood ribbon (bins, hit-testing, counts) so they stay unit-testable.
enum MeetingMoodTimeline {
    /// Calm turns count for less than expressive ones so a single heated exchange still shows.
    static let neutralWeight = 0.35

    static func hasMood(_ segments: [MeetingSegment]) -> Bool {
        segments.contains { $0.moodEmotion != nil }
    }

    /// Number of turns tagged with an expressive (non-calm) mood.
    static func expressiveCount(_ segments: [MeetingSegment]) -> Int {
        segments.reduce(0) { $0 + (($1.moodEmotion?.isExpressive ?? false) ? 1 : 0) }
    }

    /// Splits `[viewStart, viewStart + viewSpan]` into `binCount` columns and picks each column's
    /// dominant mood (overlap × confidence). Columns with no tagged speech are nil.
    static func bins(
        segments: [MeetingSegment],
        viewStart: Double,
        viewSpan: Double,
        binCount: Int
    ) -> [MeetingMoodBin?] {
        guard binCount > 0, viewSpan > 0 else { return [] }
        let width = viewSpan / Double(binCount)
        var weights = [[Double]](repeating: [Double](repeating: 0, count: MeetingEmotion.allCases.count), count: binCount)
        let order = Dictionary(uniqueKeysWithValues: MeetingEmotion.allCases.enumerated().map { ($1, $0) })
        let viewEnd = viewStart + viewSpan
        for seg in segments {
            guard let emotion = seg.moodEmotion, seg.end > viewStart, seg.start < viewEnd else { continue }
            let score = Double(max(0, min(1, seg.emotionScore ?? 0.6)))
            let weight = score * (emotion.isExpressive ? 1 : neutralWeight)
            let first = max(0, Int((max(seg.start, viewStart) - viewStart) / width))
            let last = min(binCount - 1, Int((min(seg.end, viewEnd) - viewStart) / width))
            guard first <= last, let slot = order[emotion] else { continue }
            for b in first...last {
                let b0 = viewStart + Double(b) * width
                let overlap = min(seg.end, b0 + width) - max(seg.start, b0)
                if overlap > 0 { weights[b][slot] += overlap / width * weight }
            }
        }
        return weights.enumerated().map { b, w in
            guard let best = w.indices.max(by: { w[$0] < w[$1] }), w[best] > 0 else { return nil }
            let emotion = MeetingEmotion.allCases[best]
            let raw = emotion.isExpressive ? w[best] : w[best] / neutralWeight
            return MeetingMoodBin(
                start: viewStart + Double(b) * width,
                end: viewStart + Double(b + 1) * width,
                emotion: emotion,
                intensity: min(1, raw))
        }
    }

    /// The tagged turn at `time` (expressive turns win over calm ones), within `tolerance` seconds.
    static func segment(at time: Double, in segments: [MeetingSegment], tolerance: Double = 0) -> MeetingSegment? {
        let hits = segments.filter {
            $0.moodEmotion != nil && time >= $0.start - tolerance && time <= $0.end + tolerance
        }
        func distance(_ s: MeetingSegment) -> Double { max(0, s.start - time, time - s.end) }
        return hits.max { a, b in
            let ea = a.moodEmotion?.isExpressive == true ? 1 : 0
            let eb = b.moodEmotion?.isExpressive == true ? 1 : 0
            if ea != eb { return ea < eb }
            if distance(a) != distance(b) { return distance(a) > distance(b) }
            return (a.emotionScore ?? 0) < (b.emotionScore ?? 0)
        }
    }
}
