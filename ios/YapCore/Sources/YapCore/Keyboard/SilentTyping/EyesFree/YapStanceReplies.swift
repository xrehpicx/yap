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
public enum YapStanceReplies {
    public static func reply(to message: String, at cell: YapStanceCell) -> String {
        reply(for: YapStanceMessageKind(message: message), at: cell)
    }

    /// The same, once it is known what the message wants.
    public static func reply(for kind: YapStanceMessageKind, at cell: YapStanceCell) -> String {
        (replies[kind] ?? replies[.other]!)[cell.answer.rawValue][cell.tone.rawValue]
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
    private let base = YapReferencePromptBuilder()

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
