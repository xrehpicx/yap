import Foundation

// Quick Catch-Up, as both apps make it: who said what in the last few minutes.
//
// The files in this folder are the same, byte for byte, in Yap for Mac
// (`native/Sources/yap-helper/Meeting/CatchUp`) and in YapCore (`ios/YapCore/Sources/YapCore/CatchUp`),
// and a test in each says so. They are Foundation only: the keyboard and the widgets carry
// them, and must not carry a language model.

// MARK: - Engines

/// What wrote a Catch-Up.
public enum YapCatchUpEngineID: String, Codable, CaseIterable, Sendable {
    /// The model that is part of macOS and iOS, on this device.
    case appleIntelligence
    /// Yap's own local model. Mac only.
    case yapLocal
    /// Nobody: the lines are quoted as they were said.
    case extractive
}

/// Why an engine did not write a Catch-Up. Says nothing about what was said, so it can be logged
/// and sent to a paired iPhone.
public enum YapCatchUpFailure: String, Codable, CaseIterable, Error, Sendable {
    // The engine was not asked.
    case optedOut
    case unsupportedOS
    case deviceNotEligible
    case notEnabled
    case modelNotReady
    case unsupportedLanguage
    /// Something was locked, or was locked or forgotten while the model was thinking.
    case privacyClosed
    case engineUnavailable
    case engineCold
    /// Too little was said to sum up.
    case thinInput
    // It was asked, and its answer is not used.
    case guardrail
    case refusal
    case rateLimited
    case timeout
    case contextExceeded
    case invalidOutput
    case cancelled
    case failed

    /// Asked again a moment later it might well answer, so what stands in for it is not kept. The
    /// others are its answer to these very words, and would be the same again.
    public var isTransient: Bool {
        switch self {
        case .thinInput, .guardrail, .refusal, .contextExceeded, .invalidOutput: return false
        default: return true
        }
    }

    /// Why Apple Intelligence did not write this one, for whoever taps the badge. Nil when there
    /// is nothing to explain.
    public var explanation: String? {
        switch self {
        case .optedOut: return "Apple Intelligence is switched off for Catch-Up in Yap’s Settings."
        case .unsupportedOS: return "Apple Intelligence needs a newer system version."
        case .deviceNotEligible: return "This device doesn’t support Apple Intelligence."
        case .notEnabled: return "Apple Intelligence is turned off in System Settings."
        case .modelNotReady: return "Apple Intelligence is still downloading."
        case .unsupportedLanguage: return "Apple Intelligence doesn’t support the language that was spoken."
        case .privacyClosed: return "Apple Intelligence is not used while Privacy Mute, a lock or the Vault is on."
        case .thinInput: return "Not enough was said to sum up, so this is what was said."
        case .guardrail, .refusal: return "Apple Intelligence declined to sum this up."
        case .rateLimited: return "Apple Intelligence is busy right now."
        case .timeout: return "Apple Intelligence took too long."
        case .contextExceeded: return "Too much was said for Apple Intelligence to read at once."
        case .invalidOutput: return "The summary didn’t match what was said, so it wasn’t used."
        case .engineUnavailable, .engineCold, .failed: return "Apple Intelligence couldn’t answer."
        case .cancelled: return nil
        }
    }

    /// Told apart by name: the SDKs Yap is built with spell these errors differently. The
    /// description may quote the text, so it is looked at here and goes no further.
    public static func classify(_ description: String) -> YapCatchUpFailure {
        let name = description.lowercased()
        let names: [(YapCatchUpFailure, [String])] = [
            (.contextExceeded, ["exceededcontextwindowsize", "contextsizeexceeded"]),
            (.guardrail, ["guardrailviolation"]),
            (.rateLimited, ["ratelimited", "concurrentrequests"]),
            (.unsupportedLanguage, ["unsupportedlanguageorlocale"]),
            (.modelNotReady, ["assetsunavailable"]),
            (.invalidOutput, ["decodingfailure"]),
            (.refusal, ["refusal"]),
        ]
        for (failure, parts) in names where parts.contains(where: name.contains) { return failure }
        return .failed
    }
}

