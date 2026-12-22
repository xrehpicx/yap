import Foundation

// What the calendar can tell Yap about the meeting being recorded: a title, and how the
// people in it spell their names. The app reads EventKit and hands over plain snapshots;
// which event it is and what is taken from it are decided here, so both are unit tested.

/// One calendar event, copied out of EventKit by the app.
public struct YapCalendarEventSnapshot: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var startDate: Date
    public var endDate: Date
    /// Names as the calendar has them, or an email address where it has nothing better.
    public var attendeeNames: [String]
    public var isAllDay: Bool

    public init(
        id: String,
        title: String,
        startDate: Date,
        endDate: Date,
        attendeeNames: [String] = [],
        isAllDay: Bool = false
    ) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.attendeeNames = attendeeNames
        self.isAllDay = isAllDay
    }
}

/// What one event gives a meeting that is about to be recorded.
public struct YapCalendarPriming: Equatable, Sendable {
    public var eventID: String
    /// "Design Review · Maya & Alex". `nil` when the event says nothing worth a title, and
    /// the meeting keeps the one Yap gives it.
    public var title: String?
    /// The attendees' names, for the recognizer and the keyboard's word list.
    public var vocabularyTerms: [String]

    public init(eventID: String, title: String?, vocabularyTerms: [String]) {
        self.eventID = eventID
        self.title = title
        self.vocabularyTerms = vocabularyTerms
    }
}

/// Picks the event a meeting belongs to and reads a title and names off it.
///
/// With Privacy Lock on, or calendar priming switched off, every question asked of it is
/// answered with nothing.
public struct YapCalendarPrimingEngine: Equatable, Sendable {
    /// How long before it starts an event counts.
    public static let leadTime: TimeInterval = 10 * 60
    /// How long after it ended an event still counts.
    public static let trailTime: TimeInterval = 5 * 60
    /// In its last minutes an event gives way to the one about to start.
    static let handoverTime: TimeInterval = 5 * 60

    /// An invitation to more people than this is titled without their names.
    static let maxNamedAttendees = 6
    static let maxAttendees = 40
    public static let maxVocabularyTerms = 60
    static let maxSubjectLength = 60
    static let maxTitleBytes = 2_000

    public var isEnabled: Bool
    public var isPrivacyLocked: Bool
    /// The user's own names. Left out of titles: a meeting is not called after its owner.
    public var ownerNames: [String]

    public init(isEnabled: Bool, isPrivacyLocked: Bool, ownerNames: [String] = []) {
        self.isEnabled = isEnabled
        self.isPrivacyLocked = isPrivacyLocked
        self.ownerNames = ownerNames
    }

    private var isAllowed: Bool {
        isEnabled && !isPrivacyLocked
    }

    // MARK: - Which Event

    /// The event being held at `now`, or the nearest one within
    /// `[startDate - 10 min, endDate + 5 min]`.
    ///
    /// An event under way comes first, then one about to start, then one just over. Of two
    /// under way the later start wins: the call inside a day-long block. An all-day event is
    /// only returned when no timed one matches.
    public func activeOrUpcomingEvent(in events: [YapCalendarEventSnapshot], at now: Date) -> YapCalendarEventSnapshot? {
        guard isAllowed else { return nil }
        if let timed = events.filter({ !$0.isAllDay }).compactMap({ Self.ranked($0, at: now) }).min(by: Self.precedes) {
            return timed.event
        }
        return events
            .filter { $0.isAllDay && $0.startDate <= now && now <= $0.endDate }
            .min { ($0.startDate, $1.id) > ($1.startDate, $0.id) }
    }

    /// What the event at `now` gives the meeting, or `nil` when there is none, or it has
    /// neither a title nor a name to give.
    public func priming(in events: [YapCalendarEventSnapshot], at now: Date) -> YapCalendarPriming? {
        activeOrUpcomingEvent(in: events, at: now).flatMap(priming(for:))
    }

