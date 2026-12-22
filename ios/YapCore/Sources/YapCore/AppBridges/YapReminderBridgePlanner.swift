import Foundation

// An open loop ("I'll call the dentist tomorrow at 2pm") as a reminder: what to call it, when
// it is due, and the link back to the moment it was said in. The app hands the draft to
// EventKit; nothing here knows about it.

// MARK: - The Draft

public struct YapReminderDraft: Equatable, Identifiable, Sendable {
    /// The moment it was said in.
    public let momentID: UUID
    /// What there is to do, as an instruction: "Call dentist". One line, and never longer than
    /// `YapReminderBridgePlanner.titleLimit`.
    public let title: String
    /// `nil` when no day or time was said. Midnight at the start of the day when a day was
    /// said and no time: see `hasDueTime`.
    public let dueDate: Date?
    /// `false`: due some time that day, so it wants no alarm at midnight.
    public let hasDueTime: Bool

    public init(momentID: UUID, title: String, dueDate: Date? = nil, hasDueTime: Bool = false) {
        self.momentID = momentID
        self.title = YapBridgeText.line(title, limit: YapReminderBridgePlanner.titleLimit) ?? ""
        self.dueDate = dueDate
        self.hasDueTime = dueDate != nil && hasDueTime
    }

    /// The one thing in the reminder that leads back to Yap: the moment's id, no words.
    public var deepLinkURL: URL {
        YapMomentDeepLink.url(for: momentID)
    }

    /// The same for the same words in the same moment, however often it is planned. When it
    /// is due plays no part: "call the dentist" said again without the time is one reminder.
    public var id: UUID {
        YapSyncID.uuid(from: "yap.reminder.v1\u{1F}\(momentID.uuidString)\u{1F}\(title.lowercased())")
    }

    /// For `EKReminder.dueDateComponents`: without hour and minute when none was said.
    public func dueDateComponents(calendar: Calendar = .current) -> DateComponents? {
        guard let dueDate else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        guard hasDueTime else { return gregorian.dateComponents([.year, .month, .day], from: dueDate) }
        return gregorian.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: dueDate)
    }
}

// MARK: - What Went to Reminders Already

/// The open loops that are in Reminders, so none is put there twice. Ids only: no titles.
///
/// A damaged one never makes a second reminder. What can be read of it counts, and as long as
/// there is something that cannot, nothing new is claimed.
public struct YapReminderExportLedger: YapAppBridgeList {
    /// One of the two ids may have been lost to damage, never both.
    public struct Entry: Codable, Equatable, Sendable {
        public var momentID: UUID?
        /// `YapReminderDraft.id`.
        public var loopID: UUID?

        init(momentID: UUID, loopID: UUID) {
            self.momentID = momentID
            self.loopID = loopID
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            momentID = try? c.decode(UUID.self, forKey: .momentID)
            loopID = try? c.decode(UUID.self, forKey: .loopID)
            guard momentID != nil || loopID != nil else {
                throw DecodingError.dataCorruptedError(forKey: .loopID, in: c, debugDescription: "An entry without an id")
            }
        }
    }

    /// Past this many the oldest are forgotten.
    public static let limit = 2_000

    /// Oldest first.
    public private(set) var entries: [Entry]
    /// Something was in Reminders of which it is no longer known what.
    public private(set) var hasUnreadableEntries = false

    public init() {
        entries = []
    }

    private enum CodingKeys: String, CodingKey {
        case entries, hasUnreadableEntries
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Every one is looked at, also when there are more than `limit`: one that cannot be read
        // counts wherever it is in the list.
        let read = try YapBoundedList.read(Entry.self, from: c.superDecoder(forKey: .entries), longest: Self.limit * 4)
        entries = read.elements
        let wasKnown = c.contains(.hasUnreadableEntries) && (try? c.decode(Bool.self, forKey: .hasUnreadableEntries)) != false
        hasUnreadableEntries = read.unreadable > 0 || wasKnown
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(entries, forKey: .entries)
        if hasUnreadableEntries { try c.encode(true, forKey: .hasUnreadableEntries) }
    }

    public var count: Int { entries.count }

    mutating func forgetOldest(_ count: Int) {
        entries.removeFirst(min(count, entries.count))
    }

