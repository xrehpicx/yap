import Foundation

// What Yap's Shortcuts actions take and give back, the lock in front of them, and the two
// texts they make: a note in Markdown and an issue. The App Intents themselves are the app's.

// MARK: - Answers

/// Why an action gave nothing back. None of them says anything about what was asked.
public enum YapShortcutsRefusal: String, Error, Codable, CaseIterable, Sendable {
    case privacyLocked
    /// Nothing usable was passed in.
    case emptyInput
    case nothingFound
    /// Stopping Ambient on a Mac would have ended the meeting it is recording.
    case meetingInProgress
    case failed

    public var message: String {
        switch self {
        case .privacyLocked: return "Privacy Lock is on. Turn it off in Yap to use this action."
        case .emptyInput: return "There’s no text to work with."
        case .nothingFound: return "Yap didn’t find anything."
        case .meetingInProgress: return "Your Mac is recording a meeting. Stop it there or in Yap."
        case .failed: return "Yap couldn’t finish this. Try again."
        }
    }
}

public enum YapShortcutsOutcome<Response: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case success(Response)
    case refused(YapShortcutsRefusal)

    public var response: Response? {
        if case .success(let response) = self { return response }
        return nil
    }

    public var refusal: YapShortcutsRefusal? {
        if case .refused(let refusal) = self { return refusal }
        return nil
    }
}

public protocol YapShortcutsAction: Codable, Equatable, Sendable {
    associatedtype Response: Codable, Equatable, Sendable
    /// Its answer holds something that was said, so it is refused under Privacy Lock. An
    /// action that only takes something in, or presses a button, is not.
    static var returnsWords: Bool { get }
}

/// The one way an action is run.
public enum YapShortcutsGate {
    /// The lock is asked before anything is read, and again when the answer is ready: it may
    /// have come on in between.
    public static func perform<Action: YapShortcutsAction>(
        _ action: Action,
        isPrivacyLocked: () -> Bool,
        _ body: (Action) throws -> Action.Response
    ) -> YapShortcutsOutcome<Action.Response> {
        if Action.returnsWords, isPrivacyLocked() { return .refused(.privacyLocked) }
        let outcome: YapShortcutsOutcome<Action.Response>
        do { outcome = .success(try body(action)) } catch { outcome = .refused(refusal(for: error)) }
        return Action.returnsWords && isPrivacyLocked() ? .refused(.privacyLocked) : outcome
    }

    /// The same for an answer that takes a while.
    public static func perform<Action: YapShortcutsAction>(
        _ action: Action,
        isPrivacyLocked: @Sendable () async -> Bool,
        _ body: @Sendable (Action) async throws -> Action.Response
    ) async -> YapShortcutsOutcome<Action.Response> {
        if Action.returnsWords, await isPrivacyLocked() { return .refused(.privacyLocked) }
        let outcome: YapShortcutsOutcome<Action.Response>
        do { outcome = .success(try await body(action)) } catch { outcome = .refused(refusal(for: error)) }
        if Action.returnsWords, await isPrivacyLocked() { return .refused(.privacyLocked) }
        return outcome
    }

    /// Any other error stays here: its text could quote what it failed on.
    private static func refusal(for error: Error) -> YapShortcutsRefusal {
        error as? YapShortcutsRefusal ?? .failed
    }
}

// MARK: - The Actions

/// A moment an action found or made.
public struct YapShortcutsMoment: Codable, Equatable, Sendable {
    public var momentID: UUID
    public var date: Date

    public init(momentID: UUID, date: Date) {
        self.momentID = momentID
        self.date = date
    }

    public var deepLinkURL: URL { YapMomentDeepLink.url(for: momentID) }
}

public struct YapGetLatestMeetingSummary: YapShortcutsAction {
    public typealias Response = YapMeetingNote
    public static let returnsWords = true

    public init() {}

    /// The last meeting that has ended, as text. Refused unless the saved settings say that Privacy
    /// Lock is off: settings that are missing or cannot be read count as locked. That is asked before
    /// a meeting is read, after, and once more when the text is ready.
    public func markdown(from store: YapSharedStore) throws -> String {
        try markdown(from: store, isPrivacyLocked: { !store.isPrivacyLockConfirmedOff() })
    }

