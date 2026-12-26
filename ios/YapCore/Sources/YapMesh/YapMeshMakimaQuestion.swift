import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What a question to Makima is about: who, when, and what. Read here, with rules, before any model is
// asked: a small model that is handed the wrong lines writes the wrong answer very well.
//
// Makima has nothing to do with the mesh. She is in this module because it is the app's alone, and her chat
// is one of the chats. Nothing of hers ever goes over a link to somebody else.

enum YapMakimaText {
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

    /// Without what a model wrote down to think with (Qwen/LFM `<think>` or Gemma `<unused94>thought`), also while it is still at it.
    static func withoutThoughts(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"(?s)(?:<think>.*?(?:</think>|$)|<unused94>thought.*?(?:<unused95>|$))"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
public struct YapMakimaWhen: Equatable, Sendable {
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

    public static func read(_ question: String, now: Date, calendar: Calendar = .current) -> YapMakimaWhen? {
        let words = YapMakimaText.mended(YapMakimaText.words(question)), today = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: today) ?? today }
        func made(_ start: Date, _ end: Date, _ phrase: String, _ used: [String]) -> YapMakimaWhen? {
            start < end ? YapMakimaWhen(range: start..<end, phrase: phrase, words: Set(used)) : nil
        }
        /// A day, or the part of it that is named as well.
        func days(_ offset: Int, _ phrase: String, _ used: [String]) -> YapMakimaWhen? {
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
        if words.contains("tonight") { return days(0, "today", ["tonight"]).map { YapMakimaWhen(range: $0.range, phrase: "tonight", words: $0.words) } }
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
        // Everyday phrases for today or moments ago: "earlier", "just now", "recap my day".
        let joined = words.joined(separator: " ")
        if !YapMakimaText.matches(#"\b(?:just now|a moment ago|a bit ago|a second ago)\b"#, in: joined).isEmpty {
            return made(now.addingTimeInterval(-7_200), now.addingTimeInterval(1), "earlier today", ["just", "now", "moment", "bit", "second", "ago"])
        }
        if words.contains("earlier") { return made(day(0), day(1), "earlier today", ["earlier"]) }
        if !YapMakimaText.matches(#"\b(?:my|the)\s+day\b"#, in: joined).isEmpty,
           !YapMakimaText.matches(#"\b(?:recap|summar\w*|wrap|catch|overview|highlights|how|what)\b"#, in: joined).isEmpty {
            return days(0, "today", ["my", "the", "day"])
        }
        if !YapMakimaText.matches(#"\b(?:all|over the|for the)\s+week\b"#, in: joined).isEmpty,
           let current = calendar.dateInterval(of: .weekOfYear, for: now) {
            return made(current.start, current.end, "this week", ["all", "over", "the", "for", "week"])
        }
        return nil
    }

    /// "The last 2 days", "past three hours", "two days ago".
    private static func span(_ words: [String], now: Date, today: Date, calendar: Calendar) -> YapMakimaWhen? {
        let units: [String: Calendar.Component] = [
            "minute": .minute, "hour": .hour, "day": .day, "week": .weekOfYear, "month": .month, "year": .year,
        ]
        for (index, word) in words.enumerated() {
            guard let unit = units[word] ?? units[String(word.dropLast())].flatMap({ word.hasSuffix("s") ? $0 : nil }) else { continue }
            var place = index - 1
            if place >= 0, words[place] == "of" { place -= 1 }
            guard place >= 0, let count = YapMakimaText.number(words[place]), (1...366).contains(count) else {
                // "The past day", "the last hour". A week or a month by itself is one of the calendar's.
                guard index > 0, words[index - 1] == "past" || (words[index - 1] == "last" && [.hour, .minute, .day].contains(unit)) else { continue }
                let start = calendar.date(byAdding: unit, value: -1, to: now) ?? now
                return YapMakimaWhen(range: start..<now.addingTimeInterval(1), phrase: "in the last \(word)", words: ["past", "last", word])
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
                    return YapMakimaWhen(range: then.addingTimeInterval(-slack)..<min(now, then.addingTimeInterval(slack)).addingTimeInterval(1), phrase: phrase, words: used)
                default:
                    let start = calendar.startOfDay(for: then), days = unit == .day ? 1 : unit == .weekOfYear ? 4 : 14
                    guard let from = calendar.date(byAdding: .day, value: unit == .day ? 0 : -days + 1, to: start),
                          let end = calendar.date(byAdding: .day, value: days, to: start) else { return nil }
                    return YapMakimaWhen(range: from..<end, phrase: phrase, words: used)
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
            return YapMakimaWhen(range: start..<now.addingTimeInterval(1), phrase: "in the last \(said)", words: used)
        }
        return nil
    }

    /// "This week", "last weekend", "last month", "lately".
    private static func period(_ words: [String], now: Date, day: (Int) -> Date, calendar: Calendar) -> YapMakimaWhen? {
        for (index, word) in words.enumerated() {
            if ["lately", "recently"].contains(word) { return YapMakimaWhen(range: day(-7)..<day(1), phrase: "in the last week", words: [word]) }
            guard index > 0, ["this", "last", "past"].contains(words[index - 1]) else { continue }
            let lead = words[index - 1], used: Set<String> = [lead, word]
            if word == "weekend" {
                // Saturday and Sunday, the ones that are over or going on.
                let back = calendar.component(.weekday, from: now) % 7
                let saturday = lead == "last" && back <= 1 ? back + 7 : back
                return YapMakimaWhen(range: day(-saturday)..<day(2 - saturday), phrase: "\(lead) weekend", words: used)
            }
            guard let unit: Calendar.Component = ["week": .weekOfYear, "month": .month, "year": .year][word],
                  let current = calendar.dateInterval(of: unit, for: now) else { continue }
            if lead == "this" { return YapMakimaWhen(range: current.start..<current.end, phrase: "this \(word)", words: used) }
            guard let start = calendar.date(byAdding: unit, value: -1, to: current.start) else { continue }
            return YapMakimaWhen(range: start..<current.start, phrase: "last \(word)", words: used)
        }
        return nil
    }

    /// "12 December", "December 12th". The last one there was.
    private static func date(_ words: [String], now: Date, calendar: Calendar) -> YapMakimaWhen? {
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
                return YapMakimaWhen(range: start..<end, phrase: "on \(day) \(months[month - 1].capitalized)", words: [words[index], words[place]])
            }
        }
        return nil
    }
}

// MARK: - Who and what

public struct YapMakimaQuestion: Equatable, Sendable, YapperSecret {
    public let text: String
    public private(set) var when: YapMakimaWhen?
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
        "people", "others", "still", "open", "status", "stand", "stands", "currently", "waiting", "mean", "meant",
        "today", "yesterday", "tonight", "morning", "afternoon", "evening", "week", "last", "past", "time", "day", "days", "hour",
        "hours", "ago", "recent", "latest", "newest", "previous", "happen", "happened", "happening", "going", "new", "talk", "talked", "talking",
        "mention", "mentioned", "discuss", "discussed", "ask", "asked", "summarize", "summarise", "summary", "recap", "sum", "makima", "lyla", "hey",
        "conversation", "conversations", "meeting", "meetings", "call", "calls", "moment", "moments", "speak", "spoke", "speaking", "everything", "anything",
        // As they are typed in a hurry, and other words for the same.
        "summerize", "summerise", "summery", "brief", "overview", "digest", "highlights", "takeaways", "rundown", "catchup", "wrap",
        "notes", "record", "recorded", "hear", "heard", "listen", "listened",
        // What goes on from what was said before.
        "more", "else", "again", "another", "first", "second", "third", "fourth", "fifth", "one", "ones", "elaborate", "explain", "detail", "details",
        "continue", "hello", "please",
    ]
    /// Idiomatic phrases about the asking itself, stripped before extracting subject terms so "catch me up" doesn't
    /// search for the word "catch" and "action items" doesn't require the literal phrase "action item".
    private static let askingPhrases =
        #"\b(?:catch(?:\s+me)?\s+up|action\s+items?|to[\s-]?dos?|follow[\s-]?ups?|open\s+loops?|on\s+my\s+plate|what\s+did\s+i\s+miss|meet\s+with|met\s+with|talk\s+to|talked\s+to|speak\s+with|spoke\s+with|need\s+to\s+do|have\s+to\s+do|supposed\s+to\s+do)\b"#
    /// Names that are words as well. Taken for somebody only where a name has to stand.
    private static let words: Set<String> = [
        "will", "may", "mark", "grace", "hope", "joy", "rose", "bill", "sue", "pat", "art", "drew", "chase", "dawn", "april",
        "june", "august", "summer", "faith", "sunny", "max", "rich", "gene", "frank", "miles", "wade", "josh", "ray", "iris", "ivy", "olive",
    ]
    private static let nobody: Set<String> = [
        "i", "we", "you", "they", "he", "she", "it", "who", "what", "when", "where", "why", "how", "which", "the", "a", "an", "this", "that",
        "anyone", "anybody", "someone", "somebody", "everyone", "everybody", "people", "my", "our", "your", "his", "her", "their", "there",
        "not", "never", "really", "just", "also", "all", "me", "us", "them", "him", "and", "or", "nobody", "yap", "makima", "lyla",
    ]
    private static let saying = "say|said|tell|told|mention|mentioned|promise|promised|talk|talked|ask|asked|want|wanted|think|thought|agree|agreed|suggest|suggested|decide|decided|offer|offered|need|needed|send|sent"
    /// Verbs where "did I <verb>" specifically asks about what the user themselves spoke or committed to.
    private static let selfSaying = "say|said|tell|told|mention|mentioned|promise|promised|agree|agreed|suggest|suggested|decide|decided|offer|offered|commit|committed|send|sent"

    /// - Parameter known: whoever is known here by name: speakers, voices, contacts.
    public init(_ raw: String, known: [String], now: Date = Date(), calendar: Calendar = .current) {
        let text = YapMakimaText.oneLine(raw)
        self.text = text
        when = YapMakimaWhen.read(text, now: now, calendar: calendar)
        title = Self.quoted(text)
        let subject = title.map { text.replacingOccurrences(of: $0, with: " ") } ?? text
        // As they were meant: a time or a word of asking with a letter wrong says nothing about the subject either.
        let words = YapMakimaText.mended(YapMakimaText.words(subject))
        var used = when?.words ?? []
        (people, used) = Self.people(in: words, known: known, used: used)
        let cleaned = subject.replacingOccurrences(of: Self.askingPhrases, with: " ", options: [.regularExpression, .caseInsensitive])
        let subjectWords = YapMakimaText.mended(YapMakimaText.words(cleaned))
        let about = subjectWords.filter {
            !Self.asking.contains($0) && !used.contains($0) && $0 != "say" && $0 != "said" && !Self.interrogatives.contains($0)
                && ($0.count > 2 || $0.contains(where: \.isNumber) || $0.unicodeScalars.contains { $0.value > 0x2E7F })
        }
        terms = YapMakimaText.stems(about)
        doubtful = YapMakimaText.stems(about.filter { word in Self.likeAsking.contains { YapMakimaText.isMisspelt(word, $0) } })
    }

    private static let interrogatives: Set<String> = ["what", "when", "where", "who", "whom", "whose", "which", "why", "how", "any", "some", "not", "all", "out", "let", "lets", "get", "got", "much", "many"]

    /// Whether it says what it is about, and not only when or who.
    public var namesASubject: Bool { !terms.isEmpty }
    /// "Summarize my last meeting", "what was my last meeting about?".
    var wantsLatestMeeting: Bool {
        when == nil && title == nil && people.isEmpty
            && !YapMakimaText.matches(#"\b(?:last|latest|most recent|previous|recent)\s+(?:meeting|call|standup|sync|conversation)\b"#, in: YapMakimaText.mended(YapMakimaText.words(text)).joined(separator: " ")).isEmpty
    }
    /// Open-ended journal question without a specific date/person/topic: "catch me up", "summarize my last meeting",
    /// "what did we talk about?", "any action items?", "who did I meet with?".
    var isOpenJournalQuestion: Bool {
        guard !namesASubject, when == nil, people.isEmpty, title == nil else { return false }
        let line = YapMakimaText.mended(YapMakimaText.words(text)).joined(separator: " ")
        if wantsAll || wantsLatestMeeting { return true }
        return !YapMakimaText.matches(
            #"\b(?:action items?|to[\s-]?dos?|tasks?|open loops?|follow[\s-]?ups?|on my plate|need to do|have to do|supposed to do|what did i miss|what did we (?:talk|discuss|say|decide)|who did i (?:talk|speak|meet)|what(?:'s| is) new|what(?:'s| is) going on)\b"#,
            in: line
        ).isEmpty
    }
    /// Whether there is anything to look for at all.
    public var isAnswerable: Bool { namesASubject || when != nil || !people.isEmpty || title != nil || isOpenJournalQuestion }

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
            !YapMakimaText.matches(#"\b(?:did|does|has|had|from|with)\s+\#(NSRegularExpression.escapedPattern(for: name))\b(?!\s+\d)"#, in: line).isEmpty
                && (YapMakimaText.matches(#"\b\#(NSRegularExpression.escapedPattern(for: name))\s+(?:\#(saying))\b"#, in: line).isEmpty == false
                    || YapMakimaText.matches(#"\b(?:from|with)\s+\#(NSRegularExpression.escapedPattern(for: name))$"#, in: line).isEmpty == false)
        }
        for name in Set(known).sorted() {
            let parts = YapMakimaText.words(name)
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
            used.formUnion(YapMakimaText.words(found.names[0]).prefix(found.length))
        }
        // "What did I promise": oneself. Never for "who did I talk to?" which asks about the other people.
        let asksWho = words.first == "who" || words.first == "whom"
        if !asksWho, !YapMakimaText.matches(#"\b(?:did|have|had)\s+i\s+(?:\#(selfSaying))\b|\bi\s+(?:said|promised|told|mentioned|agreed|offered)\b"#, in: line).isEmpty {
            people.append(me)
        }
        // Somebody nobody here is called. It is better to find nothing of theirs than something of another's.
        for match in YapMakimaText.matches(#"\b(?:did|does|has|had)\s+\w+\s+(?:\#(saying))\b"#, in: line) {
            let name = match.split(separator: " ")[1]
            guard !nobody.contains(String(name)), !used.contains(String(name)) else { continue }
            people.append(name.capitalized)
            used.insert(String(name))
        }
        return (people, used)
    }

    // MARK: Going on from the one before

    /// It asks for more of what was just said, and not for something else: "tell me more", "what else did she say?".
    private static let goingOn: Set<String> = ["more", "else", "again", "elaborate", "continue", "explain", "details"]
    private static let places = ["first": 0, "second": 1, "third": 2, "fourth": 3, "fifth": 4, "last": -1]

    /// Which of the things in the last answer it is about: 1 for "the second one", -1 for "the last one".
    var place: Int? {
        let names = Self.places.keys.sorted().joined(separator: "|")
        let said = YapMakimaText.matches(
            #"\b(?:\#(names))\s+(?:one|item|point|thing|part|line|note|photo|bit)\b|\bthe\s+(?:first|second|third|fourth|fifth)\s*[?.!]*$"#, in: text)
        return said.first.flatMap { YapMakimaText.words($0).lazy.compactMap { Self.places[$0] }.first }
    }

    /// All of a day or a meeting in short, and not one thing out of it.
    var wantsAll: Bool {
        !YapMakimaText.matches(#"\b(?:summar\w*|recap|overview|digest|highlights|takeaways|rundown|sum up|catch me up)\b|\bwhat happened\b"#, in: YapMakimaText.mended(YapMakimaText.words(text)).joined(separator: " ")).isEmpty
    }
    /// It is about a meeting, by what that is called.
    var namesAMeeting: Bool { !YapMakimaText.stems(["meeting", "call", "standup"]).isDisjoint(with: YapMakimaText.stems(YapMakimaText.words(text))) || wantsAll }

    /// Something besides what was said already.
    var wantsOthers: Bool { YapMakimaText.words(text).contains("else") }

    /// It cannot be understood by itself.
    var leansBack: Bool {
        let words = YapMakimaText.words(text)
        if place != nil || !Self.goingOn.isDisjoint(with: words) { return true }
        return people.isEmpty && words.contains { ["she", "he", "they", "her", "him", "them", "it", "that", "those", "these"].contains($0) }
    }

    /// Whether this question continues the previous exchange ("and yesterday?", "tell me more", "what about Arjun?").
    public var isFollowUp: Bool {
        if leansBack { return true }
        let words = YapMakimaText.words(text)
        guard words.count <= 6 else { return false }
        let line = words.joined(separator: " ")
        return ["and", "what about", "how about", "also"].contains { line.hasPrefix($0) }
    }

    /// The same question with what it left out, taken from the one before: "and yesterday?", "what about Arjun?",
    /// "what else did she say?".
    public func following(_ previous: YapMakimaQuestion?) -> YapMakimaQuestion {
        guard let previous, isFollowUp else { return self }
        var next = self
        if next.people.isEmpty { next.people = previous.people }
        if next.when == nil { next.when = previous.when }
        if next.title == nil { next.title = previous.title }
        // "What else" is about anything but that.
        if next.terms.isEmpty, !wantsOthers { next.terms = previous.terms }
        return next
    }

    /// The same without holding to all of it, the closest first. For when nothing fits all of it: something near is
    /// a better answer than none, as long as it is said to be only that. Never somebody else's words for theirs.
    var wider: [YapMakimaQuestion] {
        var all: [YapMakimaQuestion] = []
        if !terms.isEmpty, when != nil || !people.isEmpty || title != nil {
            var one = self
            (one.terms, one.doubtful) = ([], [])
            all.append(one)
        }
        if when != nil, !terms.isEmpty || !people.isEmpty || title != nil {
            var one = self
            one.when = nil
            all.append(one)
        }
        return all
    }

    /// What was said around a time.
    static func around(_ date: Date, minutes: Double = 5) -> YapMakimaQuestion {
        var one = YapMakimaQuestion("", known: [], now: date)
        one.when = YapMakimaWhen(range: date.addingTimeInterval(-minutes * 60)..<date.addingTimeInterval(minutes * 60), phrase: "around then", words: [])
        return one
    }

    /// What a model asks for in parts. It may leave any of them out, and may put a day or a name into the wrong one.
    init(query: String, person: String = "", range: String = "", known: [String], now: Date, calendar: Calendar = .current) {
        self.init(String(query.prefix(300)), known: known, now: now, calendar: calendar)
        let person = String(YapMakimaText.oneLine(person).prefix(60))
        if person.contains(where: \.isLetter) {
            let isSelf = ["i", "me", "you", "user", "the user", "myself"].contains(person.lowercased())
            let theirs = known.filter { YapMakimaSearch.isSame(person, $0) }.sorted()
            people = isSelf ? [Self.me] : theirs.isEmpty ? [person] : theirs
            terms.subtract(YapMakimaText.stems(YapMakimaText.words(person)))
        }
        if let read = YapMakimaWhen.read(String(range.prefix(60)), now: now, calendar: calendar) { when = read }
    }
}

// MARK: - Asked of a paired Mac

/// A question as it goes to a paired Mac, sealed, for what that Mac has on the record: who, when and what, and not the
/// words that were typed. What it has made of it is looked through there as it is here.
public struct YapMakimaArchiveRequest: Codable, Equatable, Sendable, YapperSecret {
    static let mostWords = 16, mostLines = 40, mostLetters = 600

    var terms: [String]
    var people: [String]
    var title: String?
    /// Seconds since 1970.
    var from: Double?
    var until: Double?

    public init(_ question: YapMakimaQuestion) {
        (terms, people, title) = (question.terms.sorted(), question.people, question.title)
        if let when = question.when {
            (from, until) = (when.range.lowerBound.timeIntervalSince1970, when.range.upperBound.timeIntervalSince1970)
        } else if question.isOpenJournalQuestion {
            let now = Date()
            (from, until) = (now.addingTimeInterval(-7 * 86_400).timeIntervalSince1970, now.addingTimeInterval(1).timeIntervalSince1970)
        } else {
            (from, until) = (nil, nil)
        }
    }

    /// Nil when it is not one this Mac takes.
    public var question: YapMakimaQuestion? {
        guard terms.count <= Self.mostWords, people.count <= Self.mostWords, (terms + people + [title ?? ""]).allSatisfy({ $0.count <= 200 }) else { return nil }
        var range: Range<Date>?
        if from != nil || until != nil {
            guard let from, let until, from.isFinite, until.isFinite, from < until, abs(from) < 1e11, abs(until) < 1e11 else { return nil }
            range = Date(timeIntervalSince1970: from)..<Date(timeIntervalSince1970: until)
        }
        let one = YapMakimaQuestion(terms: Set(terms.filter { !$0.isEmpty }), people: people.filter { !$0.isEmpty }, title: title, range: range)
        return one.isAnswerable ? one : nil
    }
}

public struct YapMakimaArchiveAnswer: Codable, Equatable, Sendable, YapperSecret {
    public var lines: [YapMakimaSource]

    /// The best of what a Mac found, no more of it than an answer needs.
    public init(_ found: [YapMakimaSource]) {
        lines = found.prefix(YapMakimaArchiveRequest.mostLines).map { one in
            var one = one
            one.text = String(one.text.prefix(YapMakimaArchiveRequest.mostLetters))
            return one
        }
    }

    /// As they are shown on an iPhone: from that Mac, whatever it says itself.
    public func lines(from mac: String) -> [YapMakimaSource] {
        lines.prefix(YapMakimaArchiveRequest.mostLines).map { one in
            var one = one
            (one.mac, one.text) = (mac, String(one.text.prefix(YapMakimaArchiveRequest.mostLetters)))
            return one
        }
    }
}

extension YapMakimaQuestion {
    fileprivate init(terms: Set<String>, people: [String], title: String?, range: Range<Date>?) {
        text = ""
        (self.terms, self.people, self.title) = (terms, people, title)
        when = range.map { YapMakimaWhen(range: $0, phrase: "", words: []) }
    }
}

// MARK: - Nothing to look for

/// "Hey", "thanks", "what can you do?": said back at once. Nothing is looked through for it, and no model is asked: a
/// small one is at its worst here ("That’s in the journal, so thanks").
enum YapMakimaSmallTalk {
    private static let answers: [(pattern: String, words: String)] = [
        (#"(?:hi|hiya|hey|hello|yo|good (?:morning|afternoon|evening|day))"#, "Hi. Ask me about anything you heard, wrote down or took a photo of."),
        (#"(?:thanks|thank you|thx|cheers|ty)(?: (?:so|very) much| a lot)?"#, "Any time."),
        (#"(?:ok|okay|cool|great|nice|perfect|got it|good|awesome|lovely|sounds good|never mind)"#, "Okay. Ask me anything else whenever you like."),
        (#"(?:bye|goodbye|good night|see you(?: later)?)"#, "See you."),
        (#"(?:how are you(?: doing)?(?: today)?|how(?:'s| is) it going|what(?:'s| is) up|sup)"#, "All good here. What would you like to look up?"),
        (#"(?:who are you|what are you|what(?:'s| is) your name|what can you do(?: for me)?|what do you do|how do you work|how can you help(?: me)?|help(?: me)?)"#,
         "I’m Makima. I look through what Yap heard, what you wrote down and your photos, and I show where every answer is from. Ask me what happened yesterday, or what somebody said."),
    ]

    static func reply(to raw: String) -> String? {
        let text = YapMakimaText.oneLine(raw.replacingOccurrences(of: "’", with: "'")).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)).lowercased()
        guard text.count <= 60 else { return nil }
        return answers.first { !YapMakimaText.matches(#"^(?:(?:hey|hi|ok|okay)[, ]+)?\#($0.pattern)[,!. ]*(?:there|makima|again|then|now)?[,!. ]*(?:makima)?$"#, in: text).isEmpty }?.words
    }
}

// MARK: - Who answers

/// Somebody who can write an answer.
public enum YapMakimaBackend: String, Codable, CaseIterable, Sendable {
    /// The language model on a paired Mac. On a Mac, its own.
    case mac
    /// Apple's own servers for Apple Intelligence.
    case cloud
    /// Apple Intelligence on this device.
    case device
}

/// Who is asked first, and who after that when the first one cannot. Kept on this device.
public enum YapMakimaPriority: String, CaseIterable, Identifiable, Sendable {
    case macDevice = "mac-device"
    case macCloudDevice = "mac-cloud-device"
    case cloudMacDevice = "cloud-mac-device"
    case deviceOnly = "device"

    /// Nothing goes to Apple before somebody has chosen that it may.
    public static let standard = YapMakimaPriority.macDevice
    public static let key = "yap.lyla.priority"

    public var id: String { rawValue }
    public var order: [YapMakimaBackend] {
        switch self {
        case .macDevice: return [.mac, .device]
        case .macCloudDevice: return [.mac, .cloud, .device]
        case .cloudMacDevice: return [.cloud, .mac, .device]
        case .deviceOnly: return [.device]
        }
    }
    public var usesCloud: Bool { order.contains(.cloud) }
    public var usesMac: Bool { order.contains(.mac) }

    /// Those there is a choice of. Without Apple's leave for Private Cloud Compute (`YapMakimaAppleEngine.mayUseCloud`)
    /// none that asks for it: it would only ever be passed over.
    public static func offered(mayUseCloud: Bool) -> [YapMakimaPriority] { allCases.filter { mayUseCloud || !$0.usesCloud } }
    /// What this one comes to there. What was chosen stays as it is, and counts as soon as it can.
    public func offered(mayUseCloud: Bool) -> YapMakimaPriority { mayUseCloud || !usesCloud ? self : .standard }

    #if os(macOS)
    private static let isOnMac = true
    #else
    private static let isOnMac = false
    #endif
    public var title: String { title(onMac: Self.isOnMac) }
    /// For whoever hears it.
    public var spoken: String { title(onMac: Self.isOnMac, between: ", then ") }

    /// On a Mac both of them are on the device, so there they go by what they are.
    func title(onMac: Bool, between: String = " → ") -> String {
        let device = onMac ? "Apple Intelligence" : "On-Device"
        guard order != [.device] else { return device + " Only" }
        return order.map { one in
            switch one {
            case .mac: return onMac ? "Yap’s Model" : "Mac"
            case .cloud: return YapMakimaPlace.cloudName
            case .device: return device
            }
        }.joined(separator: between)
    }

    /// What was chosen here. Something that is not known, from a later Yap, counts as nothing chosen.
    public static func saved(in defaults: UserDefaults = .standard) -> YapMakimaPriority {
        defaults.string(forKey: key).flatMap(YapMakimaPriority.init) ?? .standard
    }
    public func save(in defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.key) }
}

/// Where an answer was written, as it is said under her name and under the answer.
public struct YapMakimaPlace: Equatable, Sendable {
    public var backend: YapMakimaBackend
    /// The Mac or the server, by name. Nil on the Mac itself.
    public var name: String?

    public init(_ backend: YapMakimaBackend, name: String? = nil) { (self.backend, self.name) = (backend, name) }

    public static let cloudName = "Private Cloud Compute"

    /// "On Raj’s Mac", "Private Cloud Compute", "On this iPhone".
    public var words: String {
        switch backend {
        case .cloud: return Self.cloudName
        #if os(macOS)
        case .mac: return name.map { "On \($0)" } ?? "On this Mac · Yap’s model"
        case .device: return "On this Mac · Apple Intelligence"
        #else
        case .mac: return "On \(name ?? "your Mac")"
        case .device: return "On this iPhone"
        #endif
        }
    }

    /// As it goes into "Writing on …": nil when that is right here.
    var elsewhere: String? { backend == .cloud ? Self.cloudName : backend == .mac ? name : nil }
}
