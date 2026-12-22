import Foundation

/// The Ambient timeline as the tab draws it: its days, which of them can be stepped to, and
/// the rows of each under every filter, all worked out ahead.
///
/// It is changed when its sources change and only read while a page is being drawn, which is
/// many times a second. A change works out only the days that are different: while Yap is
/// listening that is today, and never the days before it.
///
/// Privacy Lock takes the gaps away before they get here (`YapAmbientTimeline.gapsByDay`), so
/// a day that had nothing else is then not a day of the timeline at all.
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

    /// The days something was kept from, newest first.
    public private(set) var days: [YapAmbientDay] = []
    /// Every day there is something from, or a reason why there is not, oldest first.
    public private(set) var dayKeys: [String] = []
    private var gaps: [String: [YapTimelineGapSpan]] = [:]
    private var rails: [String: Rail] = [:]

    public init() {}

    // MARK: - Changing It

    /// Takes the days as they are now, newest first. Returns the ones whose rows were worked
    /// out again: none when nothing is different.
    @discardableResult
    public mutating func update(days next: [YapAmbientDay]) -> Set<String> {
        let before = Self.itemsByDay(days)
        let after = Self.itemsByDay(next)
        let changed = Self.changedKeys(before, after)
        guard !changed.isEmpty else { return [] }
        days = next
        rebuild(changed, items: after)
        return changed
    }

    /// Takes the gaps of each day as they are now. Returns the days whose rows were worked out
    /// again: none when nothing is different.
    @discardableResult
    public mutating func update(gaps next: [String: [YapTimelineGapSpan]]) -> Set<String> {
        let changed = Self.changedKeys(gaps, next)
        guard !changed.isEmpty else { return [] }
        gaps = next
        rebuild(changed, items: Self.itemsByDay(days))
        return changed
    }

    private mutating func rebuild(_ keys: Set<String>, items: [String: [YapAmbientTimelineItem]]) {
        for key in keys {
            let kept = items[key] ?? []
            let missing = gaps[key] ?? []
            rails[key] = kept.isEmpty && missing.isEmpty ? nil : Rail(items: kept, gaps: missing)
        }
        dayKeys = rails.keys.sorted()
    }

    private static func itemsByDay(_ days: [YapAmbientDay]) -> [String: [YapAmbientTimelineItem]] {
        Dictionary(days.map { ($0.key, $0.items) }, uniquingKeysWith: { first, _ in first })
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
        days.first { $0.key == key } ?? YapAmbientDay(key: key, items: [])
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

    /// The day that was picked, if it is still one of the timeline's, and `nil` (today) if it
    /// is not: Privacy Lock was turned on and it had nothing but gaps, or it was cleared.
    public func selection(_ key: String?) -> String? {
        key.flatMap { dayKeys.contains($0) ? $0 : nil }
    }

    /// The nearest day before `key` to step to. Today is always one, with nothing in it or not.
    public func day(before key: String, today: String) -> String? {
        let earlier = dayKeys.last { $0 < key }
        guard today < key else { return earlier }
        return max(earlier ?? today, today)
    }

    /// The nearest day after `key` to step to. Today is always one, with nothing in it or not.
    public func day(after key: String, today: String) -> String? {
        let later = dayKeys.first { $0 > key }
        guard today > key else { return later }
        return min(later ?? today, today)
    }
}