    func markdown(from store: YapSharedStore, isPrivacyLocked: () -> Bool) throws -> String {
        let outcome = YapShortcutsGate.perform(self, isPrivacyLocked: isPrivacyLocked) { _ in
            guard let meeting = store.loadMeetings().filter({ $0.endedAt != nil }).max(by: { $0.startedAt < $1.startedAt })
            else { throw YapShortcutsRefusal.nothingFound }
            return YapMeetingNote(session: meeting, turns: store.loadTurns(), bookmarks: store.loadBookmarks(), summary: [])
        }
        switch outcome {
        case .refused(let reason): throw reason
        case .success(let note):
            let text = try YapMarkdownNoteExporter.markdown(for: note, isPrivacyLocked: false)
            guard !isPrivacyLocked() else { throw YapShortcutsRefusal.privacyLocked }
            return text
        }
    }
}

public struct YapSearchAmbientTimeline: YapShortcutsAction {
    public static let returnsWords = true
    public static let maxResults = 50
    /// What is longer is cut, here and in the other actions, as soon as it comes in: nothing
    /// is searched, matched or sent on before that.
    public static let queryLimit = 200
    static let excerptLimit = 240

    public struct Hit: Codable, Equatable, Sendable {
        public var moment: YapShortcutsMoment
        public var speaker: String
        public var excerpt: String
    }

    public struct Response: Codable, Equatable, Sendable {
        /// Newest first.
        public var hits: [Hit]

        public init(hits: [Hit]) {
            self.hits = hits
        }
    }

    public let query: String
    public let since: Date?
    public let limit: Int

    public init(query: String, since: Date? = nil, limit: Int = 10) {
        self.query = YapBridgeText.input(query, limit: Self.queryLimit)
        self.since = since
        self.limit = min(max(1, limit), Self.maxResults)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            query: try c.decode(String.self, forKey: .query),
            since: try c.decodeIfPresent(Date.self, forKey: .since),
            limit: try c.decode(Int.self, forKey: .limit)
        )
    }

    /// The Ambient turns that have every word of the query in them. Run it inside the gate.
    public func run(on turns: [YapTranscriptTurn]) throws -> Response {
        let words = query.split { !($0.isLetter || $0.isNumber) }.map(String.init)
        guard !words.isEmpty else { throw YapShortcutsRefusal.emptyInput }
        let found = turns.filter { turn in
            turn.source == .ambient && since.map { turn.timestamp >= $0 } ?? true && words.allSatisfy { word in
                [turn.text, turn.speaker].contains {
                    $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
            }
        }
        .sorted { ($0.timestamp, $0.id.uuidString) > ($1.timestamp, $1.id.uuidString) }
        guard !found.isEmpty else { throw YapShortcutsRefusal.nothingFound }
        return Response(hits: found.prefix(limit).map { turn in
            Hit(
                moment: YapShortcutsMoment(momentID: turn.id, date: turn.timestamp),
                speaker: turn.speaker,
                excerpt: YapBridgeText.capped(YapBridgeText.flat(turn.text), at: Self.excerptLimit)
            )
        })
    }
}

/// Puts a piece of text into the Ambient timeline. Works under Privacy Lock: it shows nothing.
public struct YapSaveToAmbient: YapShortcutsAction {
    public typealias Response = YapShortcutsMoment
    public static let returnsWords = false
    public static let textLimit = 4_000

    /// More than `textLimit`, so that `validatedText` can tell that it was longer.
    static let inputLimit = 8_000

    public let text: String

    public init(text: String) {
        self.text = YapBridgeText.input(text, limit: Self.inputLimit)
    }

    public init(from decoder: Decoder) throws {
        self.init(text: try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .text))
    }

    /// The text to keep.
    public func validatedText() throws -> String {
        guard let line = YapBridgeText.line(text, limit: Self.textLimit) else { throw YapShortcutsRefusal.emptyInput }
        return line
    }
}

