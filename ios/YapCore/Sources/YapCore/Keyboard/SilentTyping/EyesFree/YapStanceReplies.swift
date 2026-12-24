import Foundation

/// What a message wants of its reader, as far as its words say. English only: anything else is
/// `other`, whose replies fit most things.
public enum YapStanceMessageKind: String, CaseIterable, Sendable {
    /// Something to do together, or a time for it.
    case plan
    /// Something the reader is to do.
    case request
    /// Something the reader is to say.
    case question
    case thanks
    case apology
    case other

    public init(message: String) {
        let text = YapOnDeviceText.straight(message).lowercased()
        func says(_ pattern: String) -> Bool { YapOnDeviceText.contains(pattern, in: text) }
        let asks = text.contains("?")
        if says(#"\b(?:can|could|would|will) you\b|\bplease\b|\bdo you mind\b|\bneed you to\b"#) {
            self = says(Self.together) && asks ? .plan : .request
        } else if says(Self.together), asks || says(#"\blet's\b|\bjoin (?:us|me)\b"#) {
            self = .plan
        } else if asks {
            self = .question
        } else if says(#"\b(?:thanks|thank you|thx|appreciate)\b"#) {
            self = .thanks
        } else if says(#"\b(?:sorry|apologi[sz]e|my bad|apologies)\b"#) {
            self = .apology
        } else {
            self = .other
        }
    }

    private static let together =
        #"\b(?:lunch|dinner|coffee|drinks|breakfast|meet|meeting|call|come over|join|free|available|catch up|get together|see you|let's|work for you)\b"#
}

/// Replies that need no model: they are there as fast as the finger moves, in the keyboard itself.
///
/// None says anything the user did not choose with the finger: no reason, no time and no promise.
/// With something that Ambient heard, a Plain or a Warm reply says what it is about
/// (`YapStanceTopic`). A Brief one stays brief.
public enum YapStanceReplies {
    public static func reply(to message: String, at cell: YapStanceCell) -> String {
        reply(for: YapStanceMessageKind(message: message), at: cell)
    }

    /// What `message` is about, going by a line from `YapStanceAmbient`. In the message's own words.
    public static func topic(of message: String, heard: String) -> String? {
        YapStanceTopic.shared(by: message, and: heard)
    }

    /// The same, once it is known what the message wants and what it is about.
    public static func reply(for kind: YapStanceMessageKind, about topic: String? = nil, at cell: YapStanceCell) -> String {
        if let topic, let named = named[kind]?[cell.answer.rawValue][cell.tone.rawValue] {
            return named.replacingOccurrences(of: "%", with: topic)
        }
        return (replies[kind] ?? replies[.other]!)[cell.answer.rawValue][cell.tone.rawValue]
    }

    /// The message as the pad shows it: the beginning, on one line.
    public static func preview(of message: String) -> String { YapOnDeviceText.oneLine(String(message.prefix(400))) }

    /// No, Maybe and Yes, each Brief, Plain and Warm.
    private static let replies: [YapStanceMessageKind: [[String]]] = [
        .plan: [
            ["Can't, sorry.", "I can't make that one, sorry.", "I'd love to, but I can't make it this time. Hope we can do it soon!"],
            ["Not sure yet.", "I'm not sure yet. Let me check and get back to you.", "Sounds lovely! Let me check and I'll get back to you."],
            ["Works for me.", "Yes, that works for me.", "Yes, that sounds great! Looking forward to it."]
        ],
        .request: [
            ["Can't, sorry.", "I'm not able to do that, sorry.", "I'm so sorry, I can't help with this one. Thanks for understanding!"],
            ["Let me check.", "Let me look into it and get back to you.", "Thanks for asking! Let me take a look and get back to you."],
            ["Will do.", "Yes, I can do that.", "Of course, happy to help!"]
        ],
        .question: [
            ["No.", "No, I don't think so.", "I don't think so, sorry! Thanks for checking with me."],
            ["Not sure.", "I'm not sure. Let me find out.", "Good question! I'm not sure, but let me find out for you."],
            ["Yes.", "Yes, that's right.", "Yes, absolutely! Thanks for checking."]
        ],
        .thanks: [
            ["No need.", "No need to thank me.", "Oh, no need to thank me at all!"],
            ["Sure.", "No problem.", "No problem at all, any time!"],
            ["You're welcome.", "You're welcome, glad it helped.", "You're so welcome! Happy I could help."]
        ],
        .apology: [
            ["This isn't OK.", "I appreciate that, but it isn't OK with me.", "Thank you for saying so. I'm still a bit upset, and I'd like to talk about it."],
            ["Noted.", "Thanks for letting me know.", "Thank you for telling me, I appreciate it."],
            ["No worries.", "It's fine, no worries.", "No worries at all, please don't give it another thought!"]
        ],
        .other: [
            ["I don't agree.", "I don't agree with that.", "I see where you're coming from, but I see it differently."],
            ["Got it.", "Thanks for letting me know.", "Thank you so much for letting me know!"],
            ["Agreed.", "Yes, I agree.", "Yes, I completely agree! Thanks for sharing."]
        ]
    ]

