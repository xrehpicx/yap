import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What a question to Lyla is about: who, when, and what. Read here, with rules, before any model is
// asked: a small model that is handed the wrong lines writes the wrong answer very well.
//
// Lyla has nothing to do with the mesh. She is in this module because it is the app's alone, and her chat
// is one of the chats. Nothing of hers ever goes over a link to somebody else.

enum YapLylaText {
    private static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "from", "by", "about",
        "as", "is", "are", "was", "were", "be", "been", "am", "it", "its", "it's", "this", "that", "these", "those",
        "i", "i'm", "i'll", "me", "my", "you", "your", "we", "we'll", "our", "us", "he", "him", "his", "she", "her",
        "they", "them", "their", "just", "very", "really", "also", "then", "there", "do", "does", "did", "have", "has",
        "had", "will", "would", "could", "should", "can", "may", "might", "if", "please", "thanks", "thank",
    ]
    private static let numberWords: [String: String] = [
        "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "ten": "10", "eleven": "11", "twelve": "12", "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
    ]

    /// "She", "both", "there": a word that is nobody's name, wherever it stands.
    static func isSmall(_ word: String) -> Bool { stopwords.contains(word) || starters.contains(word) }
    private static let starters: Set<String> = [
        "both", "everyone", "everybody", "nobody", "nothing", "no", "not", "yes", "one", "two", "some", "someone", "somebody", "all", "each", "another",
        "other", "others", "later", "earlier", "after", "before", "when", "while", "who", "what", "where", "which", "how", "why", "here", "now", "only", "it", "most",
    ]

    static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// How many letters have to be put in, taken out, changed, or swapped with the one beside them, to make one word
    /// of the other.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var before = [Int](repeating: 0, count: b.count + 1), last = Array(0...b.count)
        for i in 1...a.count {
            var row = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                row[j] = min(last[j] + 1, row[j - 1] + 1, last[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { row[j] = min(row[j], before[j - 2] + 1) }
            }
            (before, last) = (last, row)
        }
        return last[b.count]
    }

    /// Whether `word` is `right` with a letter wrong: one in a word of five or more, two in one of seven or more. It
    /// begins as the right one does, as a word that is typed wrong nearly always does: "heating" is not "meeting".
    static func isMisspelt(_ word: String, _ right: String, most allowed: Int = 2) -> Bool {
        let most = min(allowed, word.count >= 7 ? 2 : word.count >= 5 ? 1 : 0)
        guard most > 0, word != right, word.first == right.first, abs(word.count - right.count) <= most else { return false }
        return distance(word, right) <= most
    }

    /// Words of a question that are long enough to be known with a letter wrong, and that no word for a subject is
    /// mistaken for. "Heppened" is one of them. "Hardened" is two letters from "happened" and is not, so most of
    /// them are only known by one.
    private static let known = [
        "yesterday", "wednesday", "thursday", "saturday", "tuesday", "afternoon", "summarize", "summarise", "happened", "happening",
        "mentioned", "discussed", "promised", "remember", "anything", "everything", "overview", "highlights",
    ]
    private static let knownByTwo: Set<String> = ["yesterday", "wednesday", "afternoon", "summarize", "summarise", "everything", "highlights"]

    /// The same words, those written right that were plainly meant: "summerize yestrday" asks for yesterday, and
    /// not for what was said about a summer.
    static func mended(_ words: [String]) -> [String] {
        words.map { word in known.first { isMisspelt(word, $0, most: knownByTwo.contains($0) ? 2 : 1) } ?? word }
    }

    /// Lowercased, without accents, and without the "'s" of "Pooja's". Scripts written without spaces
    /// give one for each character.
    static func words(_ text: String) -> [String] {
        var words: [String] = [], word = ""
        func close() {
            var done = Substring(word)
            while done.first == "'" { done = done.dropFirst() }
            while done.last == "'" { done = done.dropLast() }
            if done.hasSuffix("'s") { done = done.dropLast(2) }
            if !done.isEmpty { words.append(String(done)) }
            word = ""
        }
        for character in text.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) {
            if let scalar = character.unicodeScalars.first, isUnspaced(scalar) {
                close()
                words.append(String(character))
            } else if character.isLetter || character.isNumber || character == "'" {
                word.append(character)
            } else { close() }
        }
        close()
        return words
    }

    private static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x0E00...0x0E7F: return true
        default: return false
        }
    }

    /// The beginnings of the words that say something, a verb the same in every form.
    static func stems(_ words: [String]) -> Set<String> {
        Set(words.filter { !stopwords.contains($0) }.map { word in
            var stem = word
            if let ending = ["ing", "ed", "es", "s", "e"].first(where: { word.hasSuffix($0) && word.count - $0.count >= 3 }) {
                stem = String(word.dropLast(ending.count))
            }
            // "Shipped" is "ship".
            if stem.count > 3, let last = stem.last, stem.dropLast().last == last { stem.removeLast() }
            return String(stem.prefix(6))
        })
    }

    /// Every number, so "two" and "2" are the same one. "One" is left out: as often as not it is none.
    static func numbers(_ text: String) -> Set<String> {
        let digits = matches(#"\d+(?:[.,:]\d+)*"#, in: text).map { $0.replacingOccurrences(of: ",", with: "") }
        return Set(digits + words(text).compactMap { numberWords[$0] })
    }

    static func number(_ word: String) -> Int? {
        if let number = Int(word) { return number }
        if ["a", "an", "one"].contains(word) { return 1 }
        if ["couple", "few"].contains(word) { return word == "few" ? 3 : 2 }
        return numberWords[word].flatMap(Int.init)
    }

    /// About three bytes a token, which counts high for every script.
    static func tokens(_ text: String) -> Int { (text.utf8.count + 2) / 3 }

    /// The beginning of `text`, cut between words, at most `limit` tokens long.
    static func clipped(_ text: String, toTokens limit: Int) -> String {
        guard tokens(text) > limit else { return text }
        var cut = "", kept = ""
        for character in text {
            guard (cut.utf8.count + String(character).utf8.count + 3) <= limit * 3 else { break }
            if character.isWhitespace { kept = cut }
            cut.append(character)
        }
        return (kept.count > cut.count / 2 ? kept : cut).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

// MARK: - When

/// The time a question names: "yesterday evening", "the last 2 days", "on Monday", "12 December".
public struct YapLylaWhen: Equatable, Sendable {
    public let range: Range<Date>
    /// As it is said back: "yesterday", "in the last 2 days".
    public let phrase: String
    /// The words it was read from. They say nothing about the subject.
    let words: Set<String>

    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let months = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
    ]
    /// "By Friday" is when something is due, and not when it was said.
    private static let due: Set<String> = ["by", "until", "till", "before", "for", "next", "due", "coming"]
    private static let parts: [String: (from: Int, until: Int)] = [
        "morning": (4, 12), "afternoon": (12, 17), "evening": (17, 24), "tonight": (17, 28), "night": (18, 28),
    ]

    public static func read(_ question: String, now: Date, calendar: Calendar = .current) -> YapLylaWhen? {
        let words = YapLylaText.mended(YapLylaText.words(question)), today = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: today) ?? today }
        func made(_ start: Date, _ end: Date, _ phrase: String, _ used: [String]) -> YapLylaWhen? {
            start < end ? YapLylaWhen(range: start..<end, phrase: phrase, words: Set(used)) : nil
        }
        /// A day, or the part of it that is named as well.
        func days(_ offset: Int, _ phrase: String, _ used: [String]) -> YapLylaWhen? {
            let part = words.first { parts[$0] != nil }
            guard let part, let hours = parts[part],
                  let start = calendar.date(byAdding: .hour, value: hours.from, to: day(offset)),
                  let end = calendar.date(byAdding: .hour, value: hours.until, to: day(offset)) else {
                return made(day(offset), day(offset + 1), phrase, used)
            }
            return made(start, end, "\(phrase) \(part)", used + [part])
        }

        if let place = words.firstIndex(of: "yesterday") {
            if place >= 2, words[place - 2] == "day", words[place - 1] == "before" {
                return days(-2, "the day before yesterday", ["day", "before", "yesterday"])
            }
            if place >= 1, words[place - 1] == "since" { return made(day(-1), day(1), "since yesterday", ["since", "yesterday"]) }
            return days(-1, "yesterday", ["yesterday"])
        }
        if words.contains("tonight") { return days(0, "today", ["tonight"]).map { YapLylaWhen(range: $0.range, phrase: "tonight", words: $0.words) } }
        for index in words.indices where words[index] == "last" && index + 1 < words.count && words[index + 1] == "night" {
            return days(-1, "last", ["last", "night"])
        }
        if let span = span(words, now: now, today: today, calendar: calendar) { return span }
        if words.contains("today") { return days(0, "today", ["today"]) }
        for index in words.indices.dropFirst() where words[index - 1] == "this" && parts[words[index]] != nil {
            return days(0, "this", ["this", words[index]])
        }
        if let named = period(words, now: now, day: day, calendar: calendar) { return named }
        if let date = date(words, now: now, calendar: calendar) { return date }

        for (index, word) in words.enumerated() {
            guard let weekday = weekdays.firstIndex(of: word) else { continue }
            let before = index > 0 ? words[index - 1] : ""
            guard !due.contains(before) else { continue }
            var back = (calendar.component(.weekday, from: now) - (weekday + 1) + 7) % 7
            if back == 0, before == "last" { back = 7 }
            // "This Friday" on a Wednesday is still to come.
            if before == "this", back > (calendar.component(.weekday, from: now) - calendar.firstWeekday + 7) % 7 { continue }
            let name = word.capitalized
            if before == "since" { return made(day(-back), day(1), "since \(name)", ["since", word]) }
            return days(-back, "on \(name)", [before == "last" || before == "this" ? before : word, word])
        }
        return nil
    }

    /// "The last 2 days", "past three hours", "two days ago".
    private static func span(_ words: [String], now: Date, today: Date, calendar: Calendar) -> YapLylaWhen? {
        let units: [String: Calendar.Component] = [
            "minute": .minute, "hour": .hour, "day": .day, "week": .weekOfYear, "month": .month, "year": .year,
        ]
        for (index, word) in words.enumerated() {
            guard let unit = units[word] ?? units[String(word.dropLast())].flatMap({ word.hasSuffix("s") ? $0 : nil }) else { continue }
            var place = index - 1
            if place >= 0, words[place] == "of" { place -= 1 }
            guard place >= 0, let count = YapLylaText.number(words[place]), (1...366).contains(count) else {
                // "The past day", "the last hour". A week or a month by itself is one of the calendar's.
                guard index > 0, words[index - 1] == "past" || (words[index - 1] == "last" && [.hour, .minute, .day].contains(unit)) else { continue }
                let start = calendar.date(byAdding: unit, value: -1, to: now) ?? now
                return YapLylaWhen(range: start..<now.addingTimeInterval(1), phrase: "in the last \(word)", words: ["past", "last", word])
            }
            var used = Set(words[place...index])
            if index + 1 < words.count, words[index + 1] == "ago" {
                used.insert("ago")
                guard let then = calendar.date(byAdding: unit, value: -count, to: now) else { return nil }
                let phrase = "\(words[place...index].joined(separator: " ")) ago"
                switch unit {
                case .minute, .hour:
                    // About then: "an hour ago" is not to the minute.
                    let slack: TimeInterval = unit == .hour ? 2_700 : 900
                    return YapLylaWhen(range: then.addingTimeInterval(-slack)..<min(now, then.addingTimeInterval(slack)).addingTimeInterval(1), phrase: phrase, words: used)
                default:
                    let start = calendar.startOfDay(for: then), days = unit == .day ? 1 : unit == .weekOfYear ? 4 : 14
                    guard let from = calendar.date(byAdding: .day, value: unit == .day ? 0 : -days + 1, to: start),
                          let end = calendar.date(byAdding: .day, value: days, to: start) else { return nil }
                    return YapLylaWhen(range: from..<end, phrase: phrase, words: used)
                }
            }
            var lead = place - 1
            if lead >= 0, words[lead] == "a" { lead -= 1 }
            guard lead >= 0, ["last", "past", "previous", "recent"].contains(words[lead]) else { continue }
            used.formUnion(words[lead...index])
            guard let then = calendar.date(byAdding: unit, value: -count, to: now) else { return nil }
            // "The last 2 days" are whole ones: the morning of the day before yesterday is among them.
            let start = [.minute, .hour].contains(unit) ? then : calendar.startOfDay(for: then)
            let said = count == 1 ? word : "\(count) \(word)"
            return YapLylaWhen(range: start..<now.addingTimeInterval(1), phrase: "in the last \(said)", words: used)
        }
        return nil
    }

    /// "This week", "last weekend", "last month", "lately".
    private static func period(_ words: [String], now: Date, day: (Int) -> Date, calendar: Calendar) -> YapLylaWhen? {
        for (index, word) in words.enumerated() {
            if ["lately", "recently"].contains(word) { return YapLylaWhen(range: day(-7)..<day(1), phrase: "in the last week", words: [word]) }
            guard index > 0, ["this", "last", "past"].contains(words[index - 1]) else { continue }
            let lead = words[index - 1], used: Set<String> = [lead, word]
            if word == "weekend" {
                // Saturday and Sunday, the ones that are over or going on.
                let back = calendar.component(.weekday, from: now) % 7
                let saturday = lead == "last" && back <= 1 ? back + 7 : back
                return YapLylaWhen(range: day(-saturday)..<day(2 - saturday), phrase: "\(lead) weekend", words: used)
            }
            guard let unit: Calendar.Component = ["week": .weekOfYear, "month": .month, "year": .year][word],
                  let current = calendar.dateInterval(of: unit, for: now) else { continue }
            if lead == "this" { return YapLylaWhen(range: current.start..<current.end, phrase: "this \(word)", words: used) }
            guard let start = calendar.date(byAdding: unit, value: -1, to: current.start) else { continue }
            return YapLylaWhen(range: start..<current.start, phrase: "last \(word)", words: used)
        }
        return nil
    }

    /// "12 December", "December 12th". The last one there was.
    private static func date(_ words: [String], now: Date, calendar: Calendar) -> YapLylaWhen? {
        func month(_ word: String) -> Int? {
            months.firstIndex { $0 == word || (word.count >= 3 && word != "mar" && $0.hasPrefix(word) && word.count <= 4) }.map { $0 + 1 }
        }
        func number(_ word: String) -> Int? {
            let digits = word.prefix { $0.isNumber }
            guard !digits.isEmpty, ["", "st", "nd", "rd", "th"].contains(String(word.dropFirst(digits.count))) else { return nil }
            return Int(digits).flatMap { (1...31).contains($0) ? $0 : nil }
        }
        for index in words.indices {
            guard let month = month(words[index]) else { continue }
            for (place, before) in [(index - 1, index - 2), (index + 1, index - 1)] where words.indices.contains(place) {
                guard let day = number(words[place]), !(words.indices.contains(before) && due.contains(words[before])) else { continue }
                var parts = calendar.dateComponents([.year], from: now)
                (parts.month, parts.day) = (month, day)
                guard var start = calendar.date(from: parts), calendar.component(.day, from: start) == day else { continue }
                if start > now, let year = parts.year {
                    parts.year = year - 1
                    start = calendar.date(from: parts) ?? start
                }
                guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
                return YapLylaWhen(range: start..<end, phrase: "on \(day) \(months[month - 1].capitalized)", words: [words[index], words[place]])
            }
        }
        return nil
    }
}