/// Marks this moment. Works under Privacy Lock, as the button on the Lock Screen does.
public struct YapMarkMoment: YapShortcutsAction {
    public typealias Response = YapShortcutsMoment
    public static let returnsWords = false

    public init() {}
}

/// Always-On Ambient on a paired Mac.
public struct YapControlMacAmbient: YapShortcutsAction {
    public static let returnsWords = false

    public enum Command: String, Codable, CaseIterable, Sendable {
        case start, stop, togglePause
    }

    public struct Response: Codable, Equatable, Sendable {
        public var isListening: Bool

        public init(isListening: Bool) {
            self.isListening = isListening
        }
    }

    public var command: Command
    /// `YapPairedMac.id`. `nil` is the Primary Sync Mac.
    public var macID: UUID?

    public init(command: Command, macID: UUID? = nil) {
        self.command = command
        self.macID = macID
    }

    /// The `action` of `POST /v1/remote/action`.
    ///
    /// The Mac's `stopSession` and `togglePause` act on whatever is running. During a meeting
    /// that is the meeting, which nobody asked to end by stopping Ambient.
    public func remoteActionName(isMacInMeeting: Bool) throws -> String {
        guard command == .start || !isMacInMeeting else { throw YapShortcutsRefusal.meetingInProgress }
        switch command {
        case .start: return "startAmbient"
        case .stop: return YapRemoteMacActionKind.stopSession.rawValue
        case .togglePause: return YapRemoteMacActionKind.togglePause.rawValue
        }
    }
}

public struct YapAskMemory: YapShortcutsAction {
    public static let returnsWords = true
    public static let questionLimit = 500

    public struct Response: Codable, Equatable, Sendable {
        public var answer: String
        /// The moments the answer was made from.
        public var sources: [YapShortcutsMoment]

        public init(answer: String, sources: [YapShortcutsMoment]) {
            self.answer = answer
            self.sources = sources
        }
    }

    public let question: String

    public init(question: String) {
        self.question = YapBridgeText.input(question, limit: Self.questionLimit)
    }

    public init(from decoder: Decoder) throws {
        self.init(question: try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .question))
    }
}

public struct YapDraftIssueFromVoice: YapShortcutsAction {
    public typealias Response = YapVoiceIssueDraft
    public static let returnsWords = true

    public let note: String

    public init(note: String) {
        self.note = YapBridgeText.input(note, limit: YapVoiceIssueDrafter.noteLimit)
    }

    public init(from decoder: Decoder) throws {
        self.init(note: try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .note))
    }

    public func run() throws -> YapVoiceIssueDraft {
        guard let draft = YapVoiceIssueDrafter.draft(from: note) else { throw YapShortcutsRefusal.emptyInput }
        return draft
    }
}

// MARK: - A Meeting as a Note

public struct YapMeetingNote: Codable, Equatable, Sendable {
    public struct ActionItem: Codable, Equatable, Sendable {
        public var text: String
        public var owner: String?
        public var isDone: Bool

        public init(text: String, owner: String? = nil, isDone: Bool = false) {
            self.text = text
            self.owner = owner
            self.isDone = isDone
        }
    }

    public struct Moment: Codable, Equatable, Sendable {
        public var momentID: UUID
        /// Seconds into the meeting.
        public var offsetSeconds: Double
        public var text: String

        public init(momentID: UUID, offsetSeconds: Double, text: String) {
            self.momentID = momentID
            self.offsetSeconds = offsetSeconds
            self.text = text
        }
    }

    public var title: String
    public var date: Date
    public var attendees: [String]
    public var summary: [String]
    public var decisions: [String]
    public var actionItems: [ActionItem]
    public var moments: [Moment]

    public init(
        title: String,
        date: Date,
        attendees: [String] = [],
        summary: [String] = [],
        decisions: [String] = [],
        actionItems: [ActionItem] = [],
        moments: [Moment] = []
    ) {
        self.title = title
        self.date = date
        self.attendees = attendees
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.moments = moments
    }