    /// The same with what it is about in place of "%": a thing, several, or somebody. They mean what
    /// the others mean. To a thank-you or an apology there is nothing to add.
    private static let named: [YapStanceMessageKind: [[String?]]] = [
        .plan: [
            [nil, "About %: I can't make that one, sorry.",
             "About %: I'd love to, but I can't make it this time. Hope we can do it soon!"],
            [nil, "I'm not sure about % yet. Let me check and get back to you.",
             "Sounds lovely! Let me check about % and I'll get back to you."],
            [nil, "About %: yes, that works for me.", "About %: yes, that sounds great! Looking forward to it."]
        ],
        .request: [
            [nil, "About %: I'm not able to do that, sorry.",
             "About %: I'm so sorry, I can't help with this one. Thanks for understanding!"],
            [nil, "Let me check about % and get back to you.",
             "Thanks for asking! Let me check about % and get back to you."],
            [nil, "About %: yes, I can do that.", "About %: of course, happy to help!"]
        ],
        .question: [
            [nil, "About %: no, I don't think so.", "About %: I don't think so, sorry! Thanks for checking with me."],
            [nil, "I'm not sure about %. Let me find out.",
             "Good question! I'm not sure about %, but let me find out for you."],
            [nil, "About %: yes, that's right.", "About %: yes, absolutely! Thanks for checking."]
        ],
        .other: [
            [nil, "I don't agree about %.", "I see where you're coming from, but I see it differently about %."],
            [nil, "Thanks for letting me know about %.", "Thank you so much for letting me know about %!"],
            [nil, "Yes, I agree about %.", "Yes, I completely agree about %! Thanks for sharing."]
        ]
    ]
}

// MARK: - What it is about

