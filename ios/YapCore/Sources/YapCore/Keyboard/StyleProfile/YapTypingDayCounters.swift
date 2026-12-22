import Foundation

/// How much was written on one day, and how. Only counts: no word is in here.
public struct YapTypingDayCounters: Codable, Equatable, Hashable, Sendable {
    /// The day as a number: 20261221. Days in order are numbers in order.
    public private(set) var day: Int
    /// Words typed key by key.
    public var typedWords = 0
    public var swipedWords = 0
    public var dictatedWords = 0
    /// Words by the hour of the day, dictated ones included. Always 24.
    public private(set) var hourlyActivity = [Int](repeating: 0, count: 24)
    /// The dictated ones among `hourlyActivity`. Always 24.
    public private(set) var hourlyVoice = [Int](repeating: 0, count: 24)
    public var autocorrectAccepts = 0
    public var swipeTunesApplied = 0
    /// How often Yap left the user's own shorthand alone.
    public var shorthandProtectedCount = 0

    public init(day: Int = 0) {
        self.day = max(0, day)
    }

    enum Source {
        case typed, swiped, dictated
    }

    mutating func add(_ words: Int, _ source: Source, hour: Int) {
        guard words > 0, hourlyActivity.indices.contains(hour) else { return }
        // No one says or types more than this at once; it also keeps every sum in range.
        let words = min(words, 10_000)
        switch source {
        case .typed: typedWords += words
        case .swiped: swipedWords += words
        case .dictated:
            dictatedWords += words
            hourlyVoice[hour] += words
        }
        hourlyActivity[hour] += words
    }

    /// Every count in the range the file has room for.
    func bounded() -> YapTypingDayCounters {
        var copy = self
        func bounded(_ value: Int) -> Int { min(max(value, 0), YapTextingStyleState.countLimit) }
        copy.typedWords = bounded(typedWords)
        copy.swipedWords = bounded(swipedWords)
        copy.dictatedWords = bounded(dictatedWords)
        copy.hourlyActivity = hourlyActivity.map(bounded)
        copy.hourlyVoice = zip(hourlyVoice, copy.hourlyActivity).map { min(bounded($0), $1) }
        copy.autocorrectAccepts = bounded(autocorrectAccepts)
        copy.swipeTunesApplied = bounded(swipeTunesApplied)
        copy.shorthandProtectedCount = bounded(shorthandProtectedCount)
        return copy
    }

    /// The days added together.
    static func total(of days: some Sequence<YapTypingDayCounters>) -> YapTypingDayCounters {
        var total = YapTypingDayCounters()
        for day in days.lazy.map({ $0.bounded() }) {
            total.typedWords += day.typedWords
            total.swipedWords += day.swipedWords
            total.dictatedWords += day.dictatedWords
            for hour in 0..<24 {
                total.hourlyActivity[hour] += day.hourlyActivity[hour]
                total.hourlyVoice[hour] += day.hourlyVoice[hour]
            }
            total.autocorrectAccepts += day.autocorrectAccepts
            total.swipeTunesApplied += day.swipeTunesApplied
            total.shorthandProtectedCount += day.shorthandProtectedCount
        }
        return total
    }

    // MARK: Dates

    /// The day `date` falls on where `calendar` is, always counted in the Gregorian
    /// calendar so that days stay in order for everyone.
    static func key(for date: Date, calendar: Calendar) -> Int {
        let parts = gregorian(calendar).dateComponents([.year, .month, .day], from: usable(date))
        return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }

    static func hour(of date: Date, calendar: Calendar) -> Int {
        min(max(gregorian(calendar).component(.hour, from: usable(date)), 0), 23)
    }

    /// The first of the last `days` days, today among them.
    static func firstKey(ofLast days: Int, now: Date, calendar: Calendar) -> Int {
        let gregorian = gregorian(calendar)
        let first = gregorian.date(byAdding: .day, value: 1 - min(max(days, 1), 366), to: usable(now))
        return key(for: first ?? now, calendar: calendar)
    }

    private static func gregorian(_ calendar: Calendar) -> Calendar {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian
    }

    private static func usable(_ date: Date) -> Date {
        Date(timeIntervalSince1970: TimeInterval(YapStyleWeight.seconds(date)))
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case day = "d", typedWords = "t", swipedWords = "s", dictatedWords = "v"
        case hourlyActivity = "h", hourlyVoice = "hv"
        case autocorrectAccepts = "a", swipeTunesApplied = "c", shorthandProtectedCount = "p"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(day: c.yapInt(.day) ?? 0)
        typedWords = c.yapInt(.typedWords) ?? 0
        swipedWords = c.yapInt(.swipedWords) ?? 0
        dictatedWords = c.yapInt(.dictatedWords) ?? 0
        func hours(_ key: CodingKeys) -> [Int] {
            guard let hours = try? c.decode([Int].self, forKey: key), hours.count == 24 else {
                return [Int](repeating: 0, count: 24)
            }
            return hours
        }
        hourlyActivity = hours(.hourlyActivity)
        hourlyVoice = hours(.hourlyVoice)
        autocorrectAccepts = c.yapInt(.autocorrectAccepts) ?? 0
        swipeTunesApplied = c.yapInt(.swipeTunesApplied) ?? 0
        shorthandProtectedCount = c.yapInt(.shorthandProtectedCount) ?? 0
        self = bounded()
    }
}