    /// The note of a recorded meeting. Decisions and things to do are read off its turns the
    /// way the timeline reads them, and each mark takes the words said nearest to it.
    public init(
        session: YapMeetingSession, turns: [YapTranscriptTurn], bookmarks: [YapMomentBookmark] = [], summary: [String]
    ) {
        let said = turns.filter { $0.sessionId == session.id }.sorted { $0.timestamp < $1.timestamp }
        func lines(_ intent: YapTurnIntent) -> [String] {
            said.filter { YapTurnIntentReader.intents(of: $0).contains(intent) }.map { YapTurnIntentReader.line($0.text) }
        }
        self.init(
            title: session.title,
            date: session.startedAt,
            attendees: session.participants,
            summary: summary,
            decisions: lines(.decision),
            actionItems: lines(.action).map { ActionItem(text: $0) },
            moments: bookmarks.filter { $0.sessionId == session.id }.map { bookmark in
                let nearest = said.min {
                    abs($0.timestamp.timeIntervalSince(bookmark.timestamp))
                        < abs($1.timestamp.timeIntervalSince(bookmark.timestamp))
                }
                return Moment(
                    momentID: bookmark.id,
                    offsetSeconds: bookmark.offsetSeconds,
                    text: nearest.map { YapTurnIntentReader.line($0.text) } ?? ""
                )
            }
        )
    }
}

/// A note as Markdown, for Obsidian, Apple Notes and Notion. The same note is the same text
/// every time, byte for byte, so exporting it again changes nothing.
public enum YapMarkdownNoteExporter {
    public struct Options: Codable, Equatable, Sendable {
        /// The block of properties Obsidian reads. Apple Notes would show it as text.
        public var includesFrontmatter: Bool
        public var tags: [String]

        public init(includesFrontmatter: Bool = false, tags: [String] = ["yap"]) {
            self.includesFrontmatter = includesFrontmatter
            self.tags = tags
        }

        public static let obsidian = Options(includesFrontmatter: true)
        public static let appleNotes = Options()
        public static let notion = Options()
    }

    public static let summaryLimit = 3

