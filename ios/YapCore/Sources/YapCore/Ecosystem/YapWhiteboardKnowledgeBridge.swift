import Foundation

// A whiteboard photographed in a meeting is worth more than a picture of it: its lines
// belong in the meeting's timeline, and in the keyboard's Heard, next to what was said.
// This takes the text the app read off the photo (`YapVision`) and decides which lines are
// worth keeping, what they can be found by, and what must not be kept at all.

/// Text read off one photo.
public struct YapWhiteboardCapture: Equatable, Sendable {
    /// The photo's own id (`YapVisualMoment.id`), so a photo read twice gives the same facts.
    public var id: UUID
    public var ocrText: String
    public var capturedAt: Date
    public var kind: YapVisualMomentKind
    /// `nil` for a photo taken during Ambient Listening.
    public var meetingID: UUID?
    public var meetingStartedAt: Date?

    public init(
        id: UUID,
        ocrText: String,
        capturedAt: Date,
        kind: YapVisualMomentKind = .whiteboard,
        meetingID: UUID? = nil,
        meetingStartedAt: Date? = nil
    ) {
        self.id = id
        self.ocrText = ocrText
        self.capturedAt = capturedAt
        self.kind = kind
        self.meetingID = meetingID
        self.meetingStartedAt = meetingStartedAt
    }
}

/// One line off a whiteboard, and what it can be found by.
public struct YapWhiteboardFact: Codable, Equatable, Sendable {
    public var text: String
    /// Dates, numbers and acronyms first, then the words that carry the line.
    public var keywords: [String]
    public var capturedAt: Date
    /// "Whiteboard · 2:15 PM".
    public var sourceLabel: String

    public init(text: String, keywords: [String], capturedAt: Date, sourceLabel: String) {
        self.text = text
        self.keywords = keywords
        self.capturedAt = capturedAt
        self.sourceLabel = sourceLabel
    }
}

/// What a photo adds to its meeting's timeline.
public struct YapWhiteboardTimelineSnippet: Identifiable, Codable, Equatable, Sendable {
    /// The photo's id.
    public var id: UUID
    public var meetingID: UUID?
    public var capturedAt: Date
    /// Seconds into the meeting. `nil` outside one.
    public var offsetSeconds: Double?
    public var sourceLabel: String
    /// "Launch plan · Ship Friday · QA sign-off".
    public var preview: String
    public var facts: [YapWhiteboardFact]
}

/// One line for the keyboard's Heard.
public struct YapWhiteboardHeardEntry: Identifiable, Codable, Equatable, Sendable {
    /// The same for the same line of the same photo: writing it again replaces it.
    public var id: String
    public var captureID: UUID
    public var text: String
    public var keywords: [String]
    public var capturedAt: Date
    public var sourceLabel: String

    /// Whether every word of `query` begins a word of the line, or one of its keywords.
    public func matches(_ query: String) -> Bool {
        func words(_ text: String) -> [String] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let wanted = words(query)
        let known = words(([text] + keywords).joined(separator: " "))
        return !wanted.isEmpty && wanted.allSatisfy { word in known.contains { $0.hasPrefix(word) } }
    }
}

public struct YapWhiteboardKnowledge: Equatable, Sendable {
    public var timeline: YapWhiteboardTimelineSnippet?
    public var heard: [YapWhiteboardHeardEntry]

    public static let nothing = YapWhiteboardKnowledge(timeline: nil, heard: [])
}

public enum YapWhiteboardKnowledgeBridge {
    /// Lines a photo adds to its meeting.
    public static let maxFacts = 12
    /// Lines a photo adds to Heard: the ones that say most.
    public static let maxHeardPerCapture = 6
    /// Whiteboard lines Heard keeps altogether.
    public static let maxHeardEntries = 40
    static let maxKeywords = 8
    static let maxLineLength = 120
    /// Text past this is a page, not a whiteboard.
    static let maxInputBytes = 16 * 1024
    static let maxInputLines = 400
    /// What is looked at of each list handed to `mergedHeard`. Both come newest first.
    static let maxMergedInput = 4 * maxHeardEntries

