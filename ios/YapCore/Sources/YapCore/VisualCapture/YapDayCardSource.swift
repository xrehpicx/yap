import Foundation

// What of a day, or of a photo, may be on a card on this iPhone (`YapDayCards`). Anything locked is left
// out, open or not, and so is what was said, or taken, while Yap was not to record: paused by hand, or
// for somebody nearby in Ghost Mode. The timeline has one kind of gap for both, on purpose.
//
// Whether a card may be made at all is asked elsewhere, of the saved settings (`YapSharedStore.lookPermit`).

public struct YapDayCardSource: Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public let day: String
    /// Oldest first. Photos and clips, without the ones behind a lock.
    public let moments: [YapVisualMoment]
    public let episodes: [YapAmbientEpisode]
    /// Those that are over.
    public let meetings: [YapAmbientMeetingMarker]
    public let marks: [YapMomentBookmark]

    /// - Parameters:
    ///   - gaps: when nothing was recorded, and why. More than that day's own do no harm.
    ///   - settledBefore: what was said after this can still be taken back, for somebody in Ghost Mode.
    ///     `nil` when nobody can be noticed.
    public init(_ day: YapAmbientDay, gaps: [YapTimelineGapSpan], settledBefore: Date? = nil) {
        self.day = day.key
        let paused = gaps.filter { $0.reason == .user }
        func isPaused(_ date: Date) -> Bool { paused.contains { date >= $0.startDate && date < $0.endDate } }
        func isHidden(_ date: Date) -> Bool { settledBefore.map { date >= $0 } ?? false || isPaused(date) }
        var moments: [YapVisualMoment] = [], episodes: [YapAmbientEpisode] = []
        var meetings: [YapAmbientMeetingMarker] = [], marks: [YapMomentBookmark] = []
        for item in day.items.reversed() {
            switch item {
            case .visual(let moment):
                // A photo is never taken back, so it does not wait to be settled.
                if !moment.isLocked, !isPaused(moment.capturedAt) { moments.append(moment) }
            case .episode(var episode):
                let heard = episode.turns.count
                episode.turns.removeAll { $0.duplicateOfTurnID != nil || isHidden($0.timestamp) }
                if episode.turns.count < heard {
                    // Neither how long the rest went on nor its mood is to be read off the strip.
                    episode.end = episode.turns.last?.timestamp ?? episode.start
                    episode.dominantMood = nil
                }
                episode.bookmarks.removeAll { isHidden($0.timestamp) }
                guard !episode.turns.isEmpty else { continue }
                episodes.append(episode)
                marks += episode.bookmarks
            case .meeting(let meeting):
                if !meeting.isRecording { meetings.append(meeting) }
            case .bookmark(let mark):
                if !isHidden(mark.timestamp) { marks.append(mark) }
            case .saved, .quiet:
                break
            }
        }
        self.moments = moments
        self.episodes = episodes
        self.meetings = meetings
        self.marks = marks.sorted { $0.timestamp < $1.timestamp }
    }

    public var isEmpty: Bool { moments.isEmpty && episodes.isEmpty && meetings.isEmpty && marks.isEmpty }

    public var photos: [YapCardPhoto] {
        moments.map { YapCardPhoto(id: $0.id.uuidString, at: $0.capturedAt, isDocument: $0.isDocument(), isCover: $0.useAsDayCover) }
    }

    /// The ones that go on the page, oldest first.
    public var picked: [YapVisualMoment] {
        let ids = Set(YapDaySheet.pick(photos).map(\.id))
        return moments.filter { ids.contains($0.id.uuidString) }
    }

    /// What the chord is made of, besides the photos' colours.
    public var events: [YapDayChord.Event] {
        episodes.map { YapDayChord.Event(start: $0.turns[0].timestamp, end: $0.end, mood: $0.dominantMood?.rawValue) }
            + meetings.map { YapDayChord.Event(start: $0.start, end: $0.end) }
            + moments.map { YapDayChord.Event(start: $0.capturedAt, end: $0.capturedAt) }
    }

    private var lines: [YapCardLine] {
        episodes.flatMap(\.turns).map { turn in
            YapCardLine(
                id: turn.id.uuidString, text: turn.text, speaker: turn.speaker, at: turn.timestamp,
                isDecision: YapTurnIntentReader.intents(of: turn).contains(.decision))
        }
    }

    /// - Parameter hasQuote: the user has what was said on the page: the quote, and the words at the marks.
    public func sheet(chord: YapDayChord?, hasQuote: Bool, calendar: Calendar = .current, locale: Locale = .current) -> YapDaySheet? {
        guard !isEmpty, let date = YapCardDate(day: day, calendar: calendar, locale: locale) else { return nil }
        let lines = hasQuote ? lines : []
        let said = marks.compactMap { mark -> YapDaySheet.Mark? in
            guard let line = YapDaySheet.line(at: mark.timestamp, in: lines) else { return nil }
            let time = YapCardDate(line.at, hasTime: true, calendar: calendar, locale: locale).time ?? ""
            return YapDaySheet.Mark(time: time, text: line.text)
        }
        var seen = Set<String>()
        return YapDaySheet(
            date: date, quote: YapDaySheet.keyQuote(from: lines, marks: marks.map(\.timestamp)), marks: said.filter { seen.insert($0.text).inserted },
            chord: chord, momentCount: episodes.count, markCount: marks.count, meetingCount: meetings.count, photoCount: moments.count)
    }

    /// There is a line that could be the quote, or stand at a mark.
    public var hasWords: Bool {
        let lines = lines
        return YapDaySheet.keyQuote(from: lines, marks: marks.map(\.timestamp)) != nil
    }
}