    /// The same without the memory of what was lost.
    func recovered() -> YapReminderExportLedger {
        var ledger = self
        ledger.hasUnreadableEntries = false
        return ledger
    }

    /// The moments something was exported from. A moment can hold several open loops:
    /// `contains` is what says whether one of them is in Reminders.
    public var exportedMomentIDs: Set<UUID> {
        Set(entries.compactMap(\.momentID))
    }

    public func contains(_ draft: YapReminderDraft) -> Bool {
        let id = draft.id
        return entries.contains { entry in
            // Of an entry that lost its open loop, any of that moment could be the one.
            entry.loopID.map { $0 == id } ?? (entry.momentID == draft.momentID)
        }
    }

    /// Writes `draft` down. `false` when it was there already, or could have been: it is not
    /// to be created.
    @discardableResult
    public mutating func claim(_ draft: YapReminderDraft) -> Bool {
        guard !hasUnreadableEntries, !contains(draft) else { return false }
        entries.append(Entry(momentID: draft.momentID, loopID: draft.id))
        if entries.count > Self.limit {
            entries.removeFirst(entries.count - Self.limit)
        }
        return true
    }

    /// Reminders did not take it after all, so it may be tried again.
    public mutating func release(_ draft: YapReminderDraft) {
        let id = draft.id
        entries.removeAll { $0.loopID == id }
    }
}

/// The ledger on disk.
public final class YapReminderExportStore: Sendable {
    private let file: YapAppBridgeFile<YapReminderExportLedger>

    public init(directory: URL) {
        file = YapAppBridgeFile(url: directory.appendingPathComponent("reminder-exports.json"), onDamage: .refuse)
    }

    /// Throws `.needsRecovery` when none of it can be read.
    public func ledger() throws -> YapReminderExportLedger {
        try file.load() ?? YapReminderExportLedger()
    }

    /// Call before creating the reminder, and create it only on `true`. Written down first,
    /// so two taps, or Yap closing in between, do not make two. Throws when it could not be
    /// written down: creating it then could make a second one later. `.needsRecovery` when the
    /// ledger is damaged and `draft` may have been in the part that was lost.
    public func claim(_ draft: YapReminderDraft) throws -> Bool {
        try file.update(default: YapReminderExportLedger()) { ledger in
            if ledger.hasUnreadableEntries, !ledger.contains(draft) { throw YapAppBridgeStoreError.needsRecovery }
            return ledger.claim(draft)
        }
    }

    /// Creating the reminder failed.
    public func release(_ draft: YapReminderDraft) throws {
        try file.update(default: YapReminderExportLedger()) { $0.release(draft) }
    }

    /// Goes on after `.needsRecovery`, with every entry that can be read. Only when the user
    /// asked for it: what was lost may be put in Reminders a second time. The damaged file is
    /// kept next to the new one.
    public func recover() throws {
        try file.recover { $0.recovered() }
    }
}

// MARK: - Planning

public enum YapReminderBridgePlanner {
    public static let titleLimit = 120
    /// The most of what was said that is looked at.
    static let openLoopLimit = 4_000

    /// The reminder for one open loop. `nil` under Privacy Lock, and when nothing is left to
    /// do once the "remind me" and the time are taken out.
    ///
    /// - Parameter spokenAt: when it was said. "Tomorrow" is the day after that, whenever
    ///   the reminder is made.
    public static func draft(
        openLoop: String,
        spokenAt: Date,
        momentID: UUID,
        isPrivacyLocked: Bool,
        calendar: Calendar = .current
    ) -> YapReminderDraft? {
        guard !isPrivacyLocked else { return nil }
        let said = YapBridgeText.flat(YapBridgeText.input(openLoop, limit: openLoopLimit)).replacingOccurrences(of: "’", with: "'")
        // Of several sentences, the one with something to do in it. The rest is conversation.
        let sentences = YapBridgeText.sentences(said)
        let text = sentences.count > 1
            ? sentences.first { YapTurnIntentReader.intents(text: $0).contains(.action) } ?? said : said
        let when = YapSpokenDateReader.read(text, spokenAt: spokenAt, calendar: calendar)
        guard let title = title(from: when.remainder) else { return nil }
        return YapReminderDraft(
            momentID: momentID, title: title, dueDate: when.date, hasDueTime: when.hasTime
        )
    }

