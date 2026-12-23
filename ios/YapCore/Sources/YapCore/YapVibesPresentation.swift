import Foundation

// What the Vibes tab says and in what order: the rows of Meetings & Moments under their
// days, the one line of facts of each, today's numbers, and where the page came from. Only
// words and order; how it looks is in the app.

/// Which rows of "Meetings & Moments" are listed.
public enum YapVibesFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case meetings = "Meetings"
    case moments = "Moments"

    public var id: String { rawValue }

    public func includes(_ meeting: YapVibesMeeting) -> Bool {
        switch self {
        case .all: return true
        case .meetings: return !meeting.isAmbient
        case .moments: return meeting.isAmbient
        }
    }
}

/// The meetings and moments of one day, under one header.
public struct YapVibesMomentDay: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public var key: String
    /// "Today", "Yesterday", "Mon, Dec 8".
    public var label: String
    public var meetings: [YapVibesMeeting]

    public var id: String { key }
}

public enum YapVibesPresentation {
    // MARK: Rows

    /// The rows of a list, in the order they come.
    ///
    /// - Parameters:
    ///   - query: looked for in the title, the mood, the sounds and what the Mac wrote. A
    ///     locked moment is found by none of it: that it is there is not an answer.
    ///   - title: what a row is called, when it was given another name on this iPhone.
    public static func listed(
        _ meetings: [YapVibesMeeting],
        filter: YapVibesFilter = .all,
        query: String = "",
        title: (YapVibesMeeting) -> String = \.title
    ) -> [YapVibesMeeting] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func has(_ text: String?) -> Bool {
            text?.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return meetings.filter { meeting in
            guard filter.includes(meeting) else { return false }
            guard !needle.isEmpty else { return true }
            guard !meeting.isLocked else { return false }
            return has(title(meeting)) || has(meeting.dominantMoodLabel) || has(meeting.summary)
                || meeting.sounds.contains { has($0.label) } || meeting.highlights.contains { has($0) }
        }
    }

    /// The rows under their days. The day is the one their time is read in, this iPhone's: a
    /// row that says 12:30 AM is never under the day before.
    public static func days(
        _ meetings: [YapVibesMeeting], now: Date = Date(), calendar: Calendar = .current
    ) -> [YapVibesMomentDay] {
        var order: [String] = []
        var groups: [String: [YapVibesMeeting]] = [:]
        for meeting in meetings {
            let key = meeting.createdDate.map { YapVibesDates.dayKey(for: $0, calendar: calendar) } ?? meeting.date ?? ""
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(meeting)
        }
        return order.map { key in
            YapVibesMomentDay(
                key: key,
                label: key.isEmpty ? "Earlier" : YapMeetingLibrary.dayLabel(key, now: now, calendar: calendar),
                meetings: groups[key] ?? []
            )
        }
    }

    /// "8:02 PM · 5 min · 3 speakers". The day is in the header over it.
    public static func meta(
        _ meeting: YapVibesMeeting, calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        var parts: [String] = []
        if let date = meeting.createdDate {
            parts.append(date.formatted(Date.FormatStyle(
                date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone
            )))
        }
        if meeting.durationSeconds > 0 { parts.append(YapEditorialFormat.duration(meeting.durationSeconds)) }
        if !meeting.isLocked, meeting.speakerCount > 0 {
            parts.append(YapEditorialFormat.count(meeting.speakerCount, "speaker"))
        }
        return parts.joined(separator: " · ")
    }

    /// "Calm 82", or "Calm" without a score.
    public static func mood(_ label: String?, chillScore: Int?) -> String? {
        guard let label, !label.isEmpty else { return nil }
        return chillScore.map { "\(label) \($0)" } ?? label
    }

    // MARK: Sounds