// MARK: - Who and what

public struct YapLylaQuestion: Equatable, Sendable, YapperSecret {
    public let text: String
    public private(set) var when: YapLylaWhen?
    /// Who it is about, as they are called on this device, or as they were asked for when nobody here
    /// is called that. Only what they said, and what was said about them, is looked at.
    public private(set) var people: [String] = []
    /// The title of a meeting it is held to: “Launch Review”.
    public private(set) var title: String?
    /// The stems of what it is about. Empty for "what happened yesterday?".
    private(set) var terms: Set<String> = []
    /// Those of `terms` that may be a word of asking with a letter wrong: "meating". They are held to as long as
    /// they find something.
    private(set) var doubtful: Set<String> = []
    /// What such a word is held against. Not the ways of typing one wrong that are words themselves: a summer is
    /// not a summery.
    private static let likeAsking = asking.union(saying.split(separator: "|").map(String.init))
        .subtracting(["summerize", "summerise", "summery"]).filter { $0.count >= 6 }

    public static let selfNames: Set<String> = ["you", "me"]
    /// What the person who owns this device is called in a transcript.
    static let me = "You"

    /// Words of a question that are about the asking.
    private static let asking: Set<String> = [
        "tell", "remind", "remember", "recall", "find", "show", "give", "anyone", "anybody", "someone", "somebody", "everyone",
        "today", "yesterday", "tonight", "morning", "afternoon", "evening", "week", "last", "past", "time", "day", "days", "hour",
        "hours", "ago", "recent", "happen", "happened", "happening", "going", "new", "talk", "talked", "talking", "mention",
        "mentioned", "discuss", "discussed", "ask", "asked", "summarize", "summarise", "summary", "recap", "sum", "lyla", "hey",
        "conversation", "conversations", "meeting", "meetings", "moment", "moments", "speak", "spoke", "speaking", "everything", "anything",
        // As they are typed in a hurry, and other words for the same.
        "summerize", "summerise", "summery", "brief", "overview", "digest", "highlights", "takeaways", "rundown", "catchup", "wrap",
        "notes", "record", "recorded", "hear", "heard", "listen", "listened",
    ]
    /// Names that are words as well. Taken for somebody only where a name has to stand.
    private static let words: Set<String> = [
        "will", "may", "mark", "grace", "hope", "joy", "rose", "bill", "sue", "pat", "art", "drew", "chase", "dawn", "april",
        "june", "august", "summer", "faith", "sunny", "max", "rich", "gene", "frank", "miles", "wade", "josh", "ray", "iris", "ivy", "olive",
    ]
    private static let nobody: Set<String> = [
        "i", "we", "you", "they", "he", "she", "it", "who", "what", "when", "where", "why", "how", "which", "the", "a", "an", "this", "that",
        "anyone", "anybody", "someone", "somebody", "everyone", "everybody", "people", "my", "our", "your", "his", "her", "their", "there",
        "not", "never", "really", "just", "also", "all", "me", "us", "them", "him", "and", "or", "nobody", "yap", "lyla",
    ]
    private static let saying = "say|said|tell|told|mention|mentioned|promise|promised|talk|talked|ask|asked|want|wanted|think|thought|agree|agreed|suggest|suggested|decide|decided|offer|offered|need|needed|send|sent"