    public func priming(for event: YapCalendarEventSnapshot) -> YapCalendarPriming? {
        guard isAllowed else { return nil }
        let title = suggestedTitle(for: event)
        let terms = vocabularyTerms(for: event) ?? []
        guard title != nil || !terms.isEmpty else { return nil }
        return YapCalendarPriming(eventID: event.id, title: title, vocabularyTerms: terms)
    }

    private struct Ranked {
        var event: YapCalendarEventSnapshot
        /// 0 under way, 1 about to start, 2 under way but nearly over, 3 just over.
        var stage: Int
        var distance: TimeInterval
    }

    private static func ranked(_ event: YapCalendarEventSnapshot, at now: Date) -> Ranked? {
        // An event that ends before it starts is taken as a moment.
        let end = max(event.startDate, event.endDate)
        guard now >= event.startDate.addingTimeInterval(-leadTime), now <= end.addingTimeInterval(trailTime) else {
            return nil
        }
        if now < event.startDate {
            return Ranked(event: event, stage: 1, distance: event.startDate.timeIntervalSince(now))
        }
        if now >= end, end > event.startDate {
            return Ranked(event: event, stage: 3, distance: now.timeIntervalSince(end))
        }
        // One shorter than the handover is not "nearly over" from its first second.
        let isNearlyOver = end.timeIntervalSince(now) <= handoverTime
            && now.timeIntervalSince(event.startDate) > handoverTime
        return Ranked(event: event, stage: isNearlyOver ? 2 : 0, distance: now.timeIntervalSince(event.startDate))
    }

    private static func precedes(_ a: Ranked, _ b: Ranked) -> Bool {
        if a.stage != b.stage { return a.stage < b.stage }
        if a.distance != b.distance { return a.distance < b.distance }
        if a.event.attendeeNames.count != b.event.attendeeNames.count {
            return a.event.attendeeNames.count > b.event.attendeeNames.count
        }
        return a.event.id < b.event.id
    }

    // MARK: - Title

    /// "Design Review · Maya & Alex".
    public func suggestedTitle(for event: YapCalendarEventSnapshot) -> String? {
        guard isAllowed else { return nil }
        let subject = Self.cleanSubject(event.title)
        let owners = Set(ownerNames.compactMap(YapCalendarPersonName.init(raw:)).map { $0.full.lowercased() })
        let people = Self.people(in: event).filter { !owners.contains($0.full.lowercased()) }

        guard !subject.isEmpty else {
            return Self.nameList(people)
        }
        // "1:1 with Maya" already says who it is with.
        let words = Set(subject.lowercased().split { !$0.isLetter }.map(String.init))
        let isNamed = people.contains { words.contains($0.first.lowercased()) }
        guard !isNamed, people.count <= Self.maxNamedAttendees, let names = Self.nameList(people) else {
            return subject
        }
        return "\(subject) · \(names)"
    }

    /// "Maya", "Maya & Alex", "Maya, Alex & Sam", "Maya, Alex & 3 others".
    private static func nameList(_ people: [YapCalendarPersonName]) -> String? {
        let firsts = people.map { $0.first.lowercased() }
        let names = people.map { person in
            // Two of the same first name are told apart by the whole one.
            firsts.filter { $0 == person.first.lowercased() }.count > 1 ? person.full : person.first
        }
        switch names.count {
        case 0: return nil
        case 1: return names[0]
        case 2: return "\(names[0]) & \(names[1])"
        case 3: return "\(names[0]), \(names[1]) & \(names[2])"
        default: return "\(names[0]), \(names[1]) & \(names.count - 2) others"
        }
    }

    // Services only count where the calendar app put them: before a colon, after a dash, in
    // brackets. "Google Meet rollout" is what that meeting is about.
    private static let service = "(?:join\\s+(?:the\\s+|our\\s+|a\\s+)?)?(?:"
        + "zoom(?:\\s+(?:video|cloud))?(?:\\s+(?:meetings?|call|webinar|link|room))?"
        + "|google\\s+(?:meet|hangouts?)(?:\\s+(?:meeting|call|link))?"
        + "|(?:(?:microsoft|ms)\\s+)?teams(?:\\s+(?:meeting|call|link))?"
        + "|(?:cisco\\s+)?webex(?:\\s+(?:meeting|call|link))?"
        + "|skype(?:\\s+(?:meeting|call))?|face\\s?time(?:\\s+(?:video\\s+)?call)?|slack\\s+huddle"
        + "|(?:video|conference|online|virtual)\\s+(?:call|meeting|conference)|go\\s?to\\s?meeting"
        + ")"
    private static let mailPrefix = "(?:re|fwd?|(?:updated\\s+)?invitation|accepted|tentative)"