    /// Both halves at once. Nothing at all while Privacy Lock is on.
    public static func knowledge(
        from capture: YapWhiteboardCapture,
        isPrivacyLocked: Bool,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> YapWhiteboardKnowledge {
        let found = ranked(capture, isPrivacyLocked: isPrivacyLocked, locale: locale, timeZone: timeZone)
        guard !found.isEmpty else { return .nothing }
        let facts = found.map(\.fact)

        let timeline = YapWhiteboardTimelineSnippet(
            id: capture.id,
            meetingID: capture.meetingID,
            capturedAt: capture.capturedAt,
            offsetSeconds: capture.meetingID == nil ? nil : capture.meetingStartedAt.map {
                max(0, capture.capturedAt.timeIntervalSince($0))
            },
            sourceLabel: facts[0].sourceLabel,
            preview: YapEcosystemText.shortened(facts.prefix(3).map(\.text).joined(separator: " · "), limit: 160),
            facts: facts
        )
        // The strongest lines, put back in the order they were written in.
        let strongest = found.enumerated()
            .filter { $0.element.signal > 0 }
            .sorted { ($0.element.signal, $1.offset) > ($1.element.signal, $0.offset) }
            .prefix(maxHeardPerCapture)
            .sorted { $0.offset < $1.offset }
        let heard = strongest.map { _, line in
            YapWhiteboardHeardEntry(
                id: "\(capture.id.uuidString.lowercased())-\(hash(line.fact.text.lowercased()))",
                captureID: capture.id,
                text: line.fact.text,
                keywords: line.fact.keywords,
                capturedAt: capture.capturedAt,
                sourceLabel: line.fact.sourceLabel
            )
        }
        return YapWhiteboardKnowledge(timeline: timeline, heard: heard)
    }

    public static func facts(
        from capture: YapWhiteboardCapture,
        isPrivacyLocked: Bool,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> [YapWhiteboardFact] {
        ranked(capture, isPrivacyLocked: isPrivacyLocked, locale: locale, timeZone: timeZone).map(\.fact)
    }

    /// Adds a photo's lines to the ones Heard has: newest photo first, a line that is on
    /// two photos once, at most `limit` and never more than `maxHeardEntries`. With Privacy Lock on the answer is an empty list,
    /// and writing it clears what the keyboard could read.
    public static func mergedHeard(
        _ existing: [YapWhiteboardHeardEntry],
        adding new: [YapWhiteboardHeardEntry],
        isPrivacyLocked: Bool,
        limit: Int = maxHeardEntries
    ) -> [YapWhiteboardHeardEntry] {
        guard !isPrivacyLocked else { return [] }
        // Cut before they are sorted: a list that is far too long was not written by Yap.
        let new = new.prefix(maxMergedInput), existing = existing.prefix(maxMergedInput)
        // A photo that was read again replaces its earlier lines.
        let replaced = Set(new.map(\.captureID))
        let all = new + existing.filter { !replaced.contains($0.captureID) }
        var seen = Set<String>()
        return Array(
            all.enumerated()
                .sorted { ($0.element.capturedAt, $1.offset) > ($1.element.capturedAt, $0.offset) }
                .map(\.element)
                .filter { seen.insert($0.text.lowercased()).inserted }
                .prefix(min(max(0, limit), maxHeardEntries))
        )
    }

    /// "Whiteboard · 2:15 PM".
    public static func sourceLabel(
        kind: YapVisualMomentKind,
        capturedAt: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        // Since iOS 17 the space before "PM" is a narrow one.
        let time = formatter.string(from: capturedAt).replacingOccurrences(of: "\u{202F}", with: " ")
        return "\(kind.displayLabel) · \(time)"
    }

    // MARK: - Lines

    private struct Line {
        var fact: YapWhiteboardFact
        /// How much the line says: a date, a number, an acronym or an owner each count.
        var signal: Int
    }

    private static func ranked(
        _ capture: YapWhiteboardCapture, isPrivacyLocked: Bool, locale: Locale, timeZone: TimeZone
    ) -> [Line] {
        guard !isPrivacyLocked, capture.kind.readsText else { return [] }
        // Secrets go before anything else is done to the lines: cleaned up, shortened or
        // dropped for being short, a label could lose the password under it.
        let raw = YapEcosystemText.lines(of: capture.ocrText, maxBytes: maxInputBytes, maxLines: maxInputLines)
            .map(YapEcosystemText.singleLine)
            .filter { !$0.isEmpty }
        let safe = YapSensitiveText.safeLines(raw)
        let label = sourceLabel(kind: capture.kind, capturedAt: capture.capturedAt, locale: locale, timeZone: timeZone)

        return YapVisualOCRText.keyLines(safe.joined(separator: "\n"), limit: .max)
            .filter(isReadable)
            .prefix(maxFacts)
            .map { text in
                let (keywords, signal) = keywords(in: text)
                return Line(
                    fact: YapWhiteboardFact(
                        text: YapEcosystemText.shortened(text, limit: maxLineLength),
                        keywords: keywords,
                        capturedAt: capture.capturedAt,
                        sourceLabel: label
                    ),
                    signal: signal
                )
            }
    }

    /// Not a smudge or an arrow the recognizer made letters of.
    private static func isReadable(_ line: String) -> Bool {
        let solid = line.filter { !$0.isWhitespace }
        let useful = solid.filter { $0.isLetter || $0.isNumber }.count
        return useful >= 2 && useful * 2 >= solid.count
    }

    // MARK: - Keywords

    private static let month = "(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"
    private static let dates = [
        "\\b\\d{4}-\\d{2}-\\d{2}\\b",
        "\\b\(month)\\.?\\s+\\d{1,2}(?:st|nd|rd|th)?\\b(?:,?\\s+\\d{4}\\b)?|\\b\\d{1,2}(?:st|nd|rd|th)?\\s+\(month)\\b(?:\\s+\\d{4}\\b)?",
        "\\b\\d{1,2}/\\d{1,2}(?:/\\d{2,4})?\\b",
        "\\b(?:mon|tues?|wed(?:nes)?|thu(?:rs)?|fri|sat(?:ur)?|sun)(?:day)?\\b",
        "\\b(?:[QH][1-4]|FY\\s?\\d{2,4})\\b(?:\\s+(?:20)?\\d{2}\\b)?",
        "\\b\\d{1,2}(?::\\d{2})?\\s?[ap]\\.?m\\b|\\b\\d{1,2}:\\d{2}\\b",
        "\\b(?:today|tomorrow|tonight|EOD|EOW|EOM|next\\s+(?:week|month|quarter))\\b"
    ].map { YapEcosystemText.regex($0) }
    private static let numbers = YapEcosystemText.regex(
        "[$€£¥₹]\\s?\\d[\\d,.]*\\s?(?:bn|[kmb])?\\b|\\b\\d[\\d,]*(?:\\.\\d+)?(?:\\s?%|\\s?(?:ms|x|k|m|bn|gb|mb|hrs?|days?|weeks?|months?|users|people)\\b|\\b)"
    )
    private static let acronyms = YapEcosystemText.regex("\\b[A-Z][A-Z0-9&]{1,6}s?\\b", caseSensitive: true)
    private static let owner = YapEcosystemText.regex("@\\p{L}[\\p{L}'’-]+|\\b\\p{Lu}\\p{L}+(?=\\s*(?::|→|->|\\s[-–—]\\s))", caseSensitive: true)

    /// What is in a line worth finding it by, and how much of that there is.
    static func keywords(in line: String) -> (keywords: [String], signal: Int) {
        var rest = line
        var found: [String] = []
        var signal = 0
        // Each kind takes its part out of the line: the 12 of "March 12" is not a number
        // of its own.
        func take(_ regex: NSRegularExpression, worth: Int, removing: Bool = true) {
            let hits = YapEcosystemText.strings(regex, in: rest).map { $0.trimmingCharacters(in: .whitespaces) }
            guard !hits.isEmpty else { return }
            found += hits.map { $0.hasPrefix("@") ? String($0.dropFirst()) : $0 }
            signal += worth
            if removing { rest = YapEcosystemText.replace(regex, in: rest, with: " ") }
        }
        // Capitals throughout is how people write on whiteboards, not a line of acronyms.
        let isShouted = !line.contains(where: \.isLowercase) && line.split(separator: " ").count > 2
        for date in dates { take(date, worth: 3) }
        take(numbers, worth: 2)
        if !isShouted { take(acronyms, worth: 2) }
        take(owner, worth: 1, removing: false)

        let words = rest
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" && $0 != "-" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-'’")) }
            .filter { !$0.isEmpty && !stopWords.contains($0.lowercased()) && ($0.count >= 3 || !($0.first?.isASCII ?? true)) }
        if words.count >= 2 { signal += 1 }
        found += words

        var seen = Set<String>()
        return (Array(found.filter { seen.insert($0.lowercased()).inserted }.prefix(maxKeywords)), signal)
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "with", "from", "that", "this", "these", "those", "are", "was", "were", "will", "not", "but",
        "you", "your", "our", "their", "his", "her", "its", "has", "have", "had", "can", "could", "should", "would", "into",
        "onto", "per", "via", "about", "then", "than", "they", "them", "what", "when", "who", "how", "why", "all", "any",
        "out", "off", "also", "just", "get", "got", "let", "may", "be", "to", "of", "in", "on", "at", "by", "is", "it"
    ]

    /// FNV-1a. `Hasher` gives another answer every time Yap is started.
    private static func hash(_ text: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value = (value ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        return String(value, radix: 16)
    }
}
