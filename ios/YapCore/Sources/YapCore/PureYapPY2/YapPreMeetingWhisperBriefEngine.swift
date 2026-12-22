import Foundation

// Two minutes before a meeting, a quiet sentence or two into the user's headphones: who is
// coming, what is still open with them, what it was about last time. When it may be said and
// what is in it is decided here. Quoted from what Yap already has, with no language model.

/// Something somebody said they would do.
public struct YapWhisperPromise: Equatable, Sendable {
    public var text: String
    /// A name, or `nil` when it is not known whose promise it is.
    public var owedBy: String?
    public var isDone: Bool

    public init(text: String, owedBy: String? = nil, isDone: Bool = false) {
        self.text = text
        self.owedBy = owedBy
        self.isDone = isDone
    }
}

/// A meeting that took place, as far as a brief needs it.
public struct YapWhisperPriorMeeting: Equatable, Sendable {
    public var date: Date
    public var attendeeNames: [String]
    public var promises: [YapWhisperPromise]
    /// One line of what it was about.
    public var summary: String?

    public init(date: Date, attendeeNames: [String], promises: [YapWhisperPromise] = [], summary: String? = nil) {
        self.date = date
        self.attendeeNames = attendeeNames
        self.promises = promises
        self.summary = summary
    }
}

/// How things stand on the iPhone. `nil` is "not known", and nothing is said then.
public struct YapWhisperBriefContext: Equatable, Sendable {
    public var route: YapAudioOutputRoute
    public var gate: YapPY2Gate
    public var isCallActive: Bool?
    public var isDictationActive: Bool?
    /// No Focus is on, or the one that is lets briefs through.
    public var focusAllowsBrief: Bool?

    public init(
        route: YapAudioOutputRoute, gate: YapPY2Gate, isCallActive: Bool?, isDictationActive: Bool?, focusAllowsBrief: Bool?
    ) {
        self.route = route
        self.gate = gate
        self.isCallActive = isCallActive
        self.isDictationActive = isDictationActive
        self.focusAllowsBrief = focusAllowsBrief
    }
}

public enum YapWhisperBriefRefusal: String, CaseIterable, Sendable {
    case locked
    case callActive
    case dictationActive
    case focusActive
    case requiresPrivateHeadphones
    case nothingUpcoming
    /// Said or dismissed already.
    case alreadyHandled
    /// Nobody else is invited and nothing is open, or nothing that is safe to say.
    case nothingToSay
}

public struct YapWhisperBrief: Equatable, Sendable {
    public let eventID: String
    public let text: String
    /// About how long it takes to say, never more than `maxDurationSeconds`.
    public let estimatedSeconds: Double
    /// Stop there, however far the voice has got.
    public var maxDurationSeconds: Double { YapPreMeetingWhisperBriefEngine.maxDurationSeconds }
}

public enum YapWhisperBriefDecision: Equatable, Sendable {
    case speak(YapWhisperBrief)
    case refuse(YapWhisperBriefRefusal)
}

extension YapWhisperPromise: YapPrivateDescription {}
extension YapWhisperPriorMeeting: YapPrivateDescription {}
extension YapWhisperBrief: YapPrivateDescription {}
extension YapWhisperBriefDecision: YapPrivateDescription {
    public var description: String {
        switch self {
        case .speak: return "speak(private)"
        case .refuse(let reason): return "refuse(\(reason.rawValue))"
        }
    }
}

