import Foundation

/// The Ambient timeline as the tab draws it: its days, which of them can be stepped to, the
/// rows of each under every filter, and what a search found, all worked out ahead.
///
/// It is changed when its sources change and only read while a page is being drawn, which is
/// many times a second. A change works out only the days that are different: while Yap is
/// listening that is today, and never the days before it.
///
/// Privacy Lock takes the gaps away before they get here (`YapAmbientTimeline.gapsByDay`), so
/// a day that had nothing else is then not a day of the timeline at all. The day that was
/// picked is kept here for that reason: it is let go of in the same change that takes the day
/// away, so it stays gone when the lock is off again before anything was drawn.
///
/// Of the days that are left, only the ones with a meeting can be stepped to while the lock is on
/// (`update(isPrivacyLocked:)`): that there is something on a day, or was years ago, is private too.
public struct YapAmbientTimelineSnapshot: Equatable, Sendable {
    /// One day's rows, for each filter.
    private struct Rail: Equatable, Sendable {
        var all: [YapAmbientTimelineRow]
        var bookmarked: [YapAmbientTimelineRow]
        var visuals: [YapAmbientTimelineRow]
        var activity: [YapAmbientTimelineRow] = []
        /// What was going on around each item, for the ones Trace knows something of.
        var contexts: [String: String] = [:]
        /// The rows of each filter as the page draws them.
        var blocks: [YapAmbientFilter: [YapAmbientJournalBlock]] = [:]
        /// The block of the whole day that each item is in.
        var places: [String: String] = [:]
        /// There is something to show of the day under Privacy Lock.
        var isShownUnderPrivacyLock = false

        init(key: String, items: [YapAmbientTimelineItem], gaps: [YapTimelineGapSpan], trace: YapAmbientTraceDay?) {
            all = YapAmbientTimeline.rows(items, gaps: gaps, filter: .all)
            bookmarked = YapAmbientTimeline.rows(items, gaps: gaps, filter: .bookmarked)
            visuals = YapAmbientTimeline.rows(items, gaps: gaps, filter: .visuals)
            defer {
                blocks = [
                    .all: YapAmbientJournal.blocks(all), .bookmarked: YapAmbientJournal.blocks(bookmarked),
                    .visuals: YapAmbientJournal.blocks(visuals), .activity: YapAmbientJournal.blocks(activity),
                ]
                places = YapAmbientJournal.places(in: blocks[.all] ?? [])
                isShownUnderPrivacyLock = blocks[.all]?.contains(where: \.isShownUnderPrivacyLock) ?? false
            }
            guard let trace else { return }
            if let start = YapVibesDates.date(fromDayKey: key, calendar: .current),
               let day = Calendar.current.dateInterval(of: .day, for: start)
            {
                all = YapAmbientTimeline.rows(all, with: trace, on: day)
            }
            activity = YapAmbientTimeline.activityRows(trace)
            for item in items where !item.isQuiet {
                contexts[item.id] = YapTraceCoalescer.context(
                    from: item.start.timeIntervalSince1970, to: item.end.timeIntervalSince1970, in: trace.events)
            }
        }
    }

    /// What a search found on one day, newest first.
    public struct FoundDay: Identifiable, Equatable, Sendable {
        public let key: String
        public let rows: [YapAmbientTimelineRow]

        public var id: String { key }
    }

    /// The days something was kept from, newest first.
    public private(set) var days: [YapAmbientDay] = []
    /// Privacy Lock, as it was last told. It says which days are in `dayKeys`.
    public private(set) var isPrivacyLocked: Bool
    /// Every day there is something from, or a reason why there is not, oldest first. Under Privacy Lock
    /// the days that have something to show then.
    public private(set) var dayKeys: [String] = []
    /// The day that was picked, always one of `dayKeys`. `nil` is today.
    public private(set) var selectedDay: String?
    /// The words searched for, as they were typed.
    public private(set) var query = ""
    /// The days with something that matches `query`, newest first. `nil` with nothing to
    /// search for, which is not the same as nothing found.
    public private(set) var found: [FoundDay]?
    private var daysByKey: [String: YapAmbientDay] = [:]
    /// Where each day is in `dayKeys`.
    private var dayIndexByKey: [String: Int] = [:]
    private var gaps: [String: [YapTimelineGapSpan]] = [:]
    private var trace: [String: YapAmbientTraceDay] = [:]
    /// What each moment was tagged with, by its id. None under Privacy Lock.
    private var tags: [String: [String]] = [:]
    private var rails: [String: Rail] = [:]

    public init(isPrivacyLocked: Bool = false) {
        self.isPrivacyLocked = isPrivacyLocked
    }

    // MARK: - Changing It

    /// Takes Privacy Lock as it is now. A day that was picked is let go of when the lock hides all there is
    /// of it, for good: it does not come back with the lock off. Returns whether anything is different.
    @discardableResult
    public mutating func update(isPrivacyLocked next: Bool) -> Bool {
        guard next != isPrivacyLocked else { return false }
        isPrivacyLocked = next
        listDays()
        return true
    }