    // MARK: The Title

    private static let openers = [
        // "Okay, so…"
        #"^(?:okay|ok|so|um+|uh+|oh|yeah|yep|yes|hey(?: yap)?|and|but|also|then|alright|all right|please|actually|basically|just|maybe|probably|definitely)\b[\s,.]*"#,
        #"^(?:well|right|no|now|look|listen),\s*"#,
        // "Next step: …"
        #"^(?:next steps?|action items?|action|to[- ]?do|reminder|note to self)\s*[:,–-]\s*"#,
        // "Remind me to…"
        #"^(?:(?:can|could|would|will) you )?(?:please )?(?:remind (?:me|us)|don't let (?:me|us) forget|(?:set|add|create|make)(?: up)? a reminder|make a note|don't forget|remember)\b(?: (?:to|that|about|for|of)\b)?\s*"#,
        #"^(?:make|be) sure (?:to|i|we|that i|that we)\b\s*"#,
        #"^(?:can|could|would|will) you\b\s*"#,
        // "I need to…"
        #"^(?:i|we)(?:'ll| will| shall)\b\s*"#,
        #"^(?:i|we)(?:'ve| have)? (?:got to|gotta)\b\s*"#,
        #"^(?:i|we)(?: really| still| also| just)? (?:need|have|want|ought) to\b\s*"#,
        #"^(?:i|we)(?:'d| would) (?:like|love) to\b\s*"#,
        #"^(?:i|we)(?:'d| had) better\b\s*"#,
        #"^(?:i|we)(?: really| still| also)? (?:should|must)\b\s*"#,
        #"^(?:i'm|i am|we're|we are) (?:going to|gonna|planning to|supposed to)\b\s*"#,
        #"^(?:let's|let us|let me(?! know\b))\b\s*"#,
        #"^(?:need to|have to|got to|gotta|gonna|going to|should|must)\b\s*"#,
    ].map(YapBridgePattern.init)