/// Where a photo was, as far as its card may say.
public struct YapCardPlace: Equatable, Sendable {
    public let label: String
    /// A town says little. A neighbourhood, or a place the user named, is only on a card when they put it there.
    public let isOnByDefault: Bool

    public init?(at date: Date, events: [YapTraceEvent]) {
        let time = date.timeIntervalSince1970
        let there = YapTraceCoalescer.stays(events).filter { $0.precision != .desk && $0.start <= time && ($0.end ?? .infinity) >= time }
        guard let stay = there.last(where: { $0.precision == .city }) ?? there.last,
              let label = YapCardWords.clean(stay.label, limit: 40) else { return nil }
        self.label = label
        isOnByDefault = stay.precision == .city
    }
}

public extension YapAmbientTimelineSnapshot {
    /// `nil` under Privacy Lock, which hides that there was anything at all.
    func cardSource(on key: String, settledBefore: Date? = nil) -> YapDayCardSource? {
        guard !isPrivacyLocked else { return nil }
        let day = day(key)
        let ends = day.items.map { item -> Date in
            if case .episode(let episode) = item { return max(episode.start, episode.end) }
            return item.start
        }
        let paused = day.items.map(\.start).min().map { pauses(from: $0, to: ends.max() ?? $0) } ?? []
        return YapDayCardSource(day, gaps: paused, settledBefore: settledBefore)
    }

    /// What was being said around a photo, for the user to put one line of it on its card: the last few, and
    /// by the rules of a Day Sheet, without what was said while Yap was paused or can still be taken back.
    func cardQuotes(around moment: YapVisualMoment, turns: [YapTranscriptTurn], settledBefore: Date? = nil) -> [YapCardWords] {
        guard let said = YapMomentTranscript.around(moment, turns: turns, privacyLockEnabled: isPrivacyLocked)?.lines,
              let first = said.map(\.timestamp).min(), let last = said.map(\.timestamp).max() else { return [] }
        let paused = pauses(from: first, to: last)
        var seen = Set<String>()
        return said.filter { line in
            settledBefore.map { line.timestamp < $0 } ?? true
                && !paused.contains { line.timestamp >= $0.startDate && line.timestamp < $0.endDate }
        }
        .compactMap { YapCardWords(quote: $0.text, speaker: $0.speaker) }
        .filter { $0.text.count >= 8 && seen.insert($0.text).inserted }
        .suffix(6)
    }
}
