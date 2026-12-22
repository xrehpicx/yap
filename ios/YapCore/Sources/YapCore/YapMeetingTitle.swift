import Foundation

// What a meeting recorded on this iPhone is called.
//
// It starts as "Meeting · 6:35 AM". Once its last words are in it is named after what was said:
// by a paired Mac, by Apple Intelligence on this iPhone, or, when neither is to be had, from the
// words themselves (`extractive(from:)`). A title somebody typed is never replaced: only one
// that `isPlaceholder` says is Yap's own.
//
// The rules for a model's answer follow Yap for Mac's `MeetingTitleGenerator`
// (`native/Sources/yap-helper/Meeting/MeetingTitleGenerator.swift`). Keep the prompt in step.

/// What named a meeting, for the diagnostic log.
public enum YapMeetingTitleSource: String, Sendable {
    case mac
    case onDevice = "on_device"
    case extractive
}

/// Who gave a meeting its title.
public enum YapMeetingTitleOrigin: String, Codable, Sendable {
    /// Somebody typed it. Yap never changes it, whatever it says.
    case user
    /// Yap made it from what was said.
    case generated
}

/// The title a meeting had when Yap began to work out another one for it.
public struct YapMeetingTitleVersion: Equatable, Sendable {
    fileprivate var title: String
    fileprivate var origin: YapMeetingTitleOrigin?
    fileprivate var revision: Int
}

public extension YapMeetingSession {
    var titleVersion: YapMeetingTitleVersion {
        YapMeetingTitleVersion(title: title, origin: titleOrigin, revision: titleRevision)
    }
}

public extension [YapMeetingSession] {
    /// With Privacy Lock on, a title made from what was said is hidden like the rest of it:
    /// the meeting goes by when it was. A title somebody typed stays.
    func hidingGeneratedTitles(_ isLocked: Bool) -> [YapMeetingSession] {
        guard isLocked else { return self }
        return map { session in
            guard session.titleOrigin == .generated else { return session }
            var session = session
            session.title = YapMeetingTitle.placeholder(for: session.startedAt)
            return session
        }
    }
}

public enum YapMeetingTitle {
    // MARK: - The Placeholder

    private static let placeholderPrefix = "Meeting ·"

    /// "Meeting · 6:35 AM": what a meeting is called until it has a title.
    public static func placeholder(for startedAt: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        "\(placeholderPrefix) \(timeFormatter(locale, timeZone).string(from: startedAt))"
    }

    /// Whether `title` is still the one Yap gave the meeting: empty, "Meeting", or
    /// "Meeting ·" and a time of day. "Meeting · Budget" is somebody's own, and so is
    /// "Meeting · 3:00 Sync".
    ///
    /// The time is recognized by its shape and not only by comparing it with when the meeting
    /// started: the iPhone may have been in another time zone, or set to 24-hour time, then.
    public static func isPlaceholder(_ title: String, locale: Locale = .current) -> Bool {
        // iOS writes "6:35 AM" with a narrow no-break space.
        let name = oneLine(title)
        guard !name.isEmpty, name.caseInsensitiveCompare("Meeting") != .orderedSame else { return true }
        guard name.hasPrefix(placeholderPrefix) else { return false }
        let rest = name.dropFirst(placeholderPrefix.count).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return true }
        guard let time = rest.range(of: #"\d{1,2}[:.٫]\d{2}"#, options: .regularExpression) else { return false }
        let around = [String(rest[..<time.lowerBound]), String(rest[time.upperBound...])]
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        guard around.count <= 1 else { return false }
        guard let marker = around.first else { return true }
        if dayPeriods.contains(marker) { return true }
        // Some languages have a word for every part of the day: "रात 1:00". Then it has to be
        // that minute of some hour, exactly as this iPhone writes it.
        let minute = rest[time].suffix(2).compactMap(\.wholeNumberValue).reduce(0) { $0 * 10 + $1 }
        guard minute < 60, let utc = TimeZone(secondsFromGMT: 0) else { return false }
        let formatter = timeFormatter(locale, utc)
        return (0..<24).contains { hour in
            oneLine(formatter.string(from: Date(timeIntervalSince1970: Double(hour * 3_600 + minute * 60)))) == rest
        }
    }