    private static let links = [
        "(?:https?://|www\\.)[^\\s)\\]>]++",
        "(?<![\\w.-])[\\w.-]*?\\b(?:zoom\\.us|meet\\.google\\.com|teams\\.microsoft\\.com|teams\\.live\\.com|webex\\.com)\\b[^\\s)\\]>]*+"
    ]
    /// The links that say nothing about what stands behind them. One that ends
    /// like a label ("…/password", "…?pwd=") stays until the line has been judged.
    private static let closedLinks = links.map { YapEcosystemText.regex("(?:\($0))(?<!(?:[:=]|pass|word|code|phrase|passwd|pwd|pin|otp|token|secret|key)\\W{0,8})") }
    /// Links and the number a calendar app puts behind a title. Never a passcode: a line with
    /// one on it is gone by then.
    private static let joiningDetails = (links + ["\\bmeeting\\s+id\\s*[=:#]?\\s*\\d(?:[\\s-]?\\d){2,}+(?![^\\s)\\]>|·•,;/])"])
        .map { YapEcosystemText.regex($0) }

    /// `(pattern, what takes its place)`, applied over and over until nothing changes.
    private static let boilerplate: [(NSRegularExpression, String)] = [
        ("[(\\[{<]\\s*(?:(?:via|on|over)\\s+)?\(service)\\s*[)\\]}>]", " "),
        ("[(\\[{]\\s*[)\\]}]", " "),
        ("^\\s*\(mailPrefix)\\s*:\\s*", ""),
        ("^\\s*\(service)\\s*(?:[|:·•]+|\\s[-–—]+\\s)\\s*", ""),
        ("\\s*(?:(?<![|:·•])[|:·•]++|\\s[-–—/@]++)\\s*\(service)\\s*$", ""),
        ("\\s+(?:via|on|over)\\s+\(service)\\s*$", ""),
        // "Maya Chen's Zoom Meeting" is what Zoom calls a meeting nobody named.
        ("^\\s*(?:\\S+\\s+){0,3}\\S+['’]s?\\s+(?:personal\\s+)?(?:zoom|webex)\\s+(?:meeting|room)(?:\\s+room)?\\s*$", ""),
        ("^\\s*\(service)\\s*$", "")
    ].map { (YapEcosystemText.regex($0.0), $0.1) }

    private static let email = YapEcosystemText.regex("(?:mailto:)?(?<![\\w.+-])[\\w.+-]++@[\\w-]+(?:\\.[\\w-]+)+")

    /// The title without the lines that hold a password or a key; "" when it is one line and
    /// has one on it, or is too long to be a title.
    private static func withoutSecrets(_ raw: String) -> String {
        guard raw.utf8.count <= maxTitleBytes else { return "" }
        func removing(_ patterns: [NSRegularExpression], from line: String) -> String {
            patterns.reduce(YapEcosystemText.singleLine(line)) { YapEcosystemText.replace($1, in: $0, with: " ") }
        }
        // Secrets are looked for in whole lines, before anything but a link is taken out of
        // them: "Password: 1234 - 5678" without its first half does not look like one.
        let lines = YapEcosystemText.lines(of: raw, maxBytes: maxTitleBytes, maxLines: 50).map { removing(closedLinks, from: $0) }
        let safe = YapSensitiveText.safeLines(lines).map { removing(joiningDetails, from: $0) }
        let text = YapEcosystemText.singleLine(safe.joined(separator: " "))
        return YapSensitiveText.containsSecret(text) ? "" : text
    }

