import Foundation

// The iPhone and the Mac keep the same promises, so this file exists twice, byte for byte:
//   ios/YapCore/Sources/YapCore/PureYap/YapPromiseFilter.swift
//   native/Sources/yap-helper/PureYap/YapPromiseFilter.swift
// The two packages do not depend on each other. A test in native/ compares the copies:
// change one, copy it over the other.

/// Tells a promise from a remark.
///
/// Kept: the speaker's own promise ("I'll…", "I will…", "I'm going to…", "Let me…",
/// "I can send…") with something to do AND a named person, a date or time, or a concrete
/// thing to deliver. Everything else is left out: questions, hypotheticals, hedges, other
/// people's words, and small talk such as "I'll check it later".
public enum YapPromiseFilter {
    public struct Match: Equatable, Sendable {
        /// From "I'll" to the end of the promise, as it was said.
        public let text: String
        /// Where `text` starts in the string that was searched, in UTF-16 units.
        public let utf16Offset: Int
        /// The verb, lowercased with single spaces: `send`, `follow up`.
        public let verb: String
        public let recipient: String?
        /// The thing it is about, as it was said: `the pricing deck`.
        public let deliverable: String?
        /// The words of `deliverable` that say what it is, normalized for comparing.
        public let deliverableWords: Set<String>
        public let due: String?
    }

    /// What an action is about: who, what and when.
    struct Object: Equatable {
        var recipient: String?
        var deliverable: String?
        var words: Set<String>
        var due: String?
    }

    /// Longer than anyone promises in one breath. Also what bounds the work on a runaway turn.
    static let maxSentenceLength = 600
    static let maxTextLength = 20_000

    // MARK: Finding Promises

    /// Every promise in a turn. `knownNames` are the people in the room: their names count
    /// also when the recognizer wrote them in lowercase.
    public static func promises(in text: String, knownNames: [String] = []) -> [Match] {
        sentences(in: text).filter { !$0.isTakenBack }.flatMap { sentence in
            promises(inSentence: sentence.text, knownNames: knownNames).map { $0.moved(by: sentence.utf16Offset) }
        }
    }

    /// Every promise in one sentence that still has its question mark, if it had one.
    public static func promises(inSentence sentence: String, knownNames: [String] = []) -> [Match] {
        let ns = sentence as NSString
        // A hedge counts wherever it is: "Maybe, I'll…" and "…to Alex, maybe" promise nothing.
        guard isSpeech(sentence), !isQuestion(sentence), !matches(hedgeRegex, sentence) else { return [] }
        let leads = leadRegex.matches(in: sentence, range: NSRange(location: 0, length: ns.length))
        return leads.enumerated().compactMap { index, lead in
            let opening = ns.substring(with: lead.range(at: 1)).lowercased()
            let verb = collapsed(ns.substring(with: lead.range(at: 3))).lowercased()
            guard !isSomeoneElsesOrUnreal(before: ns.substring(to: lead.range.location)) else { return nil }
            // "I can see that" is not an offer. "I can send you the deck" is.
            if opening.hasSuffix("can"), !sendingVerbs.contains(verb) { return nil }

            let bodyStart = NSMaxRange(lead.range)
            let bodyEnd = index + 1 < leads.count ? leads[index + 1].range.location : ns.length
            let rest = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
            // Before the tail is cut: "…to Alex, but I won't" takes it back in the tail.
            guard !matches(cancelRegex, rest) else { return nil }
            let body = cutTail(rest)
            guard !isConditional(body, verb: verb) else { return nil }

            let object = object(of: verb, in: body, knownNames: knownNames)
            guard object.recipient != nil || object.due != nil || isDeliverable(object.words, verb: verb) else { return nil }
            let length = (body as NSString).length
            let whole = NSRange(location: lead.range.location, length: bodyStart + length - lead.range.location)
            return Match(
                text: ns.substring(with: whole).trimmingCharacters(in: trailingNoise),
                utf16Offset: lead.range.location,
                verb: verb,
                recipient: object.recipient,
                deliverable: object.deliverable,
                deliverableWords: object.words,
                due: object.due
            )
        }
    }

