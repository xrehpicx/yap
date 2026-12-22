import Foundation

// The rhythm and speed cards of the Vibes tab: when in the week the user is at their sharpest,
// how fast they speak and type, and how long a dictation takes from its start to its send.
// Worked out on this iPhone, from times and counts. No word that was said or typed is in it.

/// How fast words came, over the stretches that were timed.
public struct YapVibesPace: Equatable, Sendable {
    /// The middle one: a single very long or very short stretch does not move it.
    public let wordsPerMinute: Int
    public let sampleCount: Int

    init?(_ samples: [YapCadenceSample]) {
        let sorted = samples.compactMap(\.wordsPerMinute).sorted()
        guard sorted.count >= Self.minimumSamples else { return nil }
        let middle = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        wordsPerMinute = Int(median.rounded())
        sampleCount = sorted.count
    }

    /// Fewer than this is not yet a pace.
    static let minimumSamples = 3
}

public struct YapVibesInsights: Equatable, Sendable {
    public struct Speeds: Equatable, Sendable {
        public var speaking: YapVibesPace?
        public var typing: YapVibesPace?
        public var startToSend: YapDictationSendLatencyStats

        public var isEmpty: Bool { speaking == nil && typing == nil && startToSend.sampleCount == 0 }
    }

    /// Privacy Lock is on. Nothing else in here says anything then.
    public let isPrivacyLocked: Bool
    public let rhythm: YapCircadianHeatmapResult
    public let last7Days: Speeds
    public let last30Days: Speeds
    public let startToSend: YapDictationSendLatencySummary

    /// With Privacy Lock on. It carries no time and no count.
    public static let locked = YapVibesInsights(
        isPrivacyLocked: true, rhythm: .locked,
        last7Days: Speeds(startToSend: .init()), last30Days: Speeds(startToSend: .init()), startToSend: .init()
    )

    /// Before anything has been read.
    public static let empty = make(dictations: [], bookmarks: [], typing: [], sends: [], isPrivacyLocked: false)

    /// Reads what the keyboard has timed and puts it with what Yap has in hand. Under Privacy
    /// Lock nothing is read. Not on the main thread.
    public static func load(
        from store: YapSharedStore, dictations: [YapDictationItem], bookmarks: [YapMomentBookmark],
        now: Date = Date(), calendar: Calendar = .current
    ) -> YapVibesInsights {
        guard !YapDrawerSharedFiles(store: store).isPrivacyLocked else { return .locked }
        return make(
            dictations: dictations,
            bookmarks: bookmarks,
            typing: YapCircadianSampleStore.keyboard(in: store).loadSamples(now: now),
            sends: YapDictationSendLatencyStore(store: store).load(now: now),
            isPrivacyLocked: false, now: now, calendar: calendar
        )
    }

    public static func make(
        dictations: [YapDictationItem], bookmarks: [YapMomentBookmark], typing: [YapCadenceSample],
        sends: [YapDictationSendSample], isPrivacyLocked: Bool, now: Date = Date(), calendar: Calendar = .current
    ) -> YapVibesInsights {
        guard !isPrivacyLocked else { return .locked }
        let spoken = dictations.compactMap(sample)
        let marks = bookmarks.map {
            YapCadenceSample(id: $0.id, timestamp: $0.timestamp, source: .markMoment, deviceOrigin: .iphone)
        }
        let summary = YapDictationSendLatencySummary(samples: sends, now: now, calendar: calendar)

        func speeds(days: Double, _ latency: YapDictationSendLatencyStats) -> Speeds {
            let start = now.addingTimeInterval(-days * 86_400)
            func recent(_ samples: [YapCadenceSample]) -> [YapCadenceSample] {
                samples.filter { $0.timestamp >= start && $0.timestamp <= now }
            }
            return Speeds(
                speaking: YapVibesPace(recent(spoken)), typing: YapVibesPace(recent(typing)), startToSend: latency
            )
        }
        return YapVibesInsights(
            isPrivacyLocked: false,
            rhythm: YapCircadianHeatmapEngine(calendar: calendar).analyze(
                samples: spoken + marks + typing, now: now, isPrivacyLocked: false
            ),
            last7Days: speeds(days: 7, summary.last7Days),
            last30Days: speeds(days: 30, summary.last30Days),
            startToSend: summary
        )
    }

    /// A dictation as a moment of speaking. `nil` for one with no length, as from an earlier
    /// build or the Mac, or too short to have a pace.
    private static func sample(_ item: YapDictationItem) -> YapCadenceSample? {
        let words = item.wordCount
        guard words >= 4, item.durationSeconds.isFinite, item.durationSeconds >= 1 else { return nil }
        return YapCadenceSample(
            id: item.id, timestamp: item.createdAt, source: .dictation,
            deviceOrigin: item.source == .mac ? .mac : .iphone,
            wordsPerMinute: Double(words) / item.durationSeconds * 60
        )
    }
}

// MARK: - The Grid

/// The heatmap as it is drawn: a row for each weekday, in the calendar's own order, and a
/// column for each hour.
public struct YapVibesHeatmapGrid: Equatable, Sendable {
    /// How many strengths are drawn. 0 is a time with nothing in it.
    public static let levelCount = 5

    public struct Row: Equatable, Identifiable, Sendable {
        /// 0 is Sunday.
        public let weekday: Int
        public let name: String
        public let shortName: String
        /// `0...1` for each hour from midnight.
        public let hours: [Double]

        public var id: Int { weekday }

        /// The hour the row is strongest in. `nil` for a day with nothing in it.
        public var peakHour: Int? {
            guard let highest = hours.max(), highest > 0 else { return nil }
            return hours.firstIndex(of: highest)
        }
    }

    public let rows: [Row]

    public init(_ heatmap: YapCircadianHeatmap, calendar: Calendar = .current) {
        let names = calendar.standaloneWeekdaySymbols
        let short = calendar.veryShortStandaloneWeekdaySymbols
        let first = calendar.firstWeekday - 1
        rows = heatmap.weekdayHours.indices.map { offset in
            let weekday = (first + offset) % heatmap.weekdayHours.count
            return Row(
                weekday: weekday,
                name: names.indices.contains(weekday) ? names[weekday] : "",
                shortName: short.indices.contains(weekday) ? short[weekday] : "",
                hours: heatmap.weekdayHours[weekday]
            )
        }
    }

    /// 0 for nothing, then 1 to 4.
    public static func level(_ value: Double) -> Int {
        guard value > 0.02 else { return 0 }
        return min(Int(value * Double(levelCount - 1)) + 1, levelCount - 1)
    }

    /// "2 PM", or "14" where the clock runs to 24.
    public static func hourLabel(_ hour: Int, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style = Date.FormatStyle.dateTime.hour()
        style.timeZone = calendar.timeZone
        style.locale = locale
        // A day in the middle of January, when no clock changes.
        let day = DateComponents(year: 2026, month: 1, day: 15, hour: hour)
        guard let date = calendar.date(from: day) else { return "\(hour)" }
        return date.formatted(style)
    }
}
