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
public struct YapAmbientTimelineSnapshot: Equatable, Sendable {
    /// One day's rows, for each filter.
    private struct Rail: Equatable, Sendable {
        var all: [YapAmbientTimelineRow]
        var bookmarked: [YapAmbientTimelineRow]
        var visuals: [YapAmbientTimelineRow]

        init(items: [YapAmbientTimelineItem], gaps: [YapTimelineGapSpan]) {
            all = YapAmbientTimeline.rows(items, gaps: gaps, filter: .all)
            bookmarked = YapAmbientTimeline.rows(items, gaps: gaps, filter: .bookmarked)
            visuals = YapAmbientTimeline.rows(items, gaps: gaps, filter: .visuals)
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
    /// Every day there is something from, or a reason why there is not, oldest first.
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
    private var rails: [String: Rail] = [:]

    public init() {}

    // MARK: - Changing It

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

    /// Picks the day to show: `nil`, or a day the timeline does not have, is today.
    public mutating func select(_ key: String?) {
        selectedDay = key.flatMap { rails[$0] == nil ? nil : $0 }
    }

    /// Searches every day for `text`. After that only the days that change are searched again.
    public mutating func search(for text: String) {
        let needle = Self.needle(text)
        let isSame = needle == Self.needle(query)
        query = text
        guard !isSame else { return }
        found = needle.isEmpty ? nil : days.compactMap { Self.matches(in: $0, for: needle) }
    }

    private mutating func rebuild(_ keys: Set<String>) {
        var daysCameOrWent = false
        for key in keys {
            let kept = daysByKey[key]?.items ?? []
            let missing = gaps[key] ?? []
            let rail = kept.isEmpty && missing.isEmpty ? nil : Rail(items: kept, gaps: missing)
            if (rail == nil) != (rails[key] == nil) { daysCameOrWent = true }
            rails[key] = rail
        }
        guard daysCameOrWent else { return }
        dayKeys = rails.keys.sorted()
        dayIndexByKey = Dictionary(uniqueKeysWithValues: dayKeys.enumerated().map { ($1, $0) })
        select(selectedDay)
    }

    private mutating func search(_ changed: Set<String>) {
        guard let found else { return }
        let needle = Self.needle(query)
        let before = Dictionary(uniqueKeysWithValues: found.map { ($0.key, $0) })
        self.found = days.compactMap { day in
            changed.contains(day.key) ? Self.matches(in: day, for: needle) : before[day.key]
        }
    }

    private static func needle(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matches(in day: YapAmbientDay, for needle: String) -> FoundDay? {
        let items = YapAmbientTimeline.search(day.items, for: needle)
        return items.isEmpty ? nil : FoundDay(key: day.key, rows: items.map(YapAmbientTimelineRow.item))
    }

    private static func changedKeys<Value: Equatable>(_ before: [String: Value], _ after: [String: Value]) -> Set<String> {
        Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
    }

    // MARK: - Reading It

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
        }
    }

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