/// Which meetings have been briefed, or their brief dismissed. Holds no title and no name, so
/// the app can keep it between launches.
public struct YapWhisperBriefLedger: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var eventID: String
        var start: Date
        /// Of the title and the start: the same meeting in a second calendar has another ID.
        var fingerprint: String?
    }

    static let limit = 200
    /// A meeting that was moved by less than this is still the same one. The meetings of a
    /// series share one ID and are further apart.
    static let sameMeetingWithin: TimeInterval = 4 * 3_600
    static let keptFor: TimeInterval = 24 * 3_600

    private(set) var entries: [Entry] = []

    public init() {}

    public func contains(_ event: YapCalendarEventSnapshot) -> Bool {
        guard !entries.isEmpty else { return false }
        let fingerprint = Self.fingerprint(of: event)
        return entries.contains { entry in
            (entry.eventID == event.id && !event.id.isEmpty
                && abs(entry.start.timeIntervalSince(event.startDate)) < Self.sameMeetingWithin)
                || (fingerprint != nil && entry.fingerprint == fingerprint)
        }
    }

    mutating func note(_ event: YapCalendarEventSnapshot, now: Date) {
        entries.removeAll { now.timeIntervalSince($0.start) > Self.keptFor }
        guard !contains(event) else { return }
        entries.append(Entry(eventID: event.id, start: event.startDate, fingerprint: Self.fingerprint(of: event)))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    private static func fingerprint(of event: YapCalendarEventSnapshot) -> String? {
        let title = YapLivingMemoryText.key(YapPY2SecretScrubber.visible(YapLivingMemoryText.head(event.title)))
        let start = event.startDate.timeIntervalSince1970
        guard !title.isEmpty, start.isFinite, abs(start) < 1e12 else { return nil }
        return YapCompoundHash.sha256Hex("\(title)\n\(Int(start / 60))")
    }
}

public struct YapPreMeetingWhisperBriefEngine: Equatable, Sendable {
    /// How long before a meeting starts it may be briefed.
    public static let leadTime: TimeInterval = 120
    public static let maxDurationSeconds = 12.0

    static let maxNamedAttendees = 3
    /// A meeting longer ago than this is no longer what people are in the middle of.
    static let historyReach: TimeInterval = 120 * 86_400
    private static let maxAttendees = 40
    private static let maxPriorMeetings = 200
    /// So many names are read, and so many promises checked, for one brief.
    private static let nameBudget = 400
    private static let promiseBudget = 24

    public private(set) var ledger: YapWhisperBriefLedger
    /// The user's own names. They are not told that they are coming.
    public var ownerNames: [String]

    public init(ownerNames: [String] = [], ledger: YapWhisperBriefLedger = YapWhisperBriefLedger()) {
        self.ownerNames = ownerNames
        self.ledger = ledger
    }

    // MARK: - Deciding

    /// The brief to say now. A meeting that is handed out here counts as briefed, whether or
    /// not the voice gets to the end: it is never said twice. One that is refused may still be
    /// said later, when the headphones are in or the call is over.
    public mutating func nextBrief(
        events: [YapCalendarEventSnapshot], history: [YapWhisperPriorMeeting], context: YapWhisperBriefContext, now: Date
    ) -> YapWhisperBriefDecision {
        let (decision, event) = plan(events: events, history: history, context: context, now: now)
        if case .speak = decision, let event { ledger.note(event, now: now) }
        return decision
    }

    /// As `nextBrief`, without counting it as said.
    public func preview(
        events: [YapCalendarEventSnapshot], history: [YapWhisperPriorMeeting], context: YapWhisperBriefContext, now: Date
    ) -> YapWhisperBriefDecision {
        plan(events: events, history: history, context: context, now: now).decision
    }

    /// The user does not want this one.
    public mutating func dismiss(_ event: YapCalendarEventSnapshot, now: Date) {
        ledger.note(event, now: now)
    }

    /// Why nothing may be said right now. While a brief is being said, stop it as soon as this
    /// is not `nil`.
    public static func refusal(for context: YapWhisperBriefContext) -> YapWhisperBriefRefusal? {
        guard context.gate.isOpen else { return .locked }
        guard context.isCallActive == false else { return .callActive }
        guard context.isDictationActive == false else { return .dictationActive }
        guard context.focusAllowsBrief == true else { return .focusActive }
        guard context.route.isPrivateHeadphones else { return .requiresPrivateHeadphones }
        return nil
    }