// MARK: - Speakers

/// Who said a line, from the microphone to the screen. Never a bare string, so that a channel is
/// never taken for a person.
public struct YapCatchUpSpeaker: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// The person reading the Catch-Up.
        case you
        /// Somebody with a name: from People & Voices, or given by hand.
        case named
        /// Told apart from the others, and nobody has said who it is: "Speaker 2".
        case numbered
        case unidentified
    }

    public static let youName = "You"
    /// What a voice nobody has been matched to is called. Never the name of a channel.
    public static let unidentifiedName = "Unidentified speaker"
    public static let you = YapCatchUpSpeaker(id: "you", name: youName, kind: .you)

    /// The same for one voice throughout a Catch-Up.
    public var id: String
    public var name: String
    public var kind: Kind
    /// Heard through the computer's sound, not in the room.
    public var isFarEnd: Bool
    /// The voice is probably theirs, and that is all that is known.
    public var isTentative: Bool

    public init(id: String, name: String, kind: Kind, isFarEnd: Bool = false, isTentative: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isFarEnd = isFarEnd
        self.isTentative = isTentative
    }

    /// "Raj ?" for a guess.
    public var displayName: String { isTentative ? "\(name) ?" : name }

    public static func unidentified(id: String = "unidentified", isFarEnd: Bool = false) -> YapCatchUpSpeaker {
        YapCatchUpSpeaker(id: id, name: unidentifiedName, kind: .unidentified, isFarEnd: isFarEnd)
    }

    /// Who a transcript's label means. "Live", "Room", "Other", "Remote" and the like are where a
    /// voice came from and not whose it is.
    public static func resolving(label: String, id: String? = nil, isYou: Bool = false, isFarEnd: Bool = false) -> YapCatchUpSpeaker {
        let name = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if name.hasSuffix(" ?") {
            var guess = resolving(label: String(name.dropLast(2)), id: id, isYou: isYou, isFarEnd: isFarEnd)
            guess.isTentative = guess.kind == .named
            return guess
        }
        let key = name.lowercased()
        if isYou || key == "you" || key == "me" { return you }
        let place = YapCatchUpText.replacing(#"\s*\((?:live|far end|call)\)$"#, in: key)
        let places: Set<String> = [
            "", "live", "room", "other", "others", "remote", "unknown", "unknown speaker", "speaker", "person", "guest", "participant",
            "system", "mic", "microphone", "unidentified", unidentifiedName.lowercased(),
        ]
        if places.contains(place) {
            return unidentified(id: id.map { "unidentified:\($0)" } ?? (isFarEnd ? "unidentified:far" : "unidentified"), isFarEnd: isFarEnd)
        }
        if YapCatchUpText.contains(#"^(?:sys|mic|guest|speaker)_[0-9a-z-]+$"#, in: key) {
            return unidentified(id: "unidentified:\(id ?? key)", isFarEnd: isFarEnd)
        }
        if YapCatchUpText.contains(#"^(?:speaker|person|guest|participant|remote|unknown)[\s_-]*\d+$"#, in: key) {
            let number = String(key.reversed().prefix { $0.isNumber }.reversed())
            return YapCatchUpSpeaker(id: id ?? "speaker-\(number)", name: "Speaker \(number)", kind: .numbered, isFarEnd: isFarEnd)
        }
        return YapCatchUpSpeaker(id: "name:\(key)", name: String(name.prefix(60)), kind: .named, isFarEnd: isFarEnd)
    }

    /// What the model is shown: that a voice came through a call is worth knowing when nobody
    /// knows whose it is.
    var promptName: String { kind == .unidentified && isFarEnd ? "\(name) (on the call)" : name }
}

/// One thing that was said.
public struct YapCatchUpTurn: Identifiable, Hashable, Sendable {
    /// What the app already marked a turn as.
    public enum Hint: String, Hashable, Sendable { case decision, action, question, focus }