    /// Before and after noon as iOS writes them in the languages it puts them in the time.
    private static let dayPeriods: Set<String> = [
        "am", "pm", "a.m.", "p.m.", "a. m.", "p. m.", "上午", "下午", "凌晨", "清晨", "早上", "中午", "晚上",
        "午前", "午後", "오전", "오후", "ص", "م",
    ]

    private static func timeFormatter(_ locale: Locale, _ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.timeStyle = .short
        return formatter
    }

    /// Whether Yap may give `meeting` a title.
    ///
    /// - Parameter isAsked: somebody asked for one. Then a meeting they themselves called
    ///   "Meeting" gets one too.
    public static func awaitsTitle(_ meeting: YapMeetingSession, isAsked: Bool = false) -> Bool {
        (isAsked || meeting.titleOrigin != .user) && isPlaceholder(meeting.title)
    }

    // MARK: - Cleaning a Title

    public static let maximumWords = 7
    private static let maximumCharacters = 72

    private static let genericTitles: Set<String> = [
        "meeting", "meeting notes", "meeting summary", "meeting transcript", "meeting recap", "meeting discussion",
        "meeting title", "team meeting", "team discussion", "general discussion", "general meeting", "group discussion",
        "call summary", "call notes", "phone call", "transcript", "audio transcript", "transcript summary", "summary",
        "notes", "discussion", "conversation", "conversation summary", "casual conversation", "brief conversation",
        "recording", "voice recording", "untitled", "untitled meeting", "new meeting", "no title",
    ]

    private static let refusals = [
        "i cannot", "i can't", "i'm sorry", "here is", "here's", "as an ai", "please provide", "sure,", "certainly",
        "no transcript", "not enough", "unable to",
    ]