    private func plan(
        events: [YapCalendarEventSnapshot], history: [YapWhisperPriorMeeting], context: YapWhisperBriefContext, now: Date
    ) -> (decision: YapWhisperBriefDecision, event: YapCalendarEventSnapshot?) {
        if let refusal = Self.refusal(for: context) { return (.refuse(refusal), nil) }
        let upcoming = events.filter { event in
            let wait = event.startDate.timeIntervalSince(now)
            return !event.isAllDay && wait > 0 && wait <= Self.leadTime
        }
        guard !upcoming.isEmpty else { return (.refuse(.nothingUpcoming), nil) }
        let left = upcoming.filter { !ledger.contains($0) }
        guard !left.isEmpty else { return (.refuse(.alreadyHandled), nil) }
        for event in left.sorted(by: { ($0.startDate, $0.id) < ($1.startDate, $1.id) }).prefix(8) {
            if let brief = brief(for: event, history: history, now: now) { return (.speak(brief), event) }
        }
        return (.refuse(.nothingToSay), nil)
    }

    // MARK: - What Is Said

    private func brief(for event: YapCalendarEventSnapshot, history: [YapWhisperPriorMeeting], now: Date) -> YapWhisperBrief? {
        var reader = NameReader(budget: Self.nameBudget)
        let owners = Set(ownerNames.compactMap { reader.person($0)?.key })
        var seen = owners
        let people = event.attendeeNames.prefix(Self.maxAttendees).compactMap { reader.person($0) }
            .filter { seen.insert($0.key).inserted }
        // An appointment with oneself needs no brief.
        guard !people.isEmpty else { return nil }

        let title = YapPY2SecretScrubber.spoken(event.title)
            .map { YapSpokenText.cut(YapCalendarPrimingEngine.cleanSubject($0), toWords: 8) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let lead = Self.lead(wait: event.startDate.timeIntervalSince(now))
        // More people were invited than are read.
        let others = max(0, event.attendeeNames.count - Self.maxAttendees)
        let company = Self.list(people, others: others)

        let openings = [
            title.map { "\(lead): \($0), with \(company)." },
            "\(lead): your next meeting, with \(company).",
            "\(lead): your next meeting, with \(people.count + others) people."
        ].compactMap { $0 }
        guard let opening = openings.first(where: Self.isSayable) else { return nil }

        var text = opening
        let shared = Self.sharedMeetings(with: Set(people.map(\.key)), in: history, now: now, reader: &reader)
        for detail in details(from: shared, owners: owners, reader: &reader) {
            // Checked together with what stands before it: a label may end one sentence and
            // its value begin the next.
            if Self.isSayable(text + " " + detail) { text += " " + detail }
        }
        return YapWhisperBrief(eventID: event.id, text: text, estimatedSeconds: Self.seconds(toSay: text))
    }

    private static func isSayable(_ text: String) -> Bool {
        seconds(toSay: text) <= maxDurationSeconds && !YapPY2SecretScrubber.hasSecret(text, isSpoken: true)
    }

    private static func lead(wait: TimeInterval) -> String {
        if wait > 90 { return "In two minutes" }
        return wait > 30 ? "In one minute" : "In a moment"
    }

    /// "Maya", "Maya and Alex", "Maya, Alex and 3 others".
    private static func list(_ people: [Person], others: Int) -> String {
        let firsts = Dictionary(grouping: people) { YapTripName.key($0.name.first) }
        // Two of the same first name are told apart by the whole one.
        let names = people.map { firsts[YapTripName.key($0.name.first)]?.count == 1 ? $0.name.first : $0.name.full }
        let total = names.count + others
        guard total > maxNamedAttendees else {
            guard names.count > 1, let last = names.last else { return names.joined() }
            return names.dropLast().joined(separator: ", ") + " and " + last
        }
        let named = names.prefix(maxNamedAttendees - 1)
        return named.joined(separator: ", ") + " and \(total - named.count) others"
    }

    /// The meetings with the most of the same people first, then the latest.
    private static func sharedMeetings(
        with people: Set<String>, in history: [YapWhisperPriorMeeting], now: Date, reader: inout NameReader
    ) -> [YapWhisperPriorMeeting] {
        let recent = history
            .filter { (0...historyReach).contains(now.timeIntervalSince($0.date)) }
            .sorted { $0.date > $1.date }
            .prefix(maxPriorMeetings)
        var shared: [(meeting: YapWhisperPriorMeeting, count: Int)] = []
        for meeting in recent {
            let there = Set(meeting.attendeeNames.prefix(maxAttendees).compactMap { reader.person($0)?.key })
            let count = there.intersection(people).count
            if count > 0 { shared.append((meeting, count)) }
        }
        return shared.sorted { ($0.count, $0.meeting.date) > ($1.count, $1.meeting.date) }.map(\.meeting)
    }

    /// Up to two promises that are still open, then what the last meeting was about.
    private func details(from meetings: [YapWhisperPriorMeeting], owners: Set<String>, reader: inout NameReader) -> [String] {
        var details: [String] = []
        var seen = Set<String>()
        var checked = 0
        search: for meeting in meetings {
            for promise in meeting.promises where !promise.isDone {
                guard details.count < 2, checked < Self.promiseBudget else { break search }
                checked += 1
                guard let text = Self.clause(promise.text), seen.insert(YapTripName.key(text)).inserted else { continue }
                details.append("\(whose(promise.owedBy, owners: owners, reader: &reader)): \(text).")
            }
        }
        if let summary = meetings.prefix(4).lazy.compactMap({ $0.summary.flatMap(Self.clause) }).first,
           seen.insert(YapTripName.key(summary)).inserted {
            details.append("Last time: \(summary).")
        }
        return details
    }

    private func whose(_ name: String?, owners: Set<String>, reader: inout NameReader) -> String {
        guard let name, YapPY2SecretScrubber.fits(name) else { return "Still open" }
        if ["you", "me", "i"].contains(YapTripName.key(name)) { return "You promised" }
        guard let person = reader.person(name) else { return "Still open" }
        return owners.contains(person.key) ? "You promised" : "\(person.name.first) promised"
    }

    /// The first sentence of a text, at most ten words of it. The whole text is judged before
    /// anything is cut off: half a secret is not recognized as one.
    private static func clause(_ text: String) -> String? {
        guard let safe = YapPY2SecretScrubber.spoken(text),
              let sentence = YapSpokenText.sentences(in: YapSpokenText.cleaned(safe)).first else { return nil }
        let short = YapSpokenText.cut(sentence.text, toWords: 10)
        return short.isEmpty ? nil : short
    }

    /// How long a calm voice needs, on the long side. Counted by words where they are set
    /// apart by spaces and by characters where they are not. Digits are said one by one.
    static func seconds(toSay text: String) -> Double {
        var words = 0, letters = 0, dense = 0, digits = 0, pauses = 0
        var isInWord = false
        for scalar in text.unicodeScalars {
            let isSpace = scalar.properties.isWhitespace
            if !isSpace, !isInWord { words += 1 }
            isInWord = !isSpace
            switch scalar.value {
            case 0x30...0x39: digits += 1
            case 0x2C, 0x2E, 0x3A, 0x3B, 0x21, 0x3F: pauses += 1
            // Thai to Khmer, then kana, Chinese and Korean.
            case 0x0E00...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x9FFF, 0xAC00...0xD7AF, 0x20000...0x3FFFF: dense += 1
            default: if !isSpace { letters += 1 }
            }
        }
        // In hundredths, so that the sum is exact.
        let hundredths = 40 + max(words * 38, letters * 7) + dense * 20 + digits * 25 + pauses * 15
        return Double(hundredths) / 100
    }

    // MARK: - Names

    private struct Person {
        var name: YapCalendarPersonName
        var key: String
    }

    /// Reads each spelling once. The same few people are in most meetings.
    private struct NameReader {
        var budget: Int
        var known: [String: Person?] = [:]

        init(budget: Int) { self.budget = budget }

        mutating func person(_ raw: String) -> Person? {
            guard YapPY2SecretScrubber.fits(raw) else { return nil }
            if let person = known[raw] { return person }
            guard budget > 0 else { return nil }
            budget -= 1
            // All of it is judged, and not only the words that look like a name.
            let isSafe = !YapPY2SecretScrubber.hasSecret(YapPY2SecretScrubber.withoutLinks(raw), isSpoken: true)
            let person = (isSafe ? YapCalendarPersonName(raw: YapPY2SecretScrubber.visible(raw)) : nil).flatMap { name -> Person? in
                guard name.full.count <= 60, !YapPY2SecretScrubber.hasSecret(name.full, isSpoken: true) else { return nil }
                return Person(name: name, key: YapTripName.key(name.full))
            }
            known[raw] = .some(person)
            return person
        }
    }
}