    /// The title without the video service, links, meeting codes, email domains and secrets.
    static func cleanSubject(_ raw: String) -> String {
        var text = withoutSecrets(raw)
        while let match = YapEcosystemText.firstRange(of: email, in: text) {
            text.replaceSubrange(match, with: YapCalendarPersonName.words(fromEmail: String(text[match])).joined(separator: " "))
        }
        for _ in 0..<6 {
            let before = text
            for (pattern, replacement) in boilerplate {
                text = YapEcosystemText.replace(pattern, in: text, with: replacement)
            }
            text = YapEcosystemText.singleLine(text)
            while let first = text.first, " :|-–—·•,;/".contains(first) { text.removeFirst() }
            while let last = text.last, " :|-–—·•,;/@&".contains(last) { text.removeLast() }
            if text == before { break }
        }
        // Once more: with the boilerplate gone, a label may stand next to its value.
        guard text.contains(where: { $0.isLetter || $0.isNumber }), !YapSensitiveText.containsSecret(text) else { return "" }
        return YapEcosystemText.shortened(text, limit: maxSubjectLength)
    }

    // MARK: - Names

    /// Each attendee's full, first and last name, every spelling once, in the order of the
    /// invitation. `nil` when nothing may be read from the calendar.
    ///
    /// A first or last name that is also an ordinary word ("Will", "Grace") is only given as
    /// part of the full name: on its own it would capitalize the word everywhere.
    public func vocabularyTerms(for event: YapCalendarEventSnapshot) -> [String]? {
        guard isAllowed else { return nil }
        var seen = Set<String>()
        var terms: [String] = []
        for person in Self.people(in: event) {
            let single = [person.first, person.last].compactMap { $0 }
                .filter { $0.count >= 2 && !Self.wordsThatAreNames.contains($0.lowercased()) }
            for term in (person.last == nil ? [] : [person.full]) + single where seen.insert(term.lowercased()).inserted {
                terms.append(term)
            }
        }
        return Array(terms.prefix(Self.maxVocabularyTerms))
    }

    private static func people(in event: YapCalendarEventSnapshot) -> [YapCalendarPersonName] {
        var seen = Set<String>()
        return Array(
            event.attendeeNames.prefix(500)
                .compactMap(YapCalendarPersonName.init(raw:))
                .filter { seen.insert($0.full.lowercased()).inserted }
                .prefix(maxAttendees)
        )
    }

    private static let wordsThatAreNames: Set<String> = [
        "will", "mark", "grace", "may", "hope", "joy", "faith", "rose", "bill", "rob", "sue", "pat", "art", "drew",
        "chase", "hunter", "young", "long", "king", "price", "brown", "green", "white", "black", "gray", "grey", "iris",
        "april", "june", "august", "dawn", "summer", "autumn", "jade", "ruby", "pearl", "amber", "ivy", "olive", "lily",
        "daisy", "frank", "grant", "dean", "miles", "wade", "cash", "chance", "major", "guy", "gene", "rich", "nick",
        "jack", "ray", "sunny", "sky", "wood", "woods", "hill", "stone", "field", "fields", "park", "banks", "bush",
        "cook", "baker", "carpenter", "mason", "smith", "page", "case", "day", "best", "small", "little", "short",
        "sharp", "strong", "power", "powers", "church", "bishop", "knight", "love", "low", "you", "so", "an", "do", "he"
    ]
}

/// A person's name read off an invitation.
struct YapCalendarPersonName: Equatable, Sendable {
    var first: String
    var last: String?
    var full: String