    struct Sentence: Equatable {
        let text: String
        let utf16Offset: Int
        /// The sentence after it calls it off ("… to Alex. Actually, no."), or the one before
        /// it is a doubt and nothing else ("Maybe. I'll…").
        var isTakenBack = false
    }

    /// Sentences with their closing mark. A period inside a URL or a decimal ends nothing.
    /// What has no words in it is left out.
    ///
    /// One pass, and a fixed amount of work for each unit, whatever the text is made of.
    static func sentences(in text: String) -> [Sentence] {
        let ns = text as NSString
        var units = [unichar](repeating: 0, count: min(ns.length, maxTextLength))
        ns.getCharacters(&units, range: NSRange(location: 0, length: units.count))
        var out: [Sentence] = []
        units.withUnsafeBufferPointer { units in
            /// The first and the last unit of the sentence that are not space.
            var first = -1, last = -1
            var hasWords = false
            /// After a closing mark, and the quotes and brackets behind it.
            var isClosed = false
            func end() {
                if hasWords {
                    out.append(Sentence(text: String(decoding: units[first...last], as: UTF16.self), utf16Offset: first))
                }
                first = -1
                hasWords = false
                isClosed = false
            }
            var index = 0
            while index < units.count {
                let unit = units[index]
                switch unit {
                case 0x0A:
                    end()
                case 0x09, 0x0B...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
                    if isClosed { end() }
                default:
                    if first < 0 { first = index }
                    last = index
                    switch unit {
                    case 0x2E, 0x21, 0x3F: isClosed = true // . ! ?
                    case 0x22, 0x201D, 0x2019, 0x29: break // " ” ’ )
                    default:
                        isClosed = false
                        hasWords = true
                    }
                }
                index += 1
            }
            end()
        }
        for index in out.indices.dropLast() {
            let next = out[index + 1].text
            if next.utf16.count <= maxSentenceLength, matches(takenBackRegex, next) { out[index].isTakenBack = true }
            if out[index].text.utf16.count <= 60, matches(onlyDoubtRegex, out[index].text) { out[index + 1].isTakenBack = true }
        }
        return out
    }