    /// - Parameter known: whoever is known here by name: speakers, voices, contacts.
    public init(_ raw: String, known: [String], now: Date = Date(), calendar: Calendar = .current) {
        let text = YapLylaText.oneLine(raw)
        self.text = text
        when = YapLylaWhen.read(text, now: now, calendar: calendar)
        title = Self.quoted(text)
        let subject = title.map { text.replacingOccurrences(of: $0, with: " ") } ?? text
        // As they were meant: a time or a word of asking with a letter wrong says nothing about the subject either.
        let words = YapLylaText.mended(YapLylaText.words(subject))
        var used = when?.words ?? []
        (people, used) = Self.people(in: words, known: known, used: used)
        let about = words.filter {
            !Self.asking.contains($0) && !used.contains($0) && $0 != "say" && $0 != "said" && !Self.interrogatives.contains($0)
                && ($0.count > 2 || $0.contains(where: \.isNumber) || $0.unicodeScalars.contains { $0.value > 0x2E7F })
        }
        terms = YapLylaText.stems(about)
        doubtful = YapLylaText.stems(about.filter { word in Self.likeAsking.contains { YapLylaText.isMisspelt(word, $0) } })
    }

    private static let interrogatives: Set<String> = ["what", "when", "where", "who", "whom", "whose", "which", "why", "how", "any", "some", "not", "all", "out", "let", "lets", "get", "got"]