    /// Each sound once, under one name, most heard first.
    public static func sounds(_ sounds: [YapVibesSoundTag]) -> [YapVibesSoundTag] {
        var order: [String] = []
        var merged: [String: YapVibesSoundTag] = [:]
        for sound in sounds {
            let label = sound.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = label.lowercased()
            guard !key.isEmpty else { continue }
            if merged[key] == nil {
                order.append(key)
                merged[key] = YapVibesSoundTag(label: label, category: sound.category, count: sound.count)
            } else {
                merged[key]?.count += sound.count
            }
        }
        let first = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        return order.sorted { a, b in
            let (left, right) = (merged[a]?.count ?? 0, merged[b]?.count ?? 0)
            return left != right ? left > right : (first[a] ?? 0) < (first[b] ?? 0)
        }.compactMap { merged[$0] }
    }

    /// The sound heard most, and how many others there were: "Dog +2".
    public static func soundChip(_ all: [YapVibesSoundTag]) -> (sound: YapVibesSoundTag, text: String)? {
        let distinct = sounds(all)
        guard let first = distinct.first else { return nil }
        return (first, distinct.count > 1 ? "\(first.label) +\(distinct.count - 1)" : first.label)
    }

    // MARK: Days

    /// How a day felt, by share: the user's own voice, or else the room, or else the one mood
    /// that is known.
    public static func moods(of day: YapVibesDay) -> [YapVibesMoodShare] {
        if !day.moods.isEmpty { return day.moods }
        if !day.conversationMoods.isEmpty { return day.conversationMoods }
        return day.vibeMood.map { [YapVibesMoodShare(mood: $0.rawValue, label: $0.label, count: 1, fraction: 1)] } ?? []
    }

    /// "TODAY · WED DEC 23".
    public static func eyebrow(_ key: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = YapVibesDates.date(fromDayKey: key, calendar: calendar) else { return key }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE MMM d"
        let day = formatter.string(from: date).uppercased()
        return key == YapVibesDates.dayKey(for: now, calendar: calendar) ? "TODAY · \(day)" : day
    }

    /// The day's chill score against the last day before it that has one.
    public static func chillChange(
        of day: YapVibesDay, daily: [YapVibesDailyPoint]
    ) -> (change: Int, since: String)? {
        guard let score = day.chillScore,
              let before = daily.filter({ $0.date < day.date && $0.chillScore != nil }).max(by: { $0.date < $1.date }),
              let earlier = before.chillScore else { return nil }
        return (score - earlier, before.date)
    }

    /// "12 dictations · 2 meetings · 5 moments · 3,120 words".
    public static func counts(of day: YapVibesDay) -> String {
        var parts: [String] = []
        func add(_ value: Int, _ name: String) {
            if value > 0 { parts.append(YapEditorialFormat.count(value, name)) }
        }
        add(day.dictationCount, "dictation")
        add(day.meetingCount, "meeting")
        add(day.ambientCount, "moment")
        if day.lockedCount > 0 { parts.append("\(day.lockedCount) locked") }
        if day.wordCount > 0 { parts.append(YapEditorialFormat.words(day.wordCount)) }
        return parts.isEmpty ? "Nothing heard yet" : parts.joined(separator: " · ")
    }

    // MARK: Status

    /// How this iPhone and its Mac stand.
    public enum Link: Equatable, Sendable {
        case unpaired
        case idle
        case syncing
        case unreachable
        /// Nothing is synced until the Mac or this iPhone is updated. What to say about it.
        case needsUpdate(String)
    }

    /// "MacBook Pro · Synced 2 min ago", "Not reachable · showing saved Vibes", or "This
    /// iPhone only".
    public static func status(
        _ link: Link, macName: String, lastSyncedAt: Double?, now: Date = Date()
    ) -> String {
        let name = macName.isEmpty ? "Your Mac" : macName
        switch link {
        case .unpaired: return "This iPhone only"
        case .unreachable: return "Not reachable · showing saved Vibes"
        case .needsUpdate(let what): return "\(what) · showing saved Vibes"
        case .syncing: return "\(name) · Syncing…"
        case .idle:
            guard let lastSyncedAt else { return "\(name) · Not synced yet" }
            return "\(name) · Synced " + YapSyncStatusFormatter.relative(seconds: now.timeIntervalSince1970 - lastSyncedAt)
        }
    }
}