    /// Whether the patterns may be run on it. They go back over a run of spaces again and
    /// again, so a sentence with hundreds of them could take minutes.
    static func isSpeech(_ sentence: String) -> Bool {
        let ns = sentence as NSString
        return ns.length <= maxSentenceLength && ns.range(of: #"\s{16}"#, options: .regularExpression).location == NSNotFound
    }

    static func isQuestion(_ sentence: String) -> Bool {
        sentence.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\"'”’)")).hasSuffix("?")
    }

    /// "If you want", "maybe", "I don't think", "she was like", "I said": what follows is not
    /// a promise being made now.
    private static func isSomeoneElsesOrUnreal(before prefix: String) -> Bool {
        matches(unrealPrefixRegex, prefix) || matches(reportedPrefixRegex, prefix)
    }

    /// "…if he asks" makes it a hypothetical. "Check if…" does not: that is what is checked.
    private static func isConditional(_ body: String, verb: String) -> Bool {
        if matches(unlessRegex, body) { return true }
        guard let range = body.range(of: #"(?i)\bif\b"#, options: .regularExpression) else { return false }
        guard ["check", "confirm", "ask", "look into", "test"].contains(verb) else { return true }
        // Only the first "if" can be what is checked, and only right after who is asked.
        return words(in: String(body[..<range.lowerBound])).count > 3
    }

    private static func isDeliverable(_ found: Set<String>, verb: String) -> Bool {
        let concrete = found.subtracting(genericObjects)
        guard !concrete.isEmpty else { return false }
        // Whatever is sent to someone is a deliverable. For the other verbs it has to be a
        // known kind of thing: "fix the build", but not "check the weather".
        return sendingVerbs.contains(verb) || !concrete.isDisjoint(with: artifacts)
    }

    // MARK: Who, What and When

    static func object(of verb: String, in body: String, knownNames: [String]) -> Object {
        var rest = body
        var due: String?
        while let range = firstRange(dueRegex, in: rest) {
            if due == nil { due = collapsed(String(rest[range])) }
            rest.replaceSubrange(range, with: " , ")
        }
        var recipient: String?
        if let found = recipientRange(in: rest, knownNames: knownNames) {
            recipient = collapsed(String(rest[found.name]))
            rest.replaceSubrange(found.whole, with: " ")
        }
        let phrase = objectPhrase(in: rest, verb: verb)
        return Object(
            recipient: recipient,
            deliverable: phrase.isEmpty ? nil : phrase.joined(separator: " "),
            words: contentWords(in: phrase.joined(separator: " ")),
            due: due
        )
    }

    private static func recipientRange(
        in body: String, knownNames: [String]
    ) -> (whole: Range<String.Index>, name: Range<String.Index>)? {
        // Someone in the room, however the recognizer wrote the name, where a person goes.
        let names = knownNames
            .flatMap { name -> [String] in
                let full = collapsed(name)
                return [full, full.split(separator: " ").first.map(String.init) ?? full]
            }
            .filter { $0.count >= 2 && !["you", "speaker"].contains($0.lowercased()) }
            .sorted { $0.count > $1.count }
        for name in names.prefix(64) {
            let pattern = #"(?i)(?:^\s*|\b(?:to|with|for)\s+)("#
                + NSRegularExpression.escapedPattern(for: name) + #")(?![\p{L}'’-])"#
            if let regex = try? NSRegularExpression(pattern: pattern), let found = groups(regex, in: body) {
                return found
            }
        }
        if let found = groups(roleRegex, in: body) { return found }
        // A capitalized word where a person goes: "send Alex the deck", "the deck to Alex".
        let ns = body as NSString
        for match in nameRegex.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            guard let whole = Range(match.range, in: body), let name = Range(match.range(at: 1), in: body) else { continue }
            let first = words(in: String(body[name])).first ?? ""
            guard !notPeople.contains(first), !artifacts.contains(normalized(first)) else { continue }
            return (whole, name)
        }
        return nil
    }

    /// The words that name the thing: up to the first "to", "for", "by"… For "follow up with
    /// Pooja about the invoice" that is what comes after "about".
    private static func objectPhrase(in body: String, verb: String) -> [String] {
        var out: [String] = []
        for piece in body.split(whereSeparator: \.isWhitespace).prefix(40) {
            let raw = String(piece)
            let word = raw.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if word.isEmpty {
                if out.isEmpty { continue } else { break }
            }
            if out.isEmpty {
                if leadIns.contains(word) { continue }
                if stopWords.contains(word) { break }
                if !determiners.contains(word), vagueWords.contains(word) { continue }
            } else if stopWords.contains(word) || leadIns.contains(word) {
                break
            }
            out.append(raw.trimmingCharacters(in: trailingNoise))
            if out.count == 8 || raw.hasSuffix(",") || raw.hasSuffix(";") { break }
        }
        return contentWords(in: out.joined(separator: " ")).isEmpty ? [] : out
    }

    /// The words of a phrase that say what it is: no articles, pronouns, or "final", "new".
    static func contentWords(in phrase: String) -> Set<String> {
        Set(words(in: phrase)
            .filter { !determiners.contains($0) && !vagueWords.contains($0) && !modifiers.contains($0) }
            .map(normalized)
            .filter { $0.count >= 2 || $0.contains(where: \.isNumber) })
    }

    static func words(in text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map { word in
                let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                return bare.hasSuffix("'s") ? String(bare.dropLast(2)) : bare
            }
            .filter { !$0.isEmpty }
    }

    /// Singular, for comparing: "invoices" and "invoice" are one thing.
    static func normalized(_ word: String) -> String {
        if word.count >= 6, word.hasSuffix("ies") { return String(word.dropLast(3)) + "y" }
        if word.count >= 5, ["ches", "shes", "xes", "zes"].contains(where: word.hasSuffix) { return String(word.dropLast(2)) }
        if word.count >= 4, word.hasSuffix("s"), !["ss", "us", "is"].contains(where: word.hasSuffix) {
            return String(word.dropLast())
        }
        return word
    }

    // MARK: Words

    /// Verbs that hand something over. "I can…" is a promise only with one of these.
    static let sendingVerbs: Set<String> = [
        "send", "send over", "share", "email", "forward", "ship", "deliver", "submit", "upload", "merge", "deploy",
        "publish", "post", "return", "drop off", "hand over",
    ]
    private static let otherVerbs: Set<String> = [
        "check", "message", "ping", "text", "review", "update", "fix", "schedule", "book", "call", "follow up",
        "look into", "add", "push", "create", "prepare", "write", "draft", "reply", "confirm", "order", "pay", "buy",
        "pick up", "finish", "test", "set up", "clean up", "reach out", "get back", "tell", "ask", "remind", "show",
        "give", "bring", "meet", "introduce", "invite", "sign", "print",
    ]
    /// Things people promise to make, fix, book or pay.
    static let artifacts: Set<String> = [
        "deck", "slide", "presentation", "report", "invoice", "contract", "proposal", "agenda", "note", "doc", "document",
        "documentation", "spec", "draft", "design", "mockup", "prototype", "build", "release", "pr", "patch", "branch",
        "ticket", "issue", "bug", "test", "script", "spreadsheet", "sheet", "budget", "estimate", "quote", "receipt",
        "reimbursement", "payment", "bill", "rent", "flight", "hotel", "reservation", "appointment", "summary", "recap",
        "blueprint", "plan", "roadmap", "changelog", "website", "page", "app", "api", "database", "migration", "log",
        "dashboard", "resume", "application", "form", "paperwork", "visa", "passport", "parcel", "package",
        "prescription", "analysis", "benchmark", "dataset", "recording", "transcript", "memo", "brief", "offer",
        "newsletter", "announcement", "manuscript", "dmg", "feature",
    ]
    /// Named, but not what: "I'll send the link" says nothing without a person or a date.
    private static let genericObjects: Set<String> = [
        "link", "file", "message", "text", "email", "update", "info", "detail", "screen", "story", "thought", "opinion",
        "word", "call", "way", "idea", "feedback",
    ]
    private static let modifiers: Set<String> = [
        "final", "new", "updated", "revised", "latest", "whole", "full", "last", "other", "same", "next",
    ]
    static let determiners: Set<String> = ["the", "a", "an", "my", "our", "your", "his", "her", "their", "this", "that", "these", "those"]
    private static let vagueWords: Set<String> = [
        "it", "them", "they", "he", "she", "him", "you", "me", "us", "we", "i", "one", "ones", "something", "anything",
        "everything", "someone", "whatever", "else", "stuff", "thing", "things", "some", "any", "all", "more", "bit",
        "lot", "now", "later", "soon", "again", "too", "also", "first", "once", "there", "here", "quick", "quickly",
        "right", "away", "asap", "minute", "second", "sec", "moment", "time", "um", "uh", "er", "like", "just",
        "actually", "basically", "literally", "okay", "ok", "please", "yeah", "yep", "well", "really", "maybe",
        "probably", "what", "how", "why", "where", "which", "who", "whether", "sure", "back", "is", "are", "be", "do",
        "everyone", "everybody", "guys",
    ]
    private static let leadIns: Set<String> = ["about", "on", "into", "regarding", "over", "out", "up", "off", "of"]
    private static let stopWords: Set<String> = [
        "to", "with", "for", "by", "before", "after", "at", "in", "from", "and", "or", "so", "as", "when", "once",
        "until", "till", "because", "but", "then", "if", "while", "since", "via", "through",
    ]
    /// Capitalized after "to" or "for", and not a person.
    private static let notPeople: Set<String> = [
        "i", "github", "gitlab", "slack", "notion", "jira", "linear", "figma", "google", "drive", "dropbox", "apple",
        "testflight", "xcode", "app", "zoom", "teams", "whatsapp", "instagram", "twitter", "youtube", "amazon", "aws",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november",
        "december", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "christmas", "english",
        "production", "staging", "main", "ios", "macos", "iphone", "mac", "ipad", "yap", "the", "a", "an", "my", "our",
        "it", "you", "this", "that", "sure", "okay", "ok", "yes", "yeah", "lunch", "dinner", "ai", "qa",
    ]

    // MARK: Patterns

    private static let trailingNoise = CharacterSet(charactersIn: " \n\t.,!;:—–-")

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression {
        // The patterns are constants, and the tests run every one of them.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// Every verb a promise can have. The Mac's open loops are made with the same ones.
    static let verbs = sendingVerbs.union(otherVerbs)

    /// One of `verbs`, longest first, as a pattern without a group around it.
    static func pattern(for verbs: Set<String>) -> String {
        verbs.sorted { ($0.count, $0) > ($1.count, $1) }
            .map { $0.replacingOccurrences(of: " ", with: #"\s+"#) }
            .joined(separator: "|")
    }

    private static let leadRegex: NSRegularExpression = {
        regex(
            #"(?<![\p{L}\p{N}'’])(i['’]ll|i\s+will|i['’]m\s+(?:going\s+to|gonna)|i\s+am\s+(?:going\s+to|gonna)|let\s+me|i\s+can)\s+"#
                + #"((?:(?:just|quickly|also|definitely|actually|really|probably|maybe|perhaps|personally|then|go\s+ahead\s+and|make\s+sure\s+to)\s+)*)"#
                + "(" + pattern(for: verbs) + #")(?![\p{L}\p{N}'’])"#
        )
    }()
    /// Not a promise, or not for sure. "I think" counts next to the promise or at the end of a
    /// clause: "I'll review the draft, I think it's close" is still one.
    private static let hedgeRegex = regex(
        #"\b(?:maybe|probably|perhaps|possibly|hopefully|unsure|not\s+(?:entirely\s+|totally\s+|really\s+)?sure|no\s+promises|i\s+might|we['’]ll\s+see)\b"#
            + #"|\bi\s+(?:think|guess|suppose)\s*(?:$|[.,;!]|i['’]ll\b|i\s+will\b|i['’]m\b|i\s+am\b|i\s+can\b)"#
    )
    /// The next sentence, when all it does is take back the one before it.
    private static let takenBackRegex = regex(
        #"^(?:(?:oh|um|uh|hmm|well|sorry|okay|ok|and|but|or|actually|yeah|wait)\b[\s,.…]*)*(?:"#
            + [
                #"(?:no|nope|nah)\b(?!\s+(?:problem|worries|rush|need|one|matter|doubt))"#,
                #"(?:scratch|strike|cancel|forget|ignore|disregard)\s+(?:that|it)\s*(?:$|[,.;!])"#,
                #"never\s*mind"#,
                #"(?:just\s+)?kidding"#,
                #"(?:maybe|perhaps|probably|possibly|hopefully|i\s+(?:think|guess|hope|suppose))(?:\s+not)?\s*[.!…]*$"#,
                #"(?:maybe\s+|perhaps\s+)?i\s+(?:didn|won|haven|can|couldn)['’]?t(?:\s+(?:do|send|finish|get\s+to)?\s*(?:it|that)?)?\s*[.!…]*$"#,
                #"not\s+(?:really|yet|quite|sure)\b"#,
                #"i['’]m\s+not\s+sure\b"#,
                #"on\s+second\s+thought"#,
                #"(?:it|that|the\s+\w+)\s+(?:just\s+)?(?:failed|bounced|didn['’]?t\s+(?:go|send|work))"#,
            ].joined(separator: "|") + ")"
    )
    private static let unrealPrefixRegex = regex(
        #"\b(?:if|unless|imagine|suppose|supposing|whether|assuming)\b"#
            + #"|\b(?:maybe|perhaps|might|said|says|asked|quoted|told|tells|thought|used\s+to|was\s+thinking|wish|hope|hoping|doubt|pretend|not\s+sure|don['’]t\s+(?:think|know)|do\s+not\s+(?:think|know))\b[^,;]*$"#
            + #"|\b(?:said|says|goes|told\s+\w+)\s*[,:]\s*$"#
            + #"|["“]\s*$"#
    )
    private static let reportedPrefixRegex = regex(
        #"\b(?:he|she|they|someone|somebody|guy|girl)(?:['’](?:s|re))?(?:\s+(?:was|is|were|are|just|literally|all))*\s+(?:like|goes)\s*[:,]?\s*(?:\S+\s+){0,3}$"#
    )
    private static let unlessRegex = regex(#"\b(?:unless|assuming|depending\s+on|in\s+case)\b"#)
    private static let onlyDoubtRegex = regex(
        #"^(?:(?:oh|um|uh|hmm|well|yeah|okay|ok)\b[\s,.…]*)*(?:maybe|perhaps|probably|possibly|hopefully|(?:i['’]m\s+)?not\s+sure)(?:\s+(?:not|yet))?\s*[.!…]*$"#
    )
    /// Called off in the same breath.
    private static let cancelRegex = regex(
        #"\b(?:never\s*mind|forget\s+(?:it|that|about\s+it)|(?:just\s+)?kidding|not\s+really|on\s+second\s+thought|changed\s+my\s+mind|take\s+(?:that|it)\s+back)\b"#
            + #"|\b(?:maybe|or|actually|but|though)[\s,]+not(?:\s+(?:really|now|yet|today|anymore|any\s+more))?\s*(?:$|[.,;!])"#
            + #"|\b(?:cancel|scratch|strike|ignore|disregard)\s+(?:that|it|this)\s*(?:$|[.,;!])"#
            + #"|(?:\b(?:actually|wait|oh|sorry|well)[\s,]+|,\s*)(?:no|nope|nah)\b(?!\s+(?:problem|worries|rush|need|later|matter|doubt))"#
            + #"|\b(?:but|though|although|actually|except|or|then|again)\b[\s,]*(?:then\s+|again,?\s+|actually,?\s+|maybe\s+)*(?:that\s+)?(?:i|we)\s*(?:won['’]?t|will\s+not|can['’]?t|can\s*not|(?:don['’]?t|do\s+not)\s+(?:think|want|plan|intend)|(?:['’]?m|am)\s+not(?:\s+(?:going|gonna|doing|sending)|\s*(?:$|[.,;!]))|shouldn['’]?t|couldn['’]?t|never\s+will)(?![\p{L}'’])"#
            + #"|\bdon['’]?t\s+count\s+on\s+it\b"#
            + #"|,\s*(?:i|we)\s+(?:won['’]?t|will\s+not|can['’]?t|can\s*not)(?:\s+(?:do|send|make|finish)\s+(?:it|that|this))?\s*(?:$|[.,;!]|(?:now|today|anymore)\b)"#
    )
    /// Where the promise ends and the reasoning or small talk after it starts.
    private static let tailRegex = regex(
        #"(?:\s*,\s*|\s+)(?:because|but|although|though|so|and\s+(?:then|i|we|they|he|she|you)|i\s+(?:think|guess|mean|was))\b.*$"#
            + #"|\s*,\s*(?:then|okay|ok|right|yeah|you\s+know)\b.*$"#
            + #"|\s*,?\s+(?:and|or|plus)(?:\s+then)?\s*$"#,
        [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let nameRegex = regex(
        #"(?:^\s*(?:up\s+with\s+)?|\b(?:to|with|for)\s+)(\p{Lu}\p{Ll}[\p{L}-]*(?:\s+\p{Lu}\p{Ll}[\p{L}-]*)?)(?!['’\p{L}]|\s+\d)"#, []
    )
    private static let roleRegex = regex(
        #"(?:\b(?:to|with|for)\s+)?\b((?:my|our|the)\s+(?:(?:whole|entire|design|sales|legal|finance|support|marketing|engineering|product)\s+)?"#
            + #"(?:manager|boss|team|client|clients|customer|customers|landlord|lawyer|accountant|designer|developer|recruiter|investor|investors|wife|husband|partner|mom|mum|dad|brother|sister|parents|doctor|dentist|bank|board|vendor|contractor|professor|teacher|assistant|plumber|electrician|agency))(?!['’\p{L}])"#
    )
    private static let dueRegex: NSRegularExpression = {
        let day = "(?:mon|tues|wednes|thurs|fri|satur|sun)day"
        let month = "(?:january|february|march|april|may|june|july|august|september|october|november|december|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec)"
        let clock = #"\d{1,2}(?::\d{2})?\s*(?:[ap]\.?m\b\.?|o['’]clock)"#
        let count = "(?:an?|\\d+|one|two|three|four|five|six|ten|a\\s+couple\\s+of|a\\s+few)"
        // In typed lists: Swift 6.2 gives up on it as one expression.
        let dates: [String] = [
            #"tonight|today|tomorrow(?:\s+(?:morning|afternoon|evening|night))?"#,
            day + #"(?:\s+(?:morning|afternoon|evening|night))?"#,
            month + #"\s+\d{1,2}(?:st|nd|rd|th)?"#,
            #"\d{1,2}(?:st|nd|rd|th)?\s+(?:of\s+)?"# + month,
            #"the\s+\d{1,2}(?:st|nd|rd|th)"#,
            #"\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2}(?:/\d{2,4})?"#,
            clock,
            #"noon|midnight|eod|eow|cob"#,
            #"(?:the\s+)?end\s+of\s+(?:the\s+)?(?:day|week|month|quarter|year)"#,
        ]
        let pattern: [String] = [
            #"\b(?:(?:by|before|on|until|at|this|next|after|around|over)\s+)*(?:"#,
            dates.joined(separator: "|"),
            #")(?![\p{L}\p{N}])"#,
            #"|\b(?:by|before|this|next)\s+(?:morning|afternoon|evening|week|weekend|month|quarter|year)\b"#,
            #"|\b(?:after|before|at|over)\s+(?:lunch|dinner|breakfast|work|school|standup|the\s+(?:meeting|call|standup|demo))\b"#,
            #"|\b(?:by|at|before|around)\s+\d{1,2}(?::\d{2})?(?=\s*(?:$|[,.;!])|\s+(?:today|tomorrow|tonight|on|sharp|to|with|for|and)\b)"#,
            #"|\b(?:in|within)\s+(?:the\s+next\s+)?(?:\d+|two|five|ten|fifteen|twenty|thirty)\s+min(?:ute)?s?\b"#,
            #"|\b(?:in|within)\s+(?:the\s+next\s+)?"# + count + #"\s+(?:hour|day|week|month)s?\b"#,
        ]
        return regex(pattern.joined())
    }()

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func firstRange(_ regex: NSRegularExpression, in text: String) -> Range<String.Index>? {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
            .flatMap { Range($0.range, in: text) }
    }

    private static func groups(
        _ regex: NSRegularExpression, in text: String
    ) -> (whole: Range<String.Index>, name: Range<String.Index>)? {
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { return nil }
        return (whole, name)
    }

    private static func cutTail(_ text: String) -> String {
        tailRegex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
    }

    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private extension YapPromiseFilter.Match {
    func moved(by offset: Int) -> Self {
        Self(
            text: text, utf16Offset: utf16Offset + offset, verb: verb, recipient: recipient,
            deliverable: deliverable, deliverableWords: deliverableWords, due: due
        )
    }
}