    /// A model's answer as a title of two to seven words, or `nil` when it is empty, generic,
    /// or not a title at all.
    public static func sanitized(_ raw: String) -> String? {
        guard let line = raw.split(whereSeparator: \.isNewline).map({ oneLine(String($0)) }).first(where: { !$0.isEmpty }) else {
            return nil
        }
        var title = trimmed(withoutMarkup(line))
        for prefix in ["meeting title:", "title:", "subject:", "topic:", "summary:"] where title.lowercased().hasPrefix(prefix) {
            title = trimmed(String(title.dropFirst(prefix.count)))
            break
        }

        var words = title.split(separator: " ")
        // A little too long is cut. More than that is a sentence, and not a title.
        let hasNoSpaces = isUnspaced(title)
        guard hasNoSpaces || (2...10).contains(words.count) else { return nil }
        if words.count > maximumWords {
            words = Array(words.prefix(maximumWords))
            while let last = words.last, danglers.contains(last.lowercased()) { words.removeLast() }
            title = trimmed(words.joined(separator: " "))
        }
        guard hasNoSpaces ? (3...24).contains(title.count) : words.count >= 2,
              title.count <= maximumCharacters, title.contains(where: \.isLetter) else { return nil }
        let lowered = title.lowercased().replacingOccurrences(of: "’", with: "'")
        guard !genericTitles.contains(lowered), !isPlaceholder(title) else { return nil }
        // "Meeting — Dec 7, 7:01 AM", as a Mac calls one.
        guard lowered.range(of: #"^(meeting|ambient|conversation) [—–-] .*\d"#, options: .regularExpression) == nil else { return nil }
        guard !refusals.contains(where: lowered.contains) else { return nil }
        return title
    }

    // MARK: - Characters and Markdown (the same in Yap for iPhone and Yap for Mac)

    // `YapMeetingTitle` on iPhone and `MeetingTitleGenerator` on the Mac both have this part,
    // word for word, up to its end mark. A test on each side compares the two.

    /// One line, with every kind of space as one plain space. Control characters and those
    /// that cannot be seen (zero-width ones, and marks that change the direction of the text)
    /// count as spaces.
    private static func oneLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        })).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `line` without quotation marks and Markdown, wherever in it they are: a link becomes its
    /// label. An apostrophe stays ("Don't", "O'Brien's", "Users' Feedback"), and so does what
    /// only looks like Markdown ("user_id", "Issue #42", "C#").
    private static func withoutMarkup(_ line: String) -> String {
        var text = line
        for (pattern, replacement) in marks {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        // No title is longer, and what is left to do takes more time on a long line.
        text = String(withoutLinks(text).prefix(500))
        for (pattern, replacement) in pairedMarks {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return oneLine(text)
    }

    private static let marks: [(pattern: String, replacement: String)] = [
        // A backslash is no part of a title. One that stood between two words leaves a space.
        (#"(?<=[\p{L}\p{N}])\\+(?=[\p{L}\p{N}])"#, " "),
        (#"["“”„‟«»＂`*\\]|~~|__"#, ""),
    ]

    private static let pairedMarks: [(pattern: String, replacement: String)] = [
        // _emphasis_, and not the "_" in a name.
        (#"(?<![\p{L}\p{N}_])_([^_]+)_(?![\p{L}\p{N}_])"#, "$1"),
        // 'Quoted', and not the apostrophes of "Rock 'n' Roll" or "the '90s".
        (#"(?<![\p{L}\p{N}'‘’])['‘]+(?!n['’]|\d0s)((?:[^'‘’]|(?<=\p{L})['’](?=\p{L}))+)['’]+(?![\p{L}\p{N}'’])"#, "$1"),
        // The "##" that may close a heading.
        (#"\s#+\s*$"#, ""),
    ]

    /// `[label](url)` and `![label](url)` as their label, however deep the brackets in the
    /// label and the parentheses in the address go. An address that was cut off before its ")"
    /// goes up to the end. Brackets that are no link stay.
    ///
    /// Every character is looked at twice at most, whatever a model wrote.
    private static func withoutLinks(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var closing: [Int: Int] = [:]
        var parentheses: [Int] = []
        for (index, scalar) in scalars.enumerated() {
            if scalar == "(" {
                parentheses.append(index)
            } else if scalar == ")", let start = parentheses.popLast() {
                closing[start] = index
            }
        }

        // What is taken out again becomes nil, so that nothing has to move up.
        var kept: [Unicode.Scalar?] = []
        var brackets: [Int] = []
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "[" {
                brackets.append(kept.count)
            } else if scalar == "]", let start = brackets.popLast(), index + 1 < scalars.count, scalars[index + 1] == "(" {
                kept[start] = nil
                if start > 0, kept[start - 1] == "!" { kept[start - 1] = nil }
                guard let end = closing[index + 1] else { break }
                index = end + 1
                continue
            }
            kept.append(scalar)
            index += 1
        }
        return String(String.UnicodeScalarView(kept.compactMap { $0 }))
    }

    /// Without what is left of headings, lists, quotes and sentences at either end.
    private static func trimmed(_ text: String) -> String {
        var text = Substring(text)
        while let first = text.first, "#*-–—•>_\"'“”‘’` ".contains(first) { text.removeFirst() }
        while let last = text.last, "*_\"'“”‘’`.,:;!? ".contains(last) { text.removeLast() }
        return String(text)
    }

    // MARK: End of what is the same

    /// Written without spaces between words, as Chinese, Japanese and Thai are.
    private static func isUnspaced(_ text: some StringProtocol) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0E00...0x0E7F, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF: return true
            default: return false
            }
        }
    }

    private static let danglers: Set<String> = [
        "&", "+", "-", "–", "—", "a", "an", "and", "at", "by", "for", "from", "in", "of", "on", "or", "the", "to", "vs", "with",
    ]

    // MARK: - Whether There Is Anything to Name

    /// The fewest different words, "um" and "okay" not counted, a meeting is named for. A few
    /// seconds of talking has them; a recording started by accident does not.
    public static let minimumWords = 4

    public static func hasEnoughToName(_ turns: [YapTranscriptTurn]) -> Bool {
        var words = Set<String>()
        var content = Set<String>()
        for clause in turns.lazy.flatMap({ clauses(of: $0.text) }) {
            for word in clause where !fillers.contains(word.key) {
                words.insert(word.key)
                if word.isContent { content.insert(word.key) }
            }
            if words.count >= minimumWords, content.count >= 2 { return true }
        }
        return false
    }

    // MARK: - What a Model Is Given

    /// The most of a transcript that is sent to a model, in characters: what the Mac's own
    /// titles are made from, and what fits the context of a small model.
    public static let excerptCharacters = 3_200

    /// The meeting as `Speaker: text` lines. The opening, the middle and the end of a long one,
    /// so that what it began with and what it came to are both there.
    public static func excerpt(_ turns: [YapTranscriptTurn], limit: Int = excerptCharacters) -> String {
        let lines = turns.compactMap { turn -> String? in
            let text = oneLine(turn.text)
            guard !text.isEmpty else { return nil }
            let speaker = oneLine(turn.speaker)
            return "\(speaker.isEmpty ? "Speaker" : String(speaker.prefix(40))): \(text)"
        }
        let full = lines.joined(separator: "\n")
        guard full.count > limit else { return full }

        let gap = "\n[...]\n"
        let room = max(0, limit - 2 * gap.count)
        /// Lines from `start` on, one after another, while they fit. The first is cut to fit.
        func take(_ indices: some Sequence<Int>, _ budget: Int) -> [Int: String] {
            var taken: [Int: String] = [:]
            var left = budget
            for index in indices {
                guard left > 0, taken.isEmpty || lines[index].count < left else { break }
                taken[index] = String(lines[index].prefix(left))
                left -= lines[index].count + 1
            }
            return taken
        }
        func joined(_ part: [Int: String]) -> String {
            part.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
        }
        let head = take(lines.indices, room * 55 / 100)
        let afterHead = (head.keys.max() ?? -1) + 1
        let tail = take((afterHead..<lines.count).reversed(), room * 23 / 100)
        let beforeTail = tail.keys.min() ?? lines.count
        let middle = afterHead < beforeTail ? take((afterHead + beforeTail) / 2..<beforeTail, room * 22 / 100) : [:]
        return [head, middle, tail].map(joined).filter { !$0.isEmpty }.joined(separator: gap)
    }

    /// What Apple's on-device model is asked, in the words Yap for Mac asks its own.
    public static func modelRequest(excerpt: String) -> YapDictationRewriter.Request {
        YapDictationRewriter.Request(
            system: systemPrompt,
            examples: fewShotMessages,
            prompt: "Transcript:\n\(excerpt)",
            input: excerpt,
            hints: [],
            maxTokens: 24
        )
    }

    static let systemPrompt =
        "Write a short, specific title for this meeting based on its notes and transcript. "
        + "Use 3 to 7 words in Title Case capturing the main topic, project, or decision. "
        + "Never wrap in quotes, never include dates or timestamps, never add prefixes like \"Title:\", "
        + "never end with a period, and never output generic labels like \"Meeting Summary\" or \"Team Discussion\". "
        + "Output ONLY the title."

    static let fewShotMessages: [[String: String]] = [
        [
            "role": "user",
            "content":
                "Transcript:\nSyed: I was working on some things for the desktop app and got the build working.\nYou: Nice, let's fix the crash in the bleed gate and cut a new release today.",
        ],
        ["role": "assistant", "content": "Desktop App Crash Fix & Release"],
        [
            "role": "user",
            "content":
                "Transcript:\nSpeaker 1: Let's simplify the onboarding flow so new users pick their microphone in one step.\nSpeaker 2: Agreed, we can drop the second permissions screen.",
        ],
        ["role": "assistant", "content": "Microphone Onboarding Flow Simplification"],
    ]

    /// A model's answer to a transcript, as a title to use. With little to go on, a small model
    /// answers with one of the examples it was shown; a title that shares no word at all with
    /// what was said is not about it.
    public static func accepted(_ answer: String, for turns: [YapTranscriptTurn]) -> String? {
        guard let title = sanitized(answer) else { return nil }
        let spoken = turns.flatMap { clauses(of: $0.text) }
        // A model may well name a conversation in another language in English.
        guard isEnglish(spoken) else { return title }
        func stem(_ word: Word) -> String { String(word.key.prefix(5)) }
        let said = Set(spoken.joined().lazy.filter(\.isContent).map(stem))
        return clauses(of: title).joined().contains { $0.isContent && said.contains(stem($0)) } ? title : nil
    }

    // MARK: - Without a Model

    /// A title made of the meeting's own words: the phrase that says most about it, and a
    /// second one when there is room. The same turns always give the same title. `nil` when
    /// nothing in them would make one, and for a language it does not know the small words of.
    ///
    /// A phrase is up to four words that were said next to each other with nothing like "the"
    /// or "we" between them. It counts for more the more often it, and the words in it, came up.
    public static func extractive(from turns: [YapTranscriptTurn]) -> String? {
        guard hasEnoughToName(turns) else { return nil }
        let spoken = turns.flatMap { clauses(of: $0.text) }
        guard isEnglish(spoken) else { return nil }

        // Every run of words that mean something.
        let runs = spoken.flatMap { $0.split(whereSeparator: { !$0.isContent }).map(Array.init) }
        var count: [String: Int] = [:]
        for word in runs.joined() { count[word.key, default: 0] += 1 }

        struct Phrase {
            var words: [Word]
            var position: Int
            var count = 1
            var score = 0.0
            var keys: Set<String> { Set(words.map(\.key)) }
        }
        var phrases: [Phrase] = []
        var known: [String: Int] = [:]
        var position = 0
        for run in runs {
            for start in run.indices {
                for length in 1...4 where start + length <= run.count {
                    let words = Array(run[start..<start + length])
                    guard Set(words.map(\.key)).count == length else { break }
                    let key = words.map(\.key).joined(separator: " ")
                    if let index = known[key] {
                        phrases[index].count += 1
                    } else {
                        known[key] = phrases.count
                        phrases.append(Phrase(words: words, position: position + start))
                    }
                }
            }
            position += run.count
        }
        for index in phrases.indices {
            let words = phrases[index].words
            let weight = words.reduce(0.0) { sum, word in
                sum + 1 + log2(Double(count[word.key] ?? 1)) + (word.isName ? 0.5 : 0)
            }
            phrases[index].score = weight * (1 + 0.75 * log2(Double(phrases[index].count))) * (words.count == 1 ? 0.6 : 1)
        }
        /// The highest score; of equals, the one said first.
        func best(_ fits: (Phrase) -> Bool) -> Phrase? {
            phrases.filter(fits).max { a, b in
                a.score != b.score ? a.score < b.score : (a.position, a.words.count) > (b.position, b.words.count)
            }
        }
        guard let first = best({ _ in true }) else { return nil }
        // The "&" between them is a word of the title too.
        let room = maximumWords - first.words.count - 1
        let second = best {
            $0.words.count <= room && $0.keys.isDisjoint(with: first.keys)
                && ($0.words.count > 1 || first.words.count == 1) && $0.score >= first.score / 2
        }
        let title = [first, second].compactMap { $0 }.sorted { $0.position < $1.position }
            .map { $0.words.map(\.titled).joined(separator: " ") }
            .joined(separator: " & ")
        return sanitized(title)
    }

    // MARK: - Words

    private struct Word {
        var text: String
        /// Lowercased, with no possessive or plural "s": what counts as the same word.
        var key: String
        var isContent: Bool
        /// Written with a capital where a sentence would not have one.
        var isName: Bool

        /// As in a title: "bleed" is "Bleed", and "iPhone" stays "iPhone".
        var titled: String {
            text.contains(where: \.isUppercase) ? text : text.prefix(1).uppercased() + text.dropFirst()
        }
    }

    /// The words of `text`, cut where a phrase cannot go on: at punctuation, a number, an
    /// address.
    private static func clauses(of text: String) -> [[Word]] {
        var clauses: [[Word]] = []
        var clause: [Word] = []
        var startsSentence = true
        func close() {
            if !clause.isEmpty { clauses.append(clause) }
            clause = []
        }
        let spaced = text.replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "[—–…/]", with: " , ", options: .regularExpression)
        for chunk in spaced.split(whereSeparator: \.isWhitespace) {
            if isUnspaced(chunk) {
                close()
                let run = String(chunk)
                run.enumerateSubstrings(in: run.startIndex..., options: .byWords) { found, _, _, _ in
                    if let found { clauses.append([Word(text: found, key: found, isContent: true, isName: false)]) }
                }
                continue
            }
            let core = chunk.drop { !$0.isLetter && !$0.isNumber }
            if core.startIndex != chunk.startIndex { close() }
            let end = core.lastIndex { $0.isLetter || $0.isNumber }.map(core.index(after:)) ?? core.startIndex
            let token = String(core[..<end])
            // What is left out of a title on purpose: numbers, codes, and addresses.
            if token.contains(where: \.isLetter), token.filter(\.isNumber).count <= 2, !token.contains("@"),
               !token.contains(":"), token.count <= 24 {
                clause.append(word(token, startsSentence: startsSentence))
            } else {
                close()
            }
            let trailing = core[end...]
            if !trailing.isEmpty { close() }
            startsSentence = trailing.contains { ".!?".contains($0) } || (startsSentence && token.isEmpty)
        }
        close()
        return clauses
    }

    private static func word(_ token: String, startsSentence: Bool) -> Word {
        var text = token
        var key = token.lowercased()
        if key.hasSuffix("'s") {
            text.removeLast(2)
            key.removeLast(2)
        }
        let isContent = key.count >= 2 && !key.contains("'") && !smallWords.contains(key) && !fillers.contains(key)
        if isContent, key.count > 3, key.hasSuffix("s"), !["ss", "us", "is"].contains(where: key.hasSuffix) {
            key.removeLast()
        }
        return Word(
            text: text, key: key, isContent: isContent,
            isName: !startsSentence && text.first?.isUppercase == true
        )
    }

    private static func isEnglish(_ clauses: [[Word]]) -> Bool {
        var total = 0
        var english = 0
        var other = 0
        for word in clauses.joined() {
            let key = word.text.lowercased()
            total += 1
            // Not in the Latin alphabet.
            if let first = key.unicodeScalars.first, first.value > 0x24F {
                other += 1
            } else if otherLanguages.contains(key) { other += 1 } else if smallWords.contains(key) { english += 1 }
        }
        // Half of what is said in English is small words. A few words may have none.
        return other <= english && (english * 6 >= total || total < 8)
    }

    /// Said without meaning anything.
    private static let fillers: Set<String> = [
        "ah", "aha", "alright", "bye", "eh", "er", "erm", "goodbye", "ha", "haha", "hello", "hey", "hi", "hm", "hmm", "huh",
        "mhm", "mm", "mmm", "nah", "no", "nope", "oh", "ok", "okay", "ooh", "oops", "ouch", "please", "right", "sorry", "sure",
        "thank", "thanks", "uh", "uhh", "um", "umm", "whoa", "wow", "yay", "yeah", "yep", "yes", "yo", "yup", "you",
        "damn", "fuck", "fucking", "hell", "shit",
    ]

    /// Words that hold a sentence together and say nothing about what it is about.
    private static let smallWords: Set<String> = Set("""
        a able about above across actually after again against ago all almost along already also although always am an and \
        another any anybody anyone anything anyway are around as ask asked asking at away awesome back bad basically be because \
        been before began begin being below best better between big bit both bring brought but by call called calling came can \
        cannot come comes coming cool could couple course cut day days definitely did different do does doing done dont down \
        during each easy either else end enough especially even evening ever every everybody everyone everything exactly far \
        feel feels felt few find fine first for found from front full fun further gave get gets getting give given gives giving \
        go goes going gonna good got gotta great guess guy guys had half happen happened happens hard has have having he hear \
        heard help her here hers herself him himself his honestly hope how however i id idea if ill im in instead into is it its \
        itself ive just keep keeps kept kind kinda knew know known knows last later least leave left less let lets like liked \
        likely literally little long look looked looking looks lot lots love made mainly make makes making many matter may maybe \
        me mean means meant meeting meetings mention mentioned might mine minute minutes moment month months more morning most \
        mostly move much must my myself near nearly need needed needs neither never new next nice night none nor not nothing now \
        obviously of off often old on once one ones only onto or other others otherwise our ours ourselves out over own part \
        people perfect perhaps person place point pretty probably put quick quickly quite rather really remember right said same \
        saw say saying says second see seem seems seen send sent set several shall she should show side since so some somebody \
        someone something sometimes somewhere soon sort speak start started starting stay still stop stuff such suppose \
        supposed take taken takes taking talk talked talking tell than that the their theirs them themselves then there these \
        they thing things think thinking third this those though thought three through till time times to today together told \
        tomorrow tonight too took totally tried true try trying turn two type under understand until up upon us use used using \
        usually very wait wanna want wanted wants was way ways we week weeks well went were what whatever when where whether \
        which while who whole whom whose why will with within without wont work worked working works world worry would wrong \
        year years yesterday yet your yours yourself monday tuesday wednesday thursday friday saturday sunday
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// The small words of the other languages Yap hears most, less the ones English has too.
    private static let otherLanguages: Set<String> = Set("""
        der das und ist nicht ein eine ich wir sie es mit auf für den dem wie auch aber wenn haben \
        le la les des est et que qui pas je nous vous une dans pour sur avec mais c'est ça \
        el los las es y una para con por pero como muy está esto yo hay del \
        os não é uma um com mais você isso mas em \
        il di che è per gli sono non anche questo della \
        het een niet van dat maar ook voor naar wij
        """.split(whereSeparator: \.isWhitespace).map(String.init)).subtracting(["me", "um"])

    // MARK: - Giving It

    /// Puts `title` on the meeting `id`, unless it is gone or was renamed while this title was
    /// being worked out. Then what somebody typed stays, even "Meeting", and even when they had
    /// asked for a title: they asked before they typed it.
    ///
    /// - Parameter version: the meeting's `titleVersion` when the work began.
    /// - Returns: whether `meetings` changed and has to be written to the store.
    public static func apply(
        _ title: String, to id: UUID, in meetings: inout [YapMeetingSession],
        replacing version: YapMeetingTitleVersion, isAsked: Bool = false
    ) -> Bool {
        guard let title = sanitized(title), let index = meetings.firstIndex(where: { $0.id == id }),
              meetings[index].titleVersion == version,
              awaitsTitle(meetings[index], isAsked: isAsked) else { return false }
        meetings[index].title = title
        meetings[index].titleOrigin = .generated
        return true
    }
}