    /// Takes the days as they are now, newest first. Returns the ones whose rows were worked
    /// out again: none when nothing is different.
    @discardableResult
    public mutating func update(days next: [YapAmbientDay]) -> Set<String> {
        let after = Dictionary(next.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = Self.changedKeys(daysByKey, after)
        guard !changed.isEmpty else { return [] }
        days = next
        daysByKey = after
        rebuild(changed)
        search(changed)
        return changed
    }

    /// Takes the gaps of each day as they are now. Returns the days whose rows were worked out
    /// again: none when nothing is different.
    @discardableResult
    public mutating func update(gaps next: [String: [YapTimelineGapSpan]]) -> Set<String> {
        let changed = Self.changedKeys(gaps, next)
        guard !changed.isEmpty else { return [] }
        gaps = next
        rebuild(changed)
        return changed
    }

    /// Takes what Ambient Trace has of each day (`YapAmbientTimeline.traceByDay`). Returns the days
    /// whose rows were worked out again: none when nothing is different.
    @discardableResult
    public mutating func update(trace next: [String: YapAmbientTraceDay]) -> Set<String> {
        let changed = Self.changedKeys(trace, next)
        guard !changed.isEmpty else { return [] }
        trace = next
        rebuild(changed)
        search(changed)
        return changed
    }

    /// Takes what the moments are tagged with (`YapShelfTags.words`). Returns the days that were
    /// searched again: none when nothing is different, or nothing is searched for.
    @discardableResult
    public mutating func update(tags next: [String: [String]]) -> Set<String> {
        guard next != tags else { return [] }
        tags = next
        guard found != nil else { return [] }
        let all = Set(daysByKey.keys)
        search(all)
        return all
    }

    /// Picks the day to show: `nil`, or a day the timeline does not have, is today.
    public mutating func select(_ key: String?) {
        selectedDay = key.flatMap { dayIndexByKey[$0] == nil ? nil : $0 }
    }

    /// Searches every day for `text`. After that only the days that change are searched again.
    public mutating func search(for text: String) {
        let needle = Self.needle(text)
        let isSame = needle == Self.needle(query)
        query = text
        guard !isSame else { return }
        found = needle.isEmpty ? nil : days.compactMap { matches(in: $0, for: needle) }
    }

    private mutating func rebuild(_ keys: Set<String>) {
        var daysCameOrWent = false
        for key in keys {
            let kept = daysByKey[key]?.items ?? []
            let missing = gaps[key] ?? []
            let rail = kept.isEmpty && missing.isEmpty && trace[key] == nil
                ? nil : Rail(key: key, items: kept, gaps: missing, trace: trace[key])
            rails[key] = rail
            if isListed(key) != (dayIndexByKey[key] != nil) { daysCameOrWent = true }
        }
        if daysCameOrWent { listDays() }
    }

    private func isListed(_ key: String) -> Bool {
        rails[key].map { !isPrivacyLocked || $0.isShownUnderPrivacyLock } ?? false
    }

    private mutating func listDays() {
        dayKeys = rails.keys.filter(isListed).sorted()
        dayIndexByKey = Dictionary(uniqueKeysWithValues: dayKeys.enumerated().map { ($1, $0) })
        select(selectedDay)
    }

    private mutating func search(_ changed: Set<String>) {
        guard let found else { return }
        let needle = Self.needle(query)
        let before = Dictionary(uniqueKeysWithValues: found.map { ($0.key, $0) })
        self.found = days.compactMap { day in
            changed.contains(day.key) ? matches(in: day, for: needle) : before[day.key]
        }
    }

    private static func needle(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(in day: YapAmbientDay, for needle: String) -> FoundDay? {
        let items = YapAmbientTimeline.search(day.items, for: needle, trace: trace[day.key]?.events ?? [], tags: tags)
        return items.isEmpty ? nil : FoundDay(key: day.key, rows: items.map(YapAmbientTimelineRow.item))
    }

    private static func changedKeys<Value: Equatable>(_ before: [String: Value], _ after: [String: Value]) -> Set<String> {
        Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
    }

    // MARK: - Reading It

    /// The day an item is a row of. A moment is on the day it began, also when what is looked for in it
    /// was said after midnight. `nil` for one that is not here.
    public func dayKey(ofItem id: String) -> String? {
        days.first { $0.items.contains { $0.id == id } }?.key
    }

    /// When nothing was recorded on a day, and why. None under Privacy Lock.
    func gaps(on key: String) -> [YapTimelineGapSpan] { gaps[key] ?? [] }

    /// When Yap was not to record between two times: paused by hand, or for somebody in Ghost Mode. Of whichever
    /// day it began on: a pause that went on past midnight is only among the gaps of the day before.
    func pauses(from start: Date, to end: Date) -> [YapTimelineGapSpan] {
        gaps.values.joined().filter { $0.reason == .user && $0.startDate <= end && $0.endDate > start }
    }

    /// What Trace has of a day. None under Privacy Lock.
    public func traceEvents(on key: String) -> [YapTraceEvent] { trace[key]?.events ?? [] }

    public var hasGaps: Bool {
        !gaps.isEmpty
    }

    /// The day under `key`, empty when nothing was kept from it.
    public func day(_ key: String) -> YapAmbientDay {
        daysByKey[key] ?? YapAmbientDay(key: key, items: [])
    }

    /// The rail of one day, newest first.
    public func rows(on key: String, filter: YapAmbientFilter = .all) -> [YapAmbientTimelineRow] {
        guard let rail = rails[key] else { return [] }
        switch filter {
        case .all: return rail.all
        case .bookmarked: return rail.bookmarked
        case .visuals: return rail.visuals
        case .activity: return rail.activity
        }
    }

    /// One day as the page draws it, newest first.
    public func blocks(on key: String, filter: YapAmbientFilter = .all) -> [YapAmbientJournalBlock] {
        rails[key]?.blocks[filter] ?? []
    }

    /// The block an item is in with nothing filtered away. A photo in a group is not a row of its own, and
    /// a page told to scroll to it would stay where it is: every jump to an item asks here first.
    public func blockID(ofItem id: String, on key: String) -> String? { rails[key]?.places[id] }

    /// Something was kept from the day. Never said under Privacy Lock.
    public func hasSomething(on key: String) -> Bool { !isPrivacyLocked && !day(key).isEmpty }

    /// Whether the day can be shown. Today always can, and under Privacy Lock only the days with a
    /// meeting besides.
    public func canShow(_ key: String, today: String) -> Bool { key == today || dayIndexByKey[key] != nil }

    /// From the first day of the timeline to its last, with today in it. A clock that was wrong once does
    /// not make it decades long: a day over ten years back, or over one ahead, is not counted.
    public func span(today: String, calendar: Calendar = .current) -> YapAmbientDaySpan {
        guard let date = YapVibesDates.date(fromDayKey: today, calendar: calendar),
              let past = calendar.date(byAdding: .year, value: -YapAmbientDaySpan.yearsBack, to: date),
              let ahead = calendar.date(byAdding: .year, value: 1, to: date) else { return YapAmbientDaySpan(first: today, last: today) }
        let earliest = YapVibesDates.dayKey(for: past, calendar: calendar)
        let latest = YapVibesDates.dayKey(for: ahead, calendar: calendar)
        let first = dayKeys.first { $0 >= earliest } ?? today
        let last = dayKeys.last { $0 <= latest } ?? today
        return YapAmbientDaySpan(first: min(first, today), last: max(last, today))
    }

    /// Every week of `span`, oldest first.
    public func weeks(today: String, calendar: Calendar = .current) -> [YapAmbientWeek] {
        YapAmbientWeek.weeks(in: span(today: today, calendar: calendar), calendar: calendar)
    }

    /// The same as months.
    public func months(today: String, calendar: Calendar = .current) -> [YapAmbientMonth] {
        YapAmbientMonth.months(in: span(today: today, calendar: calendar), calendar: calendar)
    }

    /// There is something from Trace on some day, so its filter has something to show.
    public var hasTrace: Bool { !trace.isEmpty }

    /// How many spans of work, and things made on this iPhone, a day has.
    public func activityCount(on key: String) -> Int { trace[key]?.count ?? 0 }

    /// `While at Office · Xcode · MediaViewer.swift`: what was going on around an item.
    public func context(of item: String, on key: String) -> String? { rails[key]?.contexts[item] }

    /// The nearest day before `key` to step to. Today is always one, with nothing in it or not.
    public func day(before key: String, today: String) -> String? {
        let earlier = dayKey(at: neighbours(of: key).before)
        guard today < key else { return earlier }
        return max(earlier ?? today, today)
    }

    /// The nearest day after `key` to step to. Today is always one, with nothing in it or not.
    public func day(after key: String, today: String) -> String? {
        let later = dayKey(at: neighbours(of: key).after)
        guard today > key else { return later }
        return min(later ?? today, today)
    }

    private func dayKey(at index: Int) -> String? {
        dayKeys.indices.contains(index) ? dayKeys[index] : nil
    }

    /// Where the days on either side of `key` are in `dayKeys`, or would be. A day of the
    /// timeline is looked up. The only other one shown is a today with nothing in it yet: it
    /// comes after them all, unless the clock was set back, and then its place is halved down to.
    private func neighbours(of key: String) -> (before: Int, after: Int) {
        if let index = dayIndexByKey[key] { return (index - 1, index + 1) }
        guard let newest = dayKeys.last, newest > key else { return (dayKeys.count - 1, dayKeys.count) }
        var low = 0
        var high = dayKeys.count - 1
        while low < high {
            let middle = (low + high) / 2
            if dayKeys[middle] < key { low = middle + 1 } else { high = middle }
        }
        return (low - 1, low)
    }
}