/// The thing that a message and a line Ambient heard are both about, in the message's own words.
///
/// It is always something the sender wrote. A name, a day or a place that only Ambient heard is on
/// the pad for the user to read, and is never put into what somebody else will get. Words and their
/// neighbours are all it looks at: no model, so it can run in the keyboard. English only, and where
/// there is no telling whether a word is the name of a thing there is no topic.
enum YapStanceTopic {
    /// "the restaurant", "dinner", "your new report", "Priya". The first in the message.
    static func shared(by message: String, and heard: String) -> String? {
        let text = String(YapOnDeviceText.straight(message).prefix(maximumLength))
        let said = Set(YapOnDeviceText.words(heard).map(singular))
        // Words and the marks between them: what ends a sentence ends a phrase too.
        let tokens = YapOnDeviceText.matches(#"[\p{L}\p{M}\p{N}'-]+|[^\p{L}\p{M}\p{N}'\s-]+"#, in: text)
        for (index, token) in tokens.enumerated() {
            let word = token.lowercased()
            guard word.count > 2, word.count <= 24, word.allSatisfy(\.isLetter), !vague.contains(word),
                  !YapOnDeviceText.content(word).isEmpty, said.contains(singular(word)) else { continue }
            let next = tokens.indices.contains(index + 1) ? tokens[index + 1].lowercased() : nil
            let before = index > 0 ? tokens[index - 1].lowercased() : nil
            // A capital in the middle of a sentence, in both: somebody, or somewhere.
            if let before, !isMark(before), isCapital(token), isName(token, in: heard) {
                let rest = tokens[(index + 1)...].prefix(2).prefix { isCapital($0) && $0.allSatisfy(\.isLetter) }
                // "The Paris trip" is about the trip, and never about "the Paris".
                let after = tokens.dropFirst(index + 1 + rest.count).first?.lowercased()
                if determiners[before] != nil, !endsAThing(after) { continue }
                return ([determiners[before], token].compactMap { $0 } + rest).joined(separator: " ")
            }
            guard endsAThing(next) else { continue }
            if let before, let determiner = determiners[before] { return "\(determiner) \(token)" }
            // "The new report", where "new" says which one. As it was written: "the Paris trip".
            if index > 1, let before, before.allSatisfy(\.isLetter), !prepositions.contains(before), !followers.contains(before),
               (!verbs.contains(before) && !verbs.contains(word)) || heard.lowercased().contains("\(before) \(word)"),
               let determiner = determiners[tokens[index - 2].lowercased()] {
                return "\(determiner) \(tokens[index - 1]) \(token)"
            }
            // Without a "the" it may as well be something to do: "Cancel, please", "for pay".
            guard !verbs.contains(word) else { continue }
            if let before, prepositions.contains(before) { return token }
            // First in its sentence it has a capital that need not be its own.
            if before.map(isMark) ?? true, next.map({ isMark($0) || prepositions.contains($0) }) ?? true {
                return isCapital(token) && isName(token, in: heard) ? token : word
            }
        }
        return nil
    }

    private static let maximumLength = 400

    /// How a thing in the message is called by whoever answers it.
    private static let determiners = [
        "the": "the", "a": "the", "an": "the", "any": "the", "some": "the",
        "my": "your", "your": "my", "our": "our", "his": "his", "their": "their",
    ]
    private static let prepositions: Set<String> = [
        "for", "about", "on", "at", "in", "with", "from", "by", "of", "before", "after", "during", "until",
    ]
    /// What can come right behind a thing without being part of its name.
    private static let followers: Set<String> = [
        "is", "are", "was", "were", "and", "or", "but", "so", "if", "that", "this", "to", "as", "be", "been", "have", "has", "had",
        "will", "would", "could", "should", "can", "may", "might", "please", "thanks", "you", "we", "i", "they", "he", "she", "it",
        "when", "where", "who", "ready", "done", "arrive", "arrived", "come", "start", "happen", "go", "look", "looks", "work",
        "works", "today", "tonight", "tomorrow", "yesterday", "now", "again", "still", "yet", "already", "next", "last", "ok", "okay",
    ]
    /// They say nothing about what it is about.
    private static let vague: Set<String> = [
        "news", "thing", "things", "stuff", "time", "times", "way", "lot", "bit", "one", "ones", "day", "days", "week", "today",
        "tonight", "tomorrow", "yesterday", "now", "idea", "question", "update", "help", "message", "people", "someone", "somebody",
        "anyone", "anybody", "everyone", "everybody", "something", "anything", "everything", "nothing", "other", "others", "same",
        "last", "next", "first", "new", "old", "good", "great", "best", "free", "available", "sure", "sorry", "not", "all", "more",
        "most", "much", "many", "few", "course", "case", "example", "least", "once", "home", "fact", "touch", "person", "moment",
        "while", "minute", "minutes", "second", "hour", "hours", "month", "year", "morning", "afternoon", "evening", "night", "noon",
        "weekend", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "january", "february", "march",
        "april", "june", "july", "august", "september", "october", "november", "december", "what", "when", "where", "which", "who",
        "why", "how", "yes", "hey", "hello", "here", "back",
    ]
    private static let verbs: Set<String> = [
        "meet", "join", "come", "call", "talk", "work", "want", "need", "know", "think", "see", "say", "tell", "ask", "give", "get",
        "got", "take", "make", "made", "send", "sent", "bring", "buy", "book", "check", "look", "find", "found", "let", "put", "keep",
        "leave", "left", "start", "stop", "move", "change", "cancel", "finish", "wait", "try", "use", "pay", "paid", "pick", "drop",
        "order", "plan", "run", "sign", "ship", "launch", "review", "write", "read", "open", "close", "going", "coming", "done",
        "sleep", "eat", "drive", "walk", "visit", "fix", "test", "cut", "like", "love", "hope", "thank", "remember", "forget",
        "running", "late", "early", "ready", "busy", "tired", "happy",
    ]

    private static func endsAThing(_ next: String?) -> Bool {
        guard let next, !isMark(next) else { return true }
        return prepositions.contains(next) || followers.contains(next)
    }

    /// Not one that joins what is on either side of it, as in "his/her" and "AT&T".
    private static func isMark(_ token: String) -> Bool {
        guard let first = token.unicodeScalars.first else { return false }
        return !CharacterSet.alphanumerics.contains(first) && !["/", "&", "@", "#", "_", "'", "-"].contains(first)
    }

    private static func isCapital(_ token: String) -> Bool { token.first?.isUppercase == true }

    private static func isName(_ word: String, in heard: String) -> Bool {
        // Written so after another word: then the capital is its own. Only letters are in it.
        return heard.range(of: #"[\p{L}\p{N},] \#(word)\b"#, options: .regularExpression) != nil
    }

    /// "Tickets" is "ticket" too.
    private static func singular(_ word: String) -> String {
        word.count > 3 && word.hasSuffix("s") && !word.hasSuffix("ss") ? String(word.dropLast()) : word
    }
}

// MARK: - The prompt

/// The Reply Pad's prompt, for whoever runs the model: `YapSilentComposeService`.
///
/// What Ambient heard goes in as something to know and not to answer. An answer of the model's is
/// still held against the message and the draft alone (`YapDraftTasks.resolve`), so a number that
/// only Ambient heard does not get through: nobody is told one the user has not seen.
public struct YapStancePromptBuilder: YapSilentPromptBuilder {
    /// Lines from `YapStanceAmbient`, for a reply. Leave it empty unless `replyAmbient` is allowed.
    public var heard: [String]
    private let base = YapSilentComposePrompts()

    public init(heard: [String] = []) {
        self.heard = heard
    }

    public func prompt(
        for request: YapSilentComposeRequest, privacyLockEnabled: Bool
    ) -> Result<YapOnDevicePrompt, YapDraftRejection> {
        base.prompt(for: request, privacyLockEnabled: privacyLockEnabled).map { made in
            guard case .reply = request else { return made }
            var prompt = made
            prompt.instructions += " Use the language of the message. If the answer is not settled, say that it is not."
            let lines = heard.prefix(YapStanceAmbient.maximumLines).map(YapOnDeviceText.oneLine).filter { !$0.isEmpty }
            if !lines.isEmpty {
                prompt.instructions += " What was heard around the user is only there to help you understand the message. "
                    + "Never quote it or say that it was heard."
                prompt.prompt = YapOnDeviceText.fenced(lines.joined(separator: "\n"), as: "heard") + "\n\n" + prompt.prompt
            }
            return prompt
        }
    }
}

// MARK: - What Ambient heard

/// The lines of Ambient that are about the message.
public enum YapStanceAmbient {
    public static let maximumLines = 3

    /// From the store, and only with Privacy Lock known to be off from before the first file is read
    /// until after the last. Off the main thread.
    ///
    /// `YapSentencePredictionEngine.extractAmbientPhrases` leaves out locked moments, what a Mac
    /// withholds, and anything like a password or a code. The user's own dictations are among its
    /// lines and are nothing Ambient heard: they are taken out.
    public static func lines(from store: YapSharedStore, about message: String, now: Date = Date()) -> [String] {
        let lock = YapEyesFreeLock(store: store)
        guard let generation = lock.generation else { return [] }
        let phrases = YapSentencePredictionEngine.extractAmbientPhrases(from: store, now: now)
        // A history that cannot be read may be where any of them is from.
        guard !phrases.isEmpty, let history = try? YapDrawerSharedFiles(store: store).history() else { return [] }
        let dictated = Set(history.map { YapOnDeviceText.words($0.formattedText).joined(separator: " ") })
        let heard = phrases.filter { phrase in
            let words = YapOnDeviceText.words(phrase).joined(separator: " ")
            return !dictated.contains { !$0.isEmpty && ($0 == words || $0.hasPrefix(words)) }
        }
        let related = related(heard, to: message)
        return lock.generation == generation ? related : []
    }

    /// Those that share a word with the message that says something, the most first.
    static func related(_ lines: [String], to message: String) -> [String] {
        let wanted = YapOnDeviceText.content(message)
        guard !wanted.isEmpty else { return [] }
        return lines.enumerated()
            .map { (place: $0.offset, line: $0.element, shared: YapOnDeviceText.content($0.element).intersection(wanted).count) }
            .filter { $0.shared > 0 }
            .sorted { ($1.shared, $0.place) < ($0.shared, $1.place) }
            .prefix(maximumLines).map(\.line)
    }
}