    private static let politeEnding = YapBridgePattern(#"[\s,]+(?:please|okay|ok|thanks|thank you)[\s.!?]*$"#)
    private static let spaceBeforeMark = YapBridgePattern(#"\s+([,.;:!?])"#)
    private static let emptyBrackets = YapBridgePattern(#"\(\s*\)"#)
    private static let loose = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:!-–—"))

    /// "I need to call the dentist." is "Call the dentist".
    static func title(from text: String) -> String? {
        var title = emptyBrackets.replacing(in: YapBridgeText.flat(text), with: "")
        title = spaceBeforeMark.replacing(in: title, with: "$1").trimmingCharacters(in: loose)
        var wasRequest = false
        var isChanging = true
        while isChanging {
            isChanging = false
            for opener in openers {
                let rest = opener.replacing(in: title, with: "").trimmingCharacters(in: loose)
                if rest != title {
                    title = rest
                    wasRequest = true
                    isChanging = true
                }
            }
        }
        title = politeEnding.replacing(in: title, with: "").trimmingCharacters(in: loose)
        // "Can you send the deck?" is no longer a question. "Did we pay the invoice?" is.
        if wasRequest {
            title = title.trimmingCharacters(in: loose.union(CharacterSet(charactersIn: "?")))
        }
        guard title.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return YapBridgeText.capped(YapBridgeText.capitalized(title), at: titleLimit)
    }
}

// MARK: - Reading a Day and a Time

/// Finds the day and the time in a sentence, and works them out from when it was said.
///
/// Only what is plainly one of the two is taken. "Every Monday", "Monday's slides" and "the
/// 2pm meeting" say something else and stay in the text.
enum YapSpokenDateReader {
    struct Reading: Equatable {
        var date: Date?
        var hasTime: Bool
        /// The text without the day and the time.
        var remainder: String
    }

    static func read(_ text: String, spokenAt: Date, calendar userCalendar: Calendar) -> Reading {
        // Days and months are said in the Gregorian calendar, whatever the iPhone shows.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = userCalendar.timeZone

        if let wait = shortWait(in: text, from: spokenAt) {
            return Reading(date: wait.date, hasTime: true, remainder: removing([wait.range], from: text))
        }
        let day = findDay(in: text, spokenAt: spokenAt, calendar: calendar)
        let part = findPart(in: text)
        let time = findTime(in: text, hasDay: day != nil)
        let ranges = [day?.range, part?.range, time?.range].compactMap { $0 }
        guard !ranges.isEmpty else { return Reading(date: nil, hasTime: false, remainder: text) }

        var said = day?.part ?? part?.part
        if said == nil, case .bare = time?.time, eveningPlans.matches(text) { said = .evening }
        let resolved = resolve(
            day: day?.date, part: said, time: time?.time, spokenAt: spokenAt, calendar: calendar
        )
        return Reading(date: resolved.date, hasTime: resolved.hasTime, remainder: removing(ranges, from: text))
    }

    private static func removing(_ ranges: [NSRange], from text: String) -> String {
        let out = NSMutableString(string: text)
        var end = Int.max
        for range in ranges.sorted(by: { $0.location > $1.location }) where range.location + range.length <= end {
            out.replaceCharacters(in: range, with: " ")
            end = range.location
        }
        return YapBridgeText.flat(out as String)
    }

    // MARK: Parts

    private enum DayPart: String {
        case morning, afternoon, evening, night

        /// The hour it stands for when no time was said.
        var hour: Int {
            switch self {
            case .morning: return 9
            case .afternoon: return 15
            case .evening: return 18
            case .night: return 20
            }
        }
    }

    private enum SpokenTime {
        /// "2pm", "14:30".
        case exact(hour: Int, minute: Int)
        /// "at 2": morning or afternoon is still to be decided.
        case bare(hour: Int, minute: Int)
        case midnight
        case endOfBusiness
    }

    // Not a date to be reminded on when one of these is in front.
    private static let notAfter = #"(?<!\b(?:every|each|last|past|since|from|the|a|an|my|our|your|his|her|their)\s)"#
    private static let dayLead = #"(?:\b(?:by|on|before|for|until|first thing)\s+)?"#
    private static let timeLead = #"\b(?:at|by|before|around|after|until)\s+"#
    private static let dayTail = #"(?:\s+(morning|afternoon|evening|night))?\b(?!'s|-)"#
    private static let hourWords = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]
    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let months = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december",
    ]
    private static let hour = #"(\d{1,2}|"# + hourWords.joined(separator: "|") + ")"
    private static let count = #"(\d{1,3}|an?|a couple(?: of)?|a few|"# + hourWords.joined(separator: "|") + ")"
    private static let monthNames = "(" + months.joined(separator: "|") + ")"

    private static func number(_ word: String) -> Int? {
        let word = word.lowercased()
        if let digits = Int(word) { return digits }
        if let index = hourWords.firstIndex(of: word) { return index + 1 }
        if word.hasPrefix("a couple") { return 2 }
        if word == "a few" { return 3 }
        return word == "a" || word == "an" ? 1 : nil
    }

    // MARK: "In 20 Minutes"

    private static let wait = YapBridgePattern(
        #"\bin\s+(?:about\s+)?(?:(half an)|"# + count + #")\s+(minute|min|hour|hr)s?\b(\s+and a half\b)?"#
    )

    private static func shortWait(in text: String, from spokenAt: Date) -> (date: Date, range: NSRange)? {
        guard let match = wait.first(in: text), let unit = match[3]?.lowercased() else { return nil }
        let seconds: Double = unit.hasPrefix("h") ? 3_600 : 60
        var amount = match[1] != nil ? 0.5 : Double(match[2].flatMap(number) ?? 0)
        if match[4] != nil { amount += 0.5 }
        guard amount > 0 else { return nil }
        return (spokenAt.addingTimeInterval(amount * seconds), match.range)
    }

    // MARK: The Day

    private struct FoundDay {
        /// Its first moment.
        var date: Date
        var part: DayPart?
        var range: NSRange
    }

    private static let dayAfterTomorrow = YapBridgePattern(dayLead + #"(?:\bthe\s+)?\bday after tomorrow"# + dayTail)
    private static let nearDay = YapBridgePattern(
        notAfter + dayLead + #"\b(today|tonight|tomorrow)"# + dayTail
    )
    private static let thisPart = YapBridgePattern(dayLead + #"\bthis\s+(morning|afternoon|evening)\b(?!'s)"#)
    private static let weekday = YapBridgePattern(
        notAfter + dayLead + #"(?:\b(this|next|this coming)\s+)?\b("# + weekdays.joined(separator: "|") + ")" + dayTail
    )
    private static let weekend = YapBridgePattern(#"(?:\b(?:by|on|before|for|over)\s+)?\b(?:this|the)\s+weekend\b(?!'s)"#)
    private static let nextSpan = YapBridgePattern(dayLead + #"\bnext\s+(week|month)\b(?!'s)"#)
    private static let endOfSpan = YapBridgePattern(#"(?:\b(?:by|before|at)\s+)?(?:\bthe\s+)?\bend of (?:the\s+|this\s+)?(week|month)\b"#)
    private static let longWait = YapBridgePattern(#"\bin\s+(?:about\s+)?"# + count + #"\s+(day|week|month)s?\b(?:'\s*time|\s+time)?"#)
    private static let monthDay = YapBridgePattern(
        // "I may 3 times" is no date.
        #"(?<!\b(?:i|we|you|they|he|she|it)\s)"# + dayLead + #"\b"# + monthNames + #"\s+(?:the\s+)?(\d{1,2})(?:st|nd|rd|th)?\b(?!:|\s*[ap]\.?m\b)(?:,?\s+(20\d{2})\b)?"#
    )
    private static let dayMonth = YapBridgePattern(
        dayLead + #"(?:\bthe\s+)?\b(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?"# + monthNames + #"\b(?:,?\s+(20\d{2})\b)?"#
    )

    private static func findDay(in text: String, spokenAt: Date, calendar: Calendar) -> FoundDay? {
        let today = calendar.startOfDay(for: spokenAt)
        // 1 is Sunday.
        let todayIndex = calendar.component(.weekday, from: spokenAt)

        func shifted(_ amount: Int, _ unit: Calendar.Component = .day) -> Date? {
            calendar.date(byAdding: unit, value: amount, to: today).map(calendar.startOfDay(for:))
        }
        func part(_ word: String?) -> DayPart? {
            word.flatMap { DayPart(rawValue: $0.lowercased()) }
        }
        /// Days until the first `index` after today, or today itself where that is meant.
        func days(until index: Int, orToday: Bool) -> Int {
            let ahead = (index - todayIndex + 7) % 7
            return ahead == 0 && !orToday ? 7 : ahead
        }
        func onDate(month: Int, day: Int, year: Int?) -> Date? {
            let thisYear = calendar.component(.year, from: spokenAt)
            for year in year.map({ [$0] }) ?? Array(thisYear...(thisYear + 8)) {
                let parts = DateComponents(year: year, month: month, day: day)
                guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts) else { continue }
                if date >= today { return date }
            }
            return nil
        }

        var found: [FoundDay] = []
        func add(_ date: Date?, _ part: DayPart? = nil, _ range: NSRange) {
            if let date { found.append(FoundDay(date: date, part: part, range: range)) }
        }

        if let match = dayAfterTomorrow.first(in: text) {
            add(shifted(2), part(match[1]), match.range)
        }
        if let match = nearDay.first(in: text), let word = match[1]?.lowercased() {
            add(word == "tomorrow" ? shifted(1) : today, word == "tonight" ? .night : part(match[2]), match.range)
        }
        if let match = thisPart.first(in: text) {
            add(today, part(match[1]), match.range)
        }
        if let match = weekday.first(in: text),
           let index = match[2].flatMap({ weekdays.firstIndex(of: $0.lowercased()) }).map({ $0 + 1 }) {
            let ahead: Int
            switch match[1]?.lowercased() {
            case "next":
                // The one in next week, and a week begins on Monday: said on a Wednesday,
                // "next Friday" is nine days away and "next Monday" five.
                ahead = 7 - (todayIndex + 5) % 7 + (index + 5) % 7
            case "this":
                ahead = days(until: index, orToday: true)
            default:
                ahead = days(until: index, orToday: false)
            }
            add(shifted(ahead), part(match[3]), match.range)
        }
        if let match = weekend.first(in: text) {
            add(todayIndex == 1 ? today : shifted(days(until: 7, orToday: true)), nil, match.range)
        }
        if let match = nextSpan.first(in: text) {
            if match[1]?.lowercased() == "week" {
                add(shifted(7 - (todayIndex + 5) % 7), nil, match.range)
            } else {
                add(calendar.dateInterval(of: .month, for: spokenAt)?.end, nil, match.range)
            }
        }
        if let match = endOfSpan.first(in: text) {
            if match[1]?.lowercased() == "week" {
                add(shifted(days(until: 6, orToday: true)), nil, match.range)
            } else {
                let next = calendar.dateInterval(of: .month, for: spokenAt)?.end
                add(next.flatMap { calendar.date(byAdding: .day, value: -1, to: $0) }, nil, match.range)
            }
        }
        if let match = longWait.first(in: text), let amount = match[1].flatMap(number), amount > 0 {
            switch match[2]?.lowercased() {
            case "week": add(shifted(amount * 7), nil, match.range)
            case "month": add(shifted(amount, .month), nil, match.range)
            default: add(shifted(amount), nil, match.range)
            }
        }
        if let match = monthDay.first(in: text),
           let month = match[1].flatMap({ months.firstIndex(of: $0.lowercased()) }), let day = match[2].flatMap({ Int($0) }) {
            add(onDate(month: month + 1, day: day, year: match[3].flatMap { Int($0) }), nil, match.range)
        }
        if let match = dayMonth.first(in: text),
           let month = match[2].flatMap({ months.firstIndex(of: $0.lowercased()) }), let day = match[1].flatMap({ Int($0) }) {
            add(onDate(month: month + 1, day: day, year: match[3].flatMap { Int($0) }), nil, match.range)
        }
        // The one said first; of two that begin together, the longer ("day after tomorrow").
        return found.min {
            ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length)
        }
    }

    private static let loosePart = YapBridgePattern(#"\bin the (morning|afternoon|evening)\b(?!'s)"#)

    private static func findPart(in text: String) -> (part: DayPart, range: NSRange)? {
        guard let match = loosePart.first(in: text),
              let part = match[1].flatMap({ DayPart(rawValue: $0.lowercased()) }) else { return nil }
        return (part, match.range)
    }

    /// What it is about can say which part of the day "at seven" is in.
    private static let eveningPlans = YapBridgePattern(#"\b(?:dinner|supper|drinks|party|concert|movie)\b"#)

    // MARK: The Time

    private static let spokenMinutes = #"(?::(\d{2})|\s+(fifteen|thirty|forty[- ]five))?"#
    private static let halfDayTime = YapBridgePattern(
        notAfter + #"(?:\b(?:at|by|before|around|about|after|until|for)\s+)?(?<![\w:.])"# + hour + spokenMinutes
            + #"\s*([ap])(?:\.\s?m\b\.?|\s?m\b)"#
    )
    private static let clockTime = YapBridgePattern(#"("# + timeLead + #")?(?<![\w:.])(\d{1,2}):(\d{2})\b(?!:)"#)
    private static let bareTime = YapBridgePattern(
        #"(?<!\bone\s)"# + timeLead + hour + #"(?:\s+(fifteen|thirty|forty[- ]five))?(?:\s+o'?clock\b|(?=\s*(?:$|[,.;!?)]|\b(?:today|tomorrow|tonight|on|this|next|in the|with|for|to|about|and|or|sharp|"#
            + weekdays.joined(separator: "|") + #")\b)))"#
    )
    private static let namedTime = YapBridgePattern("(" + timeLead + #")?\b(noon|midday|midnight)\b"#)
    private static let endOfDay = YapBridgePattern(
        #"(?:\b(?:by|before|at)\s+)?(?:\bthe\s+)?\b(?:end of (?:the\s+)?(?:day|business)|eod)\b"#
    )

    private static func minutes(_ digits: String?, _ word: String?) -> Int {
        if let digits { return Int(digits) ?? 0 }
        switch word?.lowercased().prefix(3) {
        case "fif": return 15
        case "thi": return 30
        case "for": return 45
        default: return 0
        }
    }

    private static func findTime(in text: String, hasDay: Bool) -> (time: SpokenTime, range: NSRange)? {
        if let match = halfDayTime.first(in: text), let said = match[1].flatMap(number) {
            let minute = minutes(match[2], match[3])
            if (1...12).contains(said), minute < 60 {
                let isAfternoon = match[4]?.lowercased() == "p"
                return (.exact(hour: said % 12 + (isAfternoon ? 12 : 0), minute: minute), match.range)
            }
        }
        // "3:45" alone could be a score. With "at" in front, or next to a day, it is a time.
        if let match = clockTime.first(in: text), match[1] != nil || hasDay,
           let digits = match[2], let hour = Int(digits), let minute = match[3].flatMap({ Int($0) }),
           hour < 24, minute < 60 {
            let isExact = hour == 0 || hour > 12 || digits.hasPrefix("0")
            return (isExact ? .exact(hour: hour, minute: minute) : .bare(hour: hour, minute: minute), match.range)
        }
        if let match = namedTime.first(in: text), match[1] != nil || hasDay {
            return (match[2]?.lowercased() == "midnight" ? .midnight : .exact(hour: 12, minute: 0), match.range)
        }
        if let match = endOfDay.first(in: text) {
            return (.endOfBusiness, match.range)
        }
        if let match = bareTime.first(in: text), let hour = match[1].flatMap(number), (1...23).contains(hour) {
            let minute = minutes(nil, match[2])
            return (hour > 12 ? .exact(hour: hour, minute: minute) : .bare(hour: hour, minute: minute), match.range)
        }
        return nil
    }

    // MARK: Both Together

    private static func resolve(
        day: Date?, part: DayPart?, time: SpokenTime?, spokenAt: Date, calendar: Calendar
    ) -> (date: Date, hasTime: Bool) {
        let today = calendar.startOfDay(for: spokenAt)

        /// `hour` may run past 24, into the next day.
        func at(_ hour: Int, _ minute: Int, on day: Date) -> Date {
            let base = hour < 24 ? day : calendar.date(byAdding: .day, value: hour / 24, to: day) ?? day
            return calendar.date(bySettingHour: hour % 24, minute: minute, second: 0, of: base) ?? base
        }
        /// Today if that is still to come, and otherwise tomorrow.
        func next(_ hour: Int, _ minute: Int) -> Date {
            let candidate = at(hour, minute, on: today)
            return candidate > spokenAt ? candidate : at(hour + 24, minute, on: today)
        }
        /// An hour nobody said, only a part of the day: once it has passed, the day will do.
        func assumed(_ hour: Int, on day: Date) -> (date: Date, hasTime: Bool) {
            let date = at(hour, 0, on: day)
            return date > spokenAt ? (date, true) : (day, false)
        }

        switch time {
        case nil:
            guard let part else { return (day ?? today, false) }
            guard let day else { return (next(part.hour, 0), true) }
            return assumed(part.hour, on: day)
        case .endOfBusiness:
            return assumed(17, on: day ?? today)
        case .midnight:
            // "Tomorrow at midnight" is when tomorrow begins. Today has begun, and "tonight" or
            // "Friday night" go on until midnight, so theirs is the one at the end.
            guard let day, day > today, part != .evening, part != .night else {
                return (at(24, 0, on: day ?? today), true)
            }
            return (at(0, 0, on: day), true)
        case .exact(let hour, let minute):
            // "Tonight at 1am" is after midnight.
            let isLate = part == .night && hour < 5
            guard let day else { return (next(hour, minute), true) }
            return (at(isLate ? hour + 24 : hour, minute, on: day), true)
        case .bare(let said, let minute):
            let hour: Int
            switch part {
            case .morning:
                hour = said
            case .afternoon:
                hour = said == 12 ? 12 : said + 12
            case .evening, .night:
                hour = said == 12 || said < 5 ? said % 12 + 24 : said + 12
            case nil:
                // Said without either, one to six is the afternoon and seven to twelve is
                // before it. Today, seven to eleven is the evening once the morning is over.
                let usual = said < 7 ? said + 12 : said
                if said >= 7, said < 12, day ?? today == today, at(said, minute, on: today) <= spokenAt,
                   at(said + 12, minute, on: today) > spokenAt {
                    hour = said + 12
                } else {
                    hour = usual
                }
            }
            return (day.map { at(hour, minute, on: $0) } ?? next(hour, minute), true)
        }
    }
}