    /// Whether it says what it is about, and not only when or who.
    public var namesASubject: Bool { !terms.isEmpty }
    /// Whether there is anything to look for at all.
    public var isAnswerable: Bool { namesASubject || when != nil || !people.isEmpty || title != nil }

    private static func quoted(_ text: String) -> String? {
        for (open, close) in [("“", "”"), ("\"", "\"")] {
            guard let start = text.range(of: open), let end = text.range(of: close, range: start.upperBound..<text.endIndex) else { continue }
            let title = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespaces)
            if title.contains(where: \.isLetter) { return title }
        }
        return nil
    }

    private static func people(in words: [String], known: [String], used: Set<String>) -> ([String], Set<String>) {
        var used = used, best: [String: (names: [String], length: Int)] = [:]
        /// Where a name has to stand: "did will say", "from may", "will's" is not told apart from "will".
        let line = words.joined(separator: " ")
        func stands(_ name: String) -> Bool {
            !YapLylaText.matches(#"\b(?:did|does|has|had|from|with)\s+\#(NSRegularExpression.escapedPattern(for: name))\b(?!\s+\d)"#, in: line).isEmpty
                && (YapLylaText.matches(#"\b\#(NSRegularExpression.escapedPattern(for: name))\s+(?:\#(saying))\b"#, in: line).isEmpty == false
                    || YapLylaText.matches(#"\b(?:from|with)\s+\#(NSRegularExpression.escapedPattern(for: name))$"#, in: line).isEmpty == false)
        }
        for name in Set(known).sorted() {
            let parts = YapLylaText.words(name)
            guard let first = parts.first, !selfNames.contains(name.lowercased()) else { continue }
            // "Speaker 2" is all of it or nothing.
            let isLabel = ["speaker", "voice", "unknown", "guest", "person"].contains(first)
            var length = 0
            for start in words.indices where words[start] == first {
                var count = 0
                while count < parts.count, start + count < words.count, words[start + count] == parts[count] { count += 1 }
                if isLabel ? count == parts.count && count > 1 : count > 0 { length = max(length, count) }
            }
            guard length > 0, length > 1 || !Self.words.contains(first) || stands(first) else { continue }
            // Of two Poojas, the one whose other name is given as well. By the first alone it is both.
            let key = isLabel ? parts.joined(separator: " ") : first
            if let kept = best[key], kept.length >= length {
                if kept.length == length { best[key]?.names.append(name) }
            } else { best[key] = ([name], length) }
        }
        var people: [String] = []
        for (_, found) in best.sorted(by: { $0.key < $1.key }) {
            people += found.names
            used.formUnion(YapLylaText.words(found.names[0]).prefix(found.length))
        }
        // "What did I promise": oneself.
        if !YapLylaText.matches(#"\b(?:did|have|had)\s+i\s+(?:\#(saying))\b|\bi\s+(?:said|promised|told|mentioned|agreed|offered)\b"#, in: line).isEmpty {
            people.append(me)
        }
        // Somebody nobody here is called. It is better to find nothing of theirs than something of another's.
        for match in YapLylaText.matches(#"\b(?:did|does|has|had)\s+\w+\s+(?:\#(saying))\b"#, in: line) {
            let name = match.split(separator: " ")[1]
            guard !nobody.contains(String(name)), !used.contains(String(name)) else { continue }
            people.append(name.capitalized)
            used.insert(String(name))
        }
        return (people, used)
    }

    /// The same question with what it left out, taken from the one before: "and yesterday?", "what about Arjun?".
    public func following(_ previous: YapLylaQuestion?) -> YapLylaQuestion {
        guard let previous else { return self }
        let words = YapLylaText.words(text)
        let isShort = words.count <= 6
        let leansBack = words.contains { ["she", "he", "they", "her", "him", "them", "it", "that"].contains($0) } && people.isEmpty
        let goesOn = ["and", "what about", "how about", "also"].contains { words.joined(separator: " ").hasPrefix($0) }
        guard isShort || leansBack, goesOn || leansBack else { return self }
        var next = self
        if next.people.isEmpty { next.people = previous.people }
        if next.when == nil { next.when = previous.when }
        if next.title == nil { next.title = previous.title }
        if next.terms.isEmpty { next.terms = previous.terms }
        return next
    }
}
