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
/// - names and set phrases, in capitals or not ("USA Today", "TOMORROW NEVER DIES", "no
///   tomorrow"), and a day that is spelled out right after ("tomorrow, Tuesday");
/// - links, addresses and code: "https://example.org/?when=tomorrow", "let tomorrow = 42";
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
        let whole = NSRange(location: 0, length: source.length)
        let matches = expression.matches(in: text, range: whole)
        guard !matches.isEmpty else { return text }
        // All of it is read once, here. For each match there is only what is next to it.
        let units = YapTextUnits(text)
        let fixed = YapTextRanges(fixedExpressions.matches(in: text, range: whole).map(\.range))
        let addresses = YapTextRanges(addresses(in: units))
        let code = YapCodeScanner(text, units: units)
        var phrases: [Meaning: String?] = [:]
        var result = ""
        var end = 0
        for match in matches.map(\.range) {
            let words = source.substring(with: match)
            guard !fixed.intersects(match), !addresses.intersects(match), !code.isCode(at: match),
                  let letterCase = LetterCase(of: words),
                  letterCase != .capitalized || startsSentence(at: match.location, in: units),
                  // In capitals it is the film as often as the day.
                  let meaning = Meaning(words), letterCase != .upper || abs(meaning.dayOffset) < 2
            else { continue }
            if phrases[meaning] == nil {
                let day = calendar.date(byAdding: .day, value: meaning.dayOffset, to: saidOn)
                phrases[meaning] = .some(day.flatMap {
                    phrase(for: $0, part: meaning.part, now: now, calendar: calendar, locale: locale)
                })
            }
            guard let known = phrases[meaning], let resolved = known else { continue }
            result += source.substring(with: NSRange(location: end, length: match.location - end))
            result += letterCase.apply(to: resolved, locale: locale)
            end = NSMaxRange(match)
        }
        return result + source.substring(from: end)
    }

    /// A dictation's text as it is handed over: typed, copied or sent. Not what is stored.
    ///
    /// It is handed over a moment after it was said, so this only ever does something when
    /// that moment had a midnight in it, or when iOS suspended Yap during the clean-up and
    /// the text goes out the next day.
    ///
    /// - Parameters:
    ///   - startedAt: when the recording began.
    ///   - endedAt: when it was stopped. `nil` is not known. Nothing is rewritten then, nor
    ///     when it was still going after midnight: there is no telling which day "tomorrow"
    ///     was said on.
    public static func textForDelivery(
        _ text: String,
        startedAt: Date,
        endedAt: Date?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        guard let endedAt, isUsable(startedAt), isUsable(endedAt), startedAt <= endedAt,
              calendar.isDate(startedAt, inSameDayAs: endedAt) else { return text }
        return resolve(text: text, recordedAt: startedAt, now: now, calendar: calendar, locale: locale)
    }

    // MARK: - Reading

    /// The day a phrase means, counted from the day it was said, and the part of that day.
    private struct Meaning: Hashable {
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
    private static func startsSentence(at location: Int, in text: YapTextUnits) -> Bool {
        var index = location
        while index > 0 {
            if text.isLineBreak(index - 1) || ".!?…:".unicodeScalars.contains(text[index - 1]) { return true }
            if text[index - 1] != "_", text.isNamePart(before: index) { return false }
            index -= 1
        }
        return true
    }

    /// Names and sayings with one of the words in them, however they are capitalized.
    private static let fixedExpressions: NSRegularExpression = {
        let phrases = [
            "usa today", "the today show", "the tonight show",
            "here today,? gone tomorrow", "no tomorrow",
            "(?:edge|world|city|house) of tomorrow", "the tomorrow (?:war|people)",
            "tomorrow never (?:dies|knows|comes)", "tomorrow is another day",
            "yesterday once more", "yesterday['’]s news", "not born yesterday", "\\p{L}+n['’]t born yesterday",
            "like (?:it was |it were )?(?:only )?yesterday"
        ].joined(separator: "|").replacingOccurrences(of: " ", with: "\\s+")
        // As above: a constant that the tests run.
        return try! NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}])(?:\(phrases))(?![\\p{L}\\p{N}])",
            options: [.caseInsensitive]
        )
    }()

    /// Punctuation a sentence puts around a word, which says nothing about the word.
    private static let opening = Set("\"'“”‘’«»([<*_~…—–-¿¡".unicodeScalars)
    private static let closing = Set("\"'“”‘’«»)]>*_~…—–-.,;:!?".unicodeScalars)
    private static let addressMarks = "/\\?&=#@%:;|<>{}[($_~^+"
    private static let addressCharacters = Set(addressMarks.unicodeScalars)

    /// Links, addresses and file names: anything from one space to the next with something in
    /// it that no sentence has. Changing a word of that breaks it. Code that has spaces in it
    /// is for `YapCodeScanner`.
    private static func addresses(in text: YapTextUnits) -> [NSRange] {
        // Most texts have no address in them, and finding that out is quick.
        guard text.contains(anyOf: addressMarks) || text.contains(anyOf: ".") else { return [] }
        var result: [NSRange] = []
        var index = 0
        while index < text.count {
            guard !text.isSpace(index) else {
                index += 1
                continue
            }
            let location = index
            while index < text.count, !text.isSpace(index) { index += 1 }
            var start = location
            var end = index
            while start < end, opening.contains(text[start]) { start += 1 }
            while start < end, closing.contains(text[end - 1]) { end -= 1 }
            let isWeb = end - start >= 4 && text[start + 3] == "."
                && (start..<start + 3).allSatisfy { text[$0] == "w" || text[$0] == "W" }
            if isWeb || (start..<end).contains(where: { addressCharacters.contains(text[$0]) }) {
                result.append(NSRange(location: location, length: index - location))
            }
        }
        return result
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