    /// Takes "Maya Chen", "Chen, Maya", "Maya Chen <maya@acme.com>", "Dr. Maya R. Chen (Acme)"
    /// and "maya.chen@acme.com". `nil` for a room, a mailing list, a bot, or an address that
    /// does not spell a name out: "mchen@acme.com" would teach the recognizer a word that
    /// does not exist.
    init?(raw: String) {
        var text = YapEcosystemText.singleLine(String(raw.prefix(200)))
        text = YapEcosystemText.replace(Self.bracketed, in: text, with: " ")
        text = text.split(separator: "|").first.map(String.init) ?? ""
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”,;"))

        var words: [String]
        if text.contains("@") {
            words = Self.words(fromEmail: text)
            guard words.count >= 2 else { return nil }
        } else {
            let parts = text.split(separator: ",").map { $0.split(separator: " ").map(String.init) }
            // "Chen, Maya" is turned round; "Maya Chen, PhD" loses what follows the comma.
            if parts.count >= 2, let given = parts.last(where: { !$0.isEmpty }), let family = parts.first,
               given.count <= 2, !given.contains(where: Self.isSuffix) {
                words = given + family
            } else {
                words = parts.first ?? []
            }
        }
        let lowered = words.map { $0.lowercased() }
        guard !lowered.contains(where: { Self.notPeople.contains($0) }) else { return nil }
        guard !words.contains(where: { $0.contains(where: \.isNumber) }) else { return nil }

        words = words.filter { word in
            let bare = word.filter(\.isLetter)
            return !bare.isEmpty && !Self.isSuffix(word) && !Self.honorifics.contains(bare.lowercased())
        }
        // "R." in the middle, or a lone "J" in front, is an initial and not a name.
        words = words.filter { word in
            let bare = word.filter(\.isLetter)
            return bare.count > 1 || !(bare.first?.isASCII ?? true)
        }
        guard (1...5).contains(words.count),
              words.allSatisfy({ $0.allSatisfy { $0.isLetter || "'’-.".contains($0) } }) else { return nil }

        // "Password sunflower" is not somebody.
        guard !YapSensitiveText.containsSecret(words.joined(separator: " ")) else { return nil }

        words = words.enumerated().map { index, word in
            index > 0 && Self.particles.contains(word) ? word : Self.capitalized(word)
        }
        first = words[0]
        full = words.joined(separator: " ")
        if words.count > 1 {
            var start = words.count - 1
            while start > 1, Self.particles.contains(words[start - 1].lowercased()) { start -= 1 }
            last = words[start...].joined(separator: " ")
        } else {
            last = nil
        }
    }

    /// "maya.chen+work@acme.com" → ["Maya", "Chen"].
    static func words(fromEmail email: String) -> [String] {
        var local = email.replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
        local = String(local.prefix { $0 != "@" }.prefix { $0 != "+" })
        return local
            .split { "._-".contains($0) }
            .map { $0.filter(\.isLetter) }
            .filter { $0.count >= 2 }
            .map { capitalized(String($0)) }
    }

    /// "MAYA" and "maya" read "Maya"; "McDonald" and "O'Brien" are left as they are.
    private static func capitalized(_ word: String) -> String {
        guard word == word.lowercased() || (word.count > 2 && word == word.uppercased()) else { return word }
        var startsWord = true
        return String(word.lowercased().flatMap { character -> [Character] in
            defer { startsWord = !character.isLetter }
            return startsWord ? Array(character.uppercased()) : [character]
        })
    }

    private static func isSuffix(_ word: String) -> Bool {
        suffixes.contains(word.lowercased().filter(\.isLetter))
    }

    private static let bracketed = YapEcosystemText.regex("<[^>]*>|\\([^)]*\\)|\\[[^\\]]*\\]")
    private static let suffixes: Set<String> = ["phd", "md", "mba", "jr", "sr", "ii", "iii", "iv", "esq", "cpa", "pmp", "dds", "rn"]
    private static let honorifics: Set<String> = ["dr", "mr", "mrs", "ms", "mx", "prof", "professor", "sir"]
    private static let particles: Set<String> = [
        "van", "von", "de", "del", "della", "da", "di", "la", "le", "bin", "ibn", "al", "el", "ter", "ten", "den", "der",
        "dos", "das", "du", "st", "st."
    ]
    private static let notPeople: Set<String> = [
        "room", "conference", "boardroom", "resource", "calendar", "team", "group", "everyone", "all", "staff", "list",
        "noreply", "reply", "donotreply", "notetaker", "bot", "assistant", "recorder", "otter.ai", "fireflies.ai",
        "support", "info", "sales", "admin", "office", "unknown", "guest", "projector", "desk"
    ]
}