    /// Throws `.privacyLocked` under Privacy Lock.
    public static func markdown(
        for note: YapMeetingNote,
        options: Options = Options(),
        isPrivacyLocked: Bool,
        calendar: Calendar = .current
    ) throws -> String {
        guard !isPrivacyLocked else { throw YapShortcutsRefusal.privacyLocked }
        let title = YapBridgeText.line(note.title, limit: 200) ?? "Meeting"
        let day = stamp(note.date, calendar: calendar)
        var blocks: [String] = []

        if options.includesFrontmatter {
            var lines = ["---", "title: \(quoted(title))", "date: \(day.date)T\(day.time):00\(day.zone)"]
            let attendees = cleaned(note.attendees)
            if !attendees.isEmpty { lines.append("attendees: [\(attendees.map(quoted).joined(separator: ", "))]") }
            let tags = cleaned(options.tags.map(tag))
            if !tags.isEmpty { lines.append("tags: [\(tags.map(quoted).joined(separator: ", "))]") }
            blocks.append((lines + ["---"]).joined(separator: "\n"))
        }
        blocks.append("# \(escaped(title))")
        blocks.append("\(day.date) \(day.time)")

        func section(_ heading: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            blocks.append("## \(heading)")
            blocks.append(lines.joined(separator: "\n"))
        }
        section("Summary", cleaned(note.summary).prefix(summaryLimit).map { "- \(escaped($0))" })
        section("Decisions", cleaned(note.decisions).map { "- \(escaped($0))" })
        section("Action Items", note.actionItems.compactMap { item in
            guard let text = YapBridgeText.line(item.text, limit: 500) else { return nil }
            let owner = YapBridgeText.line(item.owner, limit: 80).map { " (\(escaped($0)))" } ?? ""
            return "- [\(item.isDone ? "x" : " ")] \(escaped(text))\(owner)"
        })
        let moments = note.moments.enumerated().sorted {
            ($0.element.offsetSeconds, $0.offset) < ($1.element.offsetSeconds, $1.offset)
        }
        section("Moments", moments.map { _, moment in
            let time = YapNowPlayingSnapshot.timestamp(moment.offsetSeconds)
            let text = YapBridgeText.line(moment.text, limit: 500).map { " \(escaped($0))" } ?? ""
            return "- [\(time)](\(YapMomentDeepLink.url(for: moment.momentID).absoluteString))\(text)"
        })
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private static func cleaned(_ lines: [String]) -> [String] {
        lines.compactMap { YapBridgeText.line($0, limit: 500) }
    }

    private static func stamp(_ date: Date, calendar: Calendar) -> (date: String, time: String, zone: String) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.hour, .minute], from: date)
        let offset = calendar.timeZone.secondsFromGMT(for: date) / 60
        return (
            YapVibesDates.dayKey(for: date, calendar: gregorian),
            String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0),
            String(format: "%@%02d:%02d", offset < 0 ? "-" : "+", abs(offset) / 60, abs(offset) % 60)
        )
    }

    /// Obsidian tags have no spaces.
    private static func tag(_ text: String) -> String {
        YapBridgeText.flat(text).replacingOccurrences(of: "#", with: "").replacingOccurrences(of: " ", with: "-")
    }

    /// A YAML string that ends where it should whatever is in it.
    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static let inlineMarks = YapBridgePattern(#"([\\`*_\[\]<>|])"#)
    private static let hashAtStart = YapBridgePattern(#"(^|\s)#"#)
    private static let listAtStart = YapBridgePattern(#"^([-+])(?=\s|$|-)"#)
    private static let numberAtStart = YapBridgePattern(#"^(\d{1,9})([.)])(?=\s|$)"#)

    /// What was said shows as it was said: no headings, links, tags or lists come of it.
    static func escaped(_ text: String) -> String {
        var out = inlineMarks.replacing(in: text, with: #"\\$1"#)
        out = hashAtStart.replacing(in: out, with: ##"$1\\#"##)
        out = listAtStart.replacing(in: out, with: #"\\$1"#)
        return numberAtStart.replacing(in: out, with: #"$1\\$2"#)
    }
}

// MARK: - A Spoken Note as an Issue

public struct YapVoiceIssueDraft: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String
    /// Empty when none were said. Nothing is made up.
    public var stepsToReproduce: [String]
    public var labels: [String]

    public init(title: String, summary: String, stepsToReproduce: [String] = [], labels: [String] = []) {
        self.title = title
        self.summary = summary
        self.stepsToReproduce = stepsToReproduce
        self.labels = labels
    }

    /// The text of the issue, in Markdown.
    public var body: String {
        var blocks = ["## Summary", YapMarkdownNoteExporter.escaped(summary)]
        if !stepsToReproduce.isEmpty {
            blocks.append("## Steps to Reproduce")
            blocks.append(stepsToReproduce.enumerated().map {
                "\($0.offset + 1). \(YapMarkdownNoteExporter.escaped($0.element))"
            }.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    public enum Tracker: String, Codable, CaseIterable, Sendable {
        case linear, github, jira
    }

    /// The JSON a Shortcut sends on, under the field names of `tracker`. Which team, project
    /// or repository it goes to is the Shortcut's to add.
    public func webhookBody(for tracker: Tracker) throws -> Data {
        struct GitHub: Encodable { var title, body: String; var labels: [String] }
        struct Linear: Encodable { var title, description: String; var labels: [String] }
        struct Jira: Encodable {
            struct Fields: Encodable { var summary, description: String; var labels: [String] }
            var fields: Fields
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch tracker {
        case .github: return try encoder.encode(GitHub(title: title, body: body, labels: labels))
        case .linear: return try encoder.encode(Linear(title: title, description: body, labels: labels))
        case .jira:
            // Jira takes no spaces in a label.
            let joined = labels.map { $0.replacingOccurrences(of: " ", with: "-") }
            return try encoder.encode(Jira(fields: .init(summary: title, description: body, labels: joined)))
        }
    }
}

/// "File a bug for the keyboard top bar offset. It jumps when I rotate. Steps: open Notes,
/// then rotate" as an issue. Rules, not a model: every word in it was said.
public enum YapVoiceIssueDrafter {
    public static let titleLimit = 80
    public static let noteLimit = 8_000
    static let summaryLimit = 4_000
    static let stepLimit = 20

    private static let opener = YapBridgePattern(
        #"^(?:(?:okay|ok|so|um+|uh+|hey(?: yap)?|yap|please|can you|could you|i want to|i need to|i'd like to|let's)[\s,]+)*(?:(?:file|open|create|log|make|draft|add|report|raise|submit|write)(?: up)?\s+)(?:(?:a|an|the|new|another|quick)\s+)*(?:(?:github|linear|jira)\s+)?(bug report|bug|issue|ticket|task|feature request|feature|improvement|story|defect)\b(?:\s+(?:for|about|that|to|on|saying|where|with|regarding|because))?[\s:,.–-]*"#
    )
    private static let bareOpener = YapBridgePattern(
        #"^(?:there(?:'s| is) (?:a|an|this) (?=\w+ (?:where|that|with|in|when)\b))?(bug report|bug|issue|task|feature request)(?:\s*[:–-]\s*|\s+(?:where|that)\s+)"#
    )
    private static let stepsMarker = YapBridgePattern(
        #"(?:^|(?<=[.!?,;:\n]))\s*(?:the\s+)?(?:steps to reproduce|repro(?:duction)? steps|to reproduce(?: (?:it|this))?|(?<=the )steps(?= are\b)|steps(?=(?: are)?\s*[:,–-]))\b(?:\s+(?:are|is))?[\s:,.–-]*"#
    )
    private static let labelsMarker = YapBridgePattern(
        #"(?:^|(?<=[.!?,;\n]))\s*(?:and\s+)?(?:(?:label|tag) (?:it|this)(?: (?:as|with))?|add (?:the )?(?:labels?|tags?)\s*:?|(?:labels?|tags?)\s*:)\s*([^.!?\n]+)[.!?]?"#
    )
    /// What comes after the steps and is not one.
    private static let afterSteps = YapBridgePattern(#"^(?:expected|actual|instead|it should|this (?:happens|started)|i expect)\b"#)
    private static let stepBreak = YapBridgePattern(
        #"\s*(?:[;\n]+|,?\s*\b(?:and\s+)?then\b,?|,\s*(?:and\s+)?(?=(?:second|third|fourth|fifth|next|finally|lastly|open|close|tap|click|press|hold|type|go|rotate|swipe|scroll|select|choose|switch|turn|start|stop|launch|enable|disable|drag|wait|lock|unlock|paste|copy|send|log|say|record)\b))\s*"#
    )
    private static let stepNumber = YapBridgePattern(
        #"^(?:(?:step\s+)?(?:\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten)\s*[.:),]\s*|(?:first|second|third|fourth|fifth|next|finally|lastly)\b(?:ly)?[\s,:]*|and\s+)"#
    )
    private static let titleBreak = YapBridgePattern(
        #"\s*(?:[;:–—]\s|,\s+(?=(?:it|and|but|which|when|because|so|where|whenever|if|the|this|that|they|i|we|you|every)\b)).*$"#
    )
    private static let article = YapBridgePattern(#"^(?:the|a|an|my|our)\s+"#)

    private static let areas: [(label: String, words: YapBridgePattern)] = [
        ("crash", #"\b(?:crash(?:es|ed|ing)?|freez(?:e|es|ing)|frozen?|hangs?)\b"#),
        ("performance", #"\b(?:slow|lag(?:s|gy|ging)?|stutters?|battery|performance)\b"#),
        ("keyboard", #"\bkeyboard\b"#),
        ("ambient", #"\bambient\b"#),
        ("meetings", #"\bmeetings?\b"#),
        ("sync", #"\b(?:sync(?:s|ed|ing)?|pairing|paired)\b"#),
        ("ios", #"\b(?:ios|iphone|ipad)\b"#),
        ("macos", #"\b(?:macos|mac)\b"#),
    ].map { ($0.0, YapBridgePattern($0.1)) }

    /// `nil` when nothing is left once "file a bug" is taken off. Behind the gate, as
    /// `YapDraftIssueFromVoice`: this does not ask about Privacy Lock itself.
    public static func draft(from spoken: String) -> YapVoiceIssueDraft? {
        let input = YapBridgeText.input(spoken, limit: noteLimit).replacingOccurrences(of: "’", with: "'")
        // Line by line, so that steps typed one under the other stay apart.
        var text = input.split(whereSeparator: \.isNewline).map { YapBridgeText.flat(String($0)) }
            .filter { !$0.isEmpty }.joined(separator: "\n")

        var kind: String?
        for pattern in [opener, bareOpener] {
            if kind == nil, let match = pattern.first(in: text) {
                kind = match[1]?.lowercased()
                text = (text as NSString).replacingCharacters(in: match.range, with: "")
            }
        }

        var spokenLabels: [String] = []
        for match in labelsMarker.all(in: text).reversed() {
            spokenLabels = labels(in: match[1] ?? "") + spokenLabels
            text = (text as NSString).replacingCharacters(in: match.range, with: " ")
        }

        var steps: [String] = []
        if let marker = stepsMarker.first(in: text) {
            let whole = text as NSString
            let tail = YapBridgeText.sentences(whole.substring(from: marker.range.location + marker.range.length))
            let end = tail.firstIndex(where: afterSteps.matches) ?? tail.count
            steps = tail[..<end].flatMap(self.steps)
            text = ([whole.substring(to: marker.range.location)] + tail[end...]).joined(separator: " ")
        }

        let sentences = YapBridgeText.sentences(text)
        guard let first = sentences.first ?? steps.first else { return nil }
        let loose = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:!–—-"))
        var title = titleBreak.replacing(in: first, with: "").trimmingCharacters(in: loose)
        title = article.replacing(in: title, with: "")
        guard title.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }

        let summary = sentences.isEmpty ? first : sentences.map(YapBridgeText.capitalized).joined(separator: " ")
        var allLabels = kindLabel(kind, text: text).map { [$0] } ?? []
        allLabels += spokenLabels
        allLabels += areas.filter { $0.words.matches(text) }.map(\.label)
        var seen = Set<String>()
        return YapVoiceIssueDraft(
            title: YapBridgeText.capped(YapBridgeText.capitalized(title), at: titleLimit),
            summary: YapBridgeText.capped(summary, at: summaryLimit),
            stepsToReproduce: Array(steps.prefix(stepLimit)),
            labels: allLabels.filter { seen.insert($0).inserted }
        )
    }

    private static func steps(in sentence: String) -> [String] {
        stepBreak.replacing(in: sentence, with: "\n").split(separator: "\n").compactMap { piece in
            let trimmed = piece.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:!")))
            let step = stepNumber.replacing(in: trimmed, with: "").trimmingCharacters(in: .whitespaces)
            guard step.contains(where: { $0.isLetter }) else { return nil }
            return YapBridgeText.capped(YapBridgeText.capitalized(step), at: 300)
        }
    }

    private static let labelBreak = YapBridgePattern(#"\s*(?:,\s*(?:and\s+)?|\s+and\s+)\s*"#)

    private static func labels(in list: String) -> [String] {
        labelBreak.replacing(in: list, with: "\n").split(separator: "\n").prefix(10).compactMap { label in
            YapBridgeText.line(String(label).lowercased(), limit: 50)
        }
    }

    private static let soundsBroken = YapBridgePattern(
        #"\b(?:bug|broken|crash(?:es|ed|ing)?|doesn't work|not working|fails?|wrong|glitch(?:es)?)\b"#
    )

    private static func kindLabel(_ kind: String?, text: String) -> String? {
        switch kind {
        case "bug", "bug report", "defect": return "bug"
        case "feature", "feature request", "improvement", "story": return "enhancement"
        case "task": return "task"
        default: return soundsBroken.matches(text) ? "bug" : nil
        }
    }
}
