import Foundation

/// Keeps "tomorrow" true when words are used on a later day than they were said.
///
/// "I'll send it tomorrow", said on Monday and inserted on Thursday, meant Tuesday, and that
/// is what is inserted. For the moment text is inserted or suggested, and for nothing else:
/// what is stored stays word for word as it was said. Always give it the stored text. Its
/// own result has been resolved already, and "today" in it is another day's.
///
/// Only what can mean one day is rewritten. Everything else is left as it was said:
///
/// - text used on the day it was said, or dated later than now;
/// - "next Friday", "this weekend", "last night", "in two days";
/// - anything said between midnight and four, when "tomorrow" is as often the day that has
///   already begun, and "tonight" the night that is ending;
/// - names ("USA Today", "The Day After Tomorrow") and a day that is spelled out right
///   after ("tomorrow, Tuesday");
/// - any language but English, whose words these are.
///
/// Not built on `NSDataDetector`: it reads "tomorrow" from the current date and cannot be
/// told that the words are older.
public enum YapRelativeDateResolver {
    /// Before this hour, which day somebody means is anyone's guess.
    static let firstUnambiguousHour = 4

    /// - Parameters:
    ///   - recordedAt: when the words were said.
    ///   - calendar: whose days, and whose time zone, both dates are read in.
    ///   - locale: how a date is written. Nothing is rewritten unless it is English.
    public static func resolve(
        text: String,
        recordedAt: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        guard locale.language.languageCode?.identifier == "en",
              isUsable(recordedAt), isUsable(now),
              calendar.component(.hour, from: recordedAt) >= firstUnambiguousHour else { return text }
        let saidOn = calendar.startOfDay(for: recordedAt)
        guard saidOn < calendar.startOfDay(for: now) else { return text }

        let source = text as NSString
        let matches = expression.matches(in: text, range: NSRange(location: 0, length: source.length))
        let result = NSMutableString(string: text)
        // From the end, so that the ranges before it stay right.
        for match in matches.reversed() {
            let words = source.substring(with: match.range)
            let before = source.substring(to: match.range.location)
            let after = source.substring(from: NSMaxRange(match.range))
            guard let letterCase = LetterCase(of: words),
                  letterCase != .capitalized || startsSentence(after: before),
                  !isFixedExpression(words, between: before, and: after),
                  let meaning = Meaning(words),
                  let day = calendar.date(byAdding: .day, value: meaning.dayOffset, to: saidOn),
                  let resolved = phrase(for: day, part: meaning.part, now: now, calendar: calendar, locale: locale)
            else { continue }
            result.replaceCharacters(in: match.range, with: letterCase.apply(to: resolved, locale: locale))
        }
        return result as String
    }

    // MARK: - Reading

    /// The day a phrase means, counted from the day it was said, and the part of that day.
    private struct Meaning {
        var dayOffset: Int
        var part: String?

        init?(_ phrase: String) {
            let words = phrase.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            guard let last = words.last else { return nil }
            if words.contains("after") {
                dayOffset = 2
            } else if words.contains("before") {
                dayOffset = -2
            } else if last == "today" {
                dayOffset = 0
            } else if last == "tonight" {
                dayOffset = 0
                part = "night"
            } else {
                switch words[0] {
                case "tomorrow": dayOffset = 1
                case "yesterday": dayOffset = -1
                case "this": dayOffset = 0
                default: return nil
                }
                part = words.count > 1 ? last : nil
            }
        }
    }

    private static let expression: NSRegularExpression = {
        let part = "(?:morning|afternoon|evening|night)"
        let gap = "[ \\u00A0]+"
        let phrases = [
            "(?:the\(gap))?day\(gap)after\(gap)tomorrow",
            "(?:the\(gap))?day\(gap)before\(gap)yesterday",
            "(?:tomorrow|yesterday)(?:\(gap)\(part)(?![\\p{L}\\p{N}_-]))?+",
            "this\(gap)(?:morning|afternoon|evening)",
            "today",
            "tonight"
        ].joined(separator: "|")
        let weekday = "(?:mon|tues|wednes|thurs|fri|satur|sun)day"
        // Whole words only, and not a piece of an address or of a longer word. Not when the
        // day follows by name either, nor in "tomorrow week".
        let pattern = "(?<![\\p{L}\\p{N}_@#/.-])(?:\(phrases))(?![\\p{L}\\p{N}_@/-]|\\.[\\p{L}\\p{N}])"
            + "(?!,?\(gap)\\(?\(weekday)\\b)(?!\(gap)week\\b)"
        // The pattern is a constant and the tests run it.
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// "Tomorrow" in the middle of a sentence is part of a name.
    private static func startsSentence(after before: String) -> Bool {
        for character in before.reversed() {
            if character.isNewline || ".!?…:".contains(character) { return true }
            if character.isLetter || character.isNumber { return false }
        }
        return true
    }

    /// "Like there's no tomorrow", "here today, gone tomorrow", "USA TODAY".
    private static func isFixedExpression(_ words: String, between before: String, and after: String) -> Bool {
        let previous = before.suffix(24).lowercased().split(whereSeparator: \.isWhitespace)
        switch words.lowercased() {
        case "tomorrow":
            return previous.last == "no" || previous.suffix(3) == ["here", "today,", "gone"]
        case "today":
            return previous.last == "usa"
                || (previous.last == "here" && after.lowercased().hasPrefix(", gone tomorrow"))
        default:
            return false
        }
    }

    // MARK: - Writing

    private enum LetterCase {
        case lower
        case capitalized
        case upper

        /// `nil` for anything else, such as the capitals of a title.
        init?(of words: String) {
            let rest = words.dropFirst()
            if words == words.lowercased() {
                self = .lower
            } else if words == words.uppercased() {
                self = .upper
            } else if String(rest) == rest.lowercased() {
                self = .capitalized
            } else {
                return nil
            }
        }

        func apply(to phrase: String, locale: Locale) -> String {
            switch self {
            case .lower: return phrase
            case .capitalized: return phrase.prefix(1).uppercased(with: locale) + phrase.dropFirst()
            case .upper: return phrase.uppercased(with: locale)
            }
        }
    }

    /// `day` as somebody would say it now: "today" or "tomorrow" where it is that, its name
    /// within the last six days, and its date before then, when a name could be two days.
    private static func phrase(
        for day: Date,
        part: String?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String? {
        let today = calendar.startOfDay(for: now)
        guard let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: day), to: today).day else {
            return nil
        }
        switch age {
        case 0:
            guard let part else { return "today" }
            return part == "night" ? "tonight" : "this \(part)"
        case -1:
            return part.map { "tomorrow \($0)" } ?? "tomorrow"
        case 1...6:
            let name = formatted(day, template: "EEEE", calendar: calendar, locale: locale)
            return part.map { "\(name) \($0)" } ?? name
        case 7...:
            let isThisYear = calendar.isDate(day, equalTo: now, toGranularity: .year)
            let date = formatted(day, template: isThisYear ? "MMMMd" : "yMMMMd", calendar: calendar, locale: locale)
            return part.map { "the \($0) of \(date)" } ?? date
        default:
            return nil
        }
    }

    private static func formatted(_ day: Date, template: String, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: day)
    }

    /// A date from a damaged file can be far outside what a calendar can count in.
    private static func isUsable(_ date: Date) -> Bool {
        let seconds = date.timeIntervalSinceReferenceDate
        return seconds.isFinite && abs(seconds) < 100_000_000_000
    }
}
