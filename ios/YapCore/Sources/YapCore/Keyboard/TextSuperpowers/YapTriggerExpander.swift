import Foundation

/// Turns a short trigger into what it stands for: `/today` into the date, `;addr` into an
/// address the user saved, and an iOS text shortcut into its phrase.
public struct YapTriggerExpander: Equatable, Sendable {
    /// The triggers that come with Yap.
    public enum DateTrigger: String, CaseIterable, Sendable {
        /// "Dec 21, 2026"
        case today = "/today"
        /// "Dec 21, 2026 at 4:30 PM"
        case now = "/now"
        /// "4:30 PM"
        case time = "/time"
        /// "Dec 22, 2026"
        case tomorrow = "/tmrw"
        /// The first and last day of this week: "Dec 20 – Dec 26, 2026"
        case week = "/week"
    }

    public struct Expansion: Equatable, Sendable {
        /// The trigger as it was typed.
        public var trigger: String
        public var text: String
    }

    public static let maximumTriggers = 200
    public static let maximumTriggerLength = 32
    public static let maximumExpansionLength = 2_000

    /// Lowercased trigger to its text. The user's own go before iOS's shortcuts, and both
    /// before Yap's dates.
    private let custom: [String: String]
    /// Decides the week's first day and the time zone.
    public var calendar: Calendar
    public var locale: Locale

    /// - Parameters:
    ///   - userTriggers: What the user set up, such as `;addr`. One that is empty, too long
    ///     or has a space in it is left out.
    ///   - shortcuts: iOS text replacements: `YapSupplementaryVocabulary.shortcuts`.
    public init(
        userTriggers: [String: String] = [:],
        shortcuts: [String: String] = [:],
        calendar: Calendar = .current,
        locale: Locale = .current
    ) {
        var custom: [String: String] = [:]
        for source in [shortcuts, userTriggers] {
            let usable = source.filter {
                !$0.key.isEmpty && $0.key.count <= Self.maximumTriggerLength
                    && !$0.key.contains(where: \.isWhitespace)
                    && !$0.value.isEmpty && $0.value.count <= Self.maximumExpansionLength
            }
            for key in usable.keys.sorted().prefix(Self.maximumTriggers) {
                custom[key.lowercased()] = usable[key]
            }
        }
        self.custom = custom
        self.calendar = calendar
        self.locale = locale
    }

    /// What `trigger` stands for at `date`, whatever its case. `nil` if it is not one.
    public func expansion(of trigger: String, at date: Date = Date()) -> String? {
        let key = trigger.lowercased()
        if let text = custom[key] { return text }
        return DateTrigger(rawValue: key).flatMap { text(for: $0, at: date) }
    }

    /// The trigger that ends at the cursor and what it stands for. It has to be a word of
    /// its own, so the end of `/usr/now` or `and/today` is left alone.
    public func expansion(forTextBeforeCursor text: String, at date: Date = Date()) -> Expansion? {
        let trigger = String(text.suffix(Self.maximumTriggerLength + 1).reversed().prefix { !$0.isWhitespace }.reversed())
        guard !trigger.isEmpty, trigger.count <= Self.maximumTriggerLength,
              let expanded = expansion(of: trigger, at: date), expanded != trigger
        else { return nil }
        return Expansion(trigger: trigger, text: expanded)
    }

    private func text(for trigger: DateTrigger, at date: Date) -> String? {
        switch trigger {
        case .today:
            return formatted(date, date: .medium)
        case .now:
            return formatted(date, date: .medium, time: .short)
        case .time:
            return formatted(date, time: .short)
        case .tomorrow:
            return calendar.date(byAdding: .day, value: 1, to: date).map { formatted($0, date: .medium) }
        case .week:
            guard let week = calendar.dateInterval(of: .weekOfYear, for: date),
                  let last = calendar.date(byAdding: .day, value: 6, to: week.start)
            else { return nil }
            let sameYear = calendar.component(.year, from: week.start) == calendar.component(.year, from: last)
            let first = sameYear ? formatted(week.start, template: "MMMd") : formatted(week.start, date: .medium)
            return first + " – " + formatted(last, date: .medium)
        }
    }

    private func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        return formatter
    }

    private func formatted(
        _ value: Date, date: DateFormatter.Style = .none, time: DateFormatter.Style = .none
    ) -> String {
        let formatter = formatter()
        formatter.dateStyle = date
        formatter.timeStyle = time
        return plain(formatter.string(from: value))
    }

    private func formatted(_ value: Date, template: String) -> String {
        let formatter = formatter()
        formatter.setLocalizedDateFormatFromTemplate(template)
        return plain(formatter.string(from: value))
    }

    /// iOS puts a narrow no-break space before "PM". Typed text has an ordinary one.
    private func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }
}