    public var id: String
    public var speaker: YapCatchUpSpeaker
    public var text: String
    public var at: Date
    public var end: Date
    public var hints: Set<Hint>

    public init(id: String, speaker: YapCatchUpSpeaker, text: String, at: Date, end: Date? = nil, hints: Set<Hint> = []) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.at = at
        self.end = max(at, end ?? at)
        self.hints = hints
    }
}

// MARK: - The card

/// One line of a Catch-Up, with the turn it comes from.
public struct YapCatchUpItem: Codable, Hashable, Identifiable, Sendable {
    public var text: String
    public var speaker: YapCatchUpSpeaker
    /// The turn it is about, to jump to.
    public var turnID: String
    /// When that was said, in seconds since 1970.
    public var at: Double
    /// What was said, word for word, cut short.
    public var quote: String
    /// `text` is what was said and nobody's summary of it.
    public var isVerbatim: Bool

    public var id: String { "\(turnID)|\(text)" }
    public var date: Date { Date(timeIntervalSince1970: at) }

    public init(text: String, speaker: YapCatchUpSpeaker, turnID: String, at: Double, quote: String, isVerbatim: Bool) {
        self.text = text
        self.speaker = speaker
        self.turnID = turnID
        self.at = at
        self.quote = quote
        self.isVerbatim = isVerbatim
    }

    /// The text goes on from the name: "wants to launch on Friday".
    public var continuesName: Bool { !isVerbatim && text.first?.isLowercase == true }

    /// "Priya wants to launch on Friday", or "Priya: Let’s launch on Friday".
    public var line: String { "\(speaker.displayName)\(continuesName ? "" : ":") \(text)" }

    /// "4m ago", "just now".
    public func agoLabel(now: Date) -> String {
        let minutes = Int((now.timeIntervalSince1970 - at) / 60)
        return minutes < 1 ? "just now" : "\(minutes)m ago"
    }
}

public struct YapCatchUpCard: Codable, Equatable, Sendable {
    public enum Section: String, Codable, CaseIterable, Sendable {
        /// In the order they are read. What is said twice stays where it is first.
        case forYou, decisions, openThreads, positions

        public var title: String {
            switch self {
            case .forYou: return "For You"
            case .positions: return "Who Said What"
            case .decisions: return "Decisions"
            case .openThreads: return "Open Threads"
            }
        }

        public var symbolName: String {
            switch self {
            case .forYou: return "person.fill.questionmark"
            case .positions: return "text.bubble"
            case .decisions: return "checkmark.seal"
            case .openThreads: return "arrow.triangle.branch"
            }
        }

        /// The most a card holds of one kind.
        var limit: Int { self == .positions ? 4 : 3 }
    }

    /// What just happened, in a sentence or two. Empty when nobody wrote one.
    public var gist: String
    /// Asked of the reader, by somebody else.
    public var forYou: [YapCatchUpItem]
    public var positions: [YapCatchUpItem]
    public var decisions: [YapCatchUpItem]
    public var openThreads: [YapCatchUpItem]
    /// Next to nothing was said: `positions` holds all of it, word for word, and nothing was summed up.
    public var isThin: Bool

    public init(
        gist: String = "", forYou: [YapCatchUpItem] = [], positions: [YapCatchUpItem] = [], decisions: [YapCatchUpItem] = [],
        openThreads: [YapCatchUpItem] = [], isThin: Bool = false
    ) {
        self.gist = gist
        self.forYou = forYou
        self.positions = positions
        self.decisions = decisions
        self.openThreads = openThreads
        self.isThin = isThin
    }

    public subscript(section: Section) -> [YapCatchUpItem] {
        get {
            switch section {
            case .forYou: return forYou
            case .positions: return positions
            case .decisions: return decisions
            case .openThreads: return openThreads
            }
        }
        set {
            switch section {
            case .forYou: forYou = newValue
            case .positions: positions = newValue
            case .decisions: decisions = newValue
            case .openThreads: openThreads = newValue
            }
        }
    }

    /// The sections that hold something, in the order they are read.
    public var sections: [(section: Section, items: [YapCatchUpItem])] {
        Section.allCases.map { ($0, self[$0]) }.filter { !$0.1.isEmpty }
    }

    public var items: [YapCatchUpItem] { sections.flatMap(\.items) }
    public var isEmpty: Bool { gist.isEmpty && items.isEmpty }

    /// The card as plain lines, for everything that shows a few bullets: the widgets, the Live
    /// Activity, and an iPhone from before there were cards. Quotes stay in the order they were
    /// said; a summary starts with what happened and what was asked of the reader.
    ///
    /// - Parameter tagged: "Decision (Maya): …", as `YapWidgetBulletTag` reads it.
    public func bullets(limit: Int, tagged: Bool = false) -> [String] {
        var entries = sections.flatMap { section, items in items.map { (section: section, item: $0) } }
        if gist.isEmpty, entries.allSatisfy(\.item.isVerbatim) { entries.sort { $0.item.at < $1.item.at } }
        let lines = entries.map { section, item -> String in
            guard tagged, !isThin else { return item.line }
            let isQuestion = item.text.hasSuffix("?")
            switch section {
            case .decisions: return "Decision (\(item.speaker.displayName)): \(item.text)"
            case .forYou, .openThreads: return "\(isQuestion ? "Open Q" : "Action") (\(item.speaker.displayName)): \(item.text)"
            case .positions: return item.line
            }
        }
        return Array(((gist.isEmpty ? [] : [gist]) + lines).prefix(max(0, limit)))
    }

    /// What Read Aloud says: what was asked of the reader, then what happened.
    public var spokenText: String {
        var parts = forYou.map(\.line)
        if !gist.isEmpty { parts.append(gist) }
        if parts.isEmpty { parts = bullets(limit: 4) }
        return parts.map(YapCatchUpText.sentence).joined(separator: " ")
    }

    /// The card to paste somewhere.
    public func markdown(header: String) -> String {
        var lines = [header]
        if !gist.isEmpty { lines += ["", gist] }
        if isThin { lines += ["", "Not much was said."] }
        for (section, items) in sections {
            lines += ["", "**\(isThin ? "What was said" : section.title)**"]
            lines += items.map { "- \($0.line)" }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Reading

/// One of a list, or nil when it could not be read.
struct YapCatchUpLossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

extension YapCatchUpCard {
    private enum CodingKeys: String, CodingKey { case gist, forYou, positions, decisions, openThreads, isThin }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func items(_ key: CodingKeys) -> [YapCatchUpItem] {
            ((try? c.decode([YapCatchUpLossy<YapCatchUpItem>].self, forKey: key)) ?? []).compactMap(\.value)
        }
        self.init(
            gist: (try? c.decode(String.self, forKey: .gist)) ?? "", forYou: items(.forYou), positions: items(.positions),
            decisions: items(.decisions), openThreads: items(.openThreads), isThin: (try? c.decode(Bool.self, forKey: .isThin)) ?? false)
    }
}

extension YapCatchUpSpeaker {
    private enum CodingKeys: String, CodingKey { case id, name, kind, isFarEnd, isTentative }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name)
        let isFarEnd = (try? c.decode(Bool.self, forKey: .isFarEnd)) ?? false
        guard let kind = try? c.decode(Kind.self, forKey: .kind) else {
            self = .resolving(label: name, isFarEnd: isFarEnd)
            return
        }
        self.init(id: (try? c.decode(String.self, forKey: .id)) ?? name.lowercased(), name: name, kind: kind, isFarEnd: isFarEnd,
            isTentative: (try? c.decode(Bool.self, forKey: .isTentative)) ?? false)
    }
}

// MARK: - Text

enum YapCatchUpText {
    private final class Patterns: @unchecked Sendable {
        private let lock = NSLock()
        private var compiled: [String: NSRegularExpression] = [:]

        func regex(_ pattern: String) -> NSRegularExpression? {
            lock.lock()
            defer { lock.unlock() }
            if let known = compiled[pattern] { return known }
            let made = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            compiled[pattern] = made
            return made
        }
    }

    private static let patterns = Patterns()

    static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = patterns.regex(pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    static func contains(_ pattern: String, in text: String) -> Bool {
        patterns.regex(pattern)?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func replacing(_ pattern: String, in text: String, with replacement: String = "") -> String {
        patterns.regex(pattern)?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement) ?? text
    }

    /// One line, with nothing invisible and nothing that passes for the structure of a prompt: a
    /// transcript is what somebody said, and may have been said to be obeyed.
    static func clean(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: scalars.append(" ")
            case .format: if scalar.value == 0x200C || scalar.value == 0x200D { scalars.append(scalar) }
            case .privateUse, .surrogate, .unassigned: continue
            default: scalars.append(scalar)
            }
        }
        var text = String(scalars)
        for pattern in [#"<\|[^|<>]{0,64}\|>"#, #"</?\s*(?:system|assistant|user|transcript|instructions?|notes)\s*>"#, #"\[/?\s*INST\s*\]"#, "`{3,}", "\"{3,}"] {
            text = replacing(pattern, in: text, with: " ")
        }
        text = replacing(#"(?<![\p{L}\p{N}])(system|assistant|developer)\s*:"#, in: text, with: "$1 ")
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func clipped(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(max(1, limit - 1))
        let end = cut.lastIndex(of: " ").flatMap { cut.distance(from: cut.startIndex, to: $0) >= limit / 2 ? $0 : nil } ?? cut.endIndex
        return cut[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " ,;:—-")) + "…"
    }

    static func sentence(_ text: String) -> String {
        guard let last = text.last else { return text }
        return ".!?…。？！".contains(last) ? text : text + "."
    }

    /// Lowercased words. A script written without spaces gives one for each character, so a count
    /// or an overlap means the same in Japanese as in English.
    static func words(_ text: String) -> [String] {
        matches(#"[\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}]|[\p{L}\p{M}\p{N}'’]+"#, in: text).compactMap {
            let word = $0.replacingOccurrences(of: "’", with: "'").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            return word.isEmpty ? nil : word
        }
    }

    private static let stopwords: Set<String> = Set("""
        a an the and or but so to of in on at for with from by about as is are was were be been am it its it's this that these those \
        i i'm i'll me my you your we we'll our us he him his she her they them their just very really also then there do does did \
        have has had will would could should can may might if please thanks thank not no
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// The beginnings of the words that say something, so "meetings" is "meeting" too.
    static func content(_ text: String) -> Set<String> {
        Set(words(text).filter { !stopwords.contains($0) }.map { String($0.prefix(5)) })
    }

    private static let numberWords: [String: String] = [
        "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "eleven": "11", "twelve": "12", "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
    ]

    /// Every number in the text, so "two" and "2" are the same one. "One" is as often as not none.
    static func numbers(_ text: String) -> Set<String> {
        let digits = matches(#"\d+(?:[.,:]\d+)*"#, in: text).map { $0.replacingOccurrences(of: ",", with: "") }
        return Set(digits + words(text).compactMap { numberWords[$0] })
    }

    static func isNegated(_ text: String) -> Bool {
        contains(#"\b(?:no|not|never|none|nothing|nobody|without|cannot|unable)\b|n['’]t\b"#, in: text)
    }

    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }

    private static let fillers: Set<String> = [
        "yeah", "yes", "yep", "yup", "no", "nope", "ok", "okay", "right", "sure", "uh", "um", "uh huh", "mm hmm", "mhm", "hmm", "cool",
        "got it", "sounds good", "thank you", "thanks", "hello", "hey", "hi", "exactly", "totally",
    ]

    static func isFiller(_ text: String) -> Bool {
        fillers.contains(words(text.replacingOccurrences(of: "-", with: " ")).joined(separator: " "))
    }
}
