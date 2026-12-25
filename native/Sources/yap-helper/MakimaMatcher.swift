import Foundation

struct MakimaMatchRule: Sendable {
    let id: String
    let phrase: String
    let semantic: Bool
    let threshold: Double
    let requiresWake: Bool
    let appName: String?

    init(id: String, phrase: String, semantic: Bool, threshold: Double, requiresWake: Bool = false, appName: String? = nil) {
        self.id = id
        self.phrase = phrase
        self.semantic = semantic
        self.threshold = threshold
        self.requiresWake = requiresWake
        self.appName = appName
    }
}

/// A bounded English command grammar. Sentence similarity alone ranks changed
/// numbers and even opposite commands above genuine paraphrases. Only transform
/// the request frame. Every argument must still match in order, in full.
enum MakimaMatcher {
    static let defaultThreshold = 0.90
    static var semanticAvailable: Bool { true }

    static func match(_ transcript: String, rules: [MakimaMatchRule]) -> (id: String, score: Double)? {
        guard !rules.isEmpty, rules.count <= 256, transcript.utf8.count <= 512 else { return nil }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let wake = text.range(of: #"^hey[ ,]+ma(?:k|ck)(?:i|ee|e)ma[ ,.!?:]+"#,
                              options: [.regularExpression, .caseInsensitive])
        guard let request = Phrase(wake.map { String(text[$0.upperBound...]) } ?? text) else { return nil }

        var ids = Set<String>()
        var exact: String?
        var candidate: (String, Double)?
        var equivalents = 0
        for rule in rules {
            guard !rule.id.isEmpty, rule.id.utf8.count <= 256, ids.insert(rule.id).inserted,
                  (0...1).contains(rule.threshold), let phrase = Phrase(rule.phrase) else { return nil }
            if phrase.literal == request.literal || appSpelling(request.literal, matches: phrase.literal, app: rule.appName) {
                guard exact == nil, wake != nil || !rule.requiresWake else { return nil }
                exact = rule.id
            } else if let score = request.similarity(to: phrase) {
                // A more restrictive rule must never redirect speech to its
                // more permissive neighbor. Count even exact-only competitors.
                equivalents += 1
                if rule.semantic, score >= rule.threshold, wake != nil || !rule.requiresWake {
                    candidate = (rule.id, score)
                }
            }
        }
        if let exact { return (exact, 1) }
        return equivalents == 1 ? candidate : nil
    }

    /// Common speech-to-text spellings of a complete app launcher. Do not
    /// normalize arbitrary arguments, allow substrings or override collisions.
    private static func appSpelling(_ spoken: String, matches phrase: String, app: String?) -> Bool {
        guard let app else { return false }
        if app.lowercased() == "calendar", ["open calendar", "open my calendar"].contains(phrase) {
            return spoken == phrase + "s"
        }
        guard phrase.utf8.count == 2, let letter = phrase.utf8.first, (97...122).contains(letter),
              let digit = phrase.utf8.last, (48...57).contains(digit) else { return false }
        let digits = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        let prefix = String(phrase.prefix(1)) + " "
        return spoken == prefix + digits[Int(digit - 48)] || spoken == prefix + String(phrase.suffix(1))
    }

    static func normalizedPhrase(_ phrase: String) -> String? {
        Phrase(phrase)?.literal
    }

    static func supportsSemantic(_ phrase: String) -> Bool {
        Phrase(phrase)?.command != nil
    }

    private static let forbidden: Set<String> = [
        "hey", "makima", "makeema", "mackima", "makema", "lyla", "lila", "dictate", "and", "then", "or", "but", "also", "instead", "except", "unless",
        "if", "when", "while", "before", "after", "because", "otherwise", "whether", "until",
        "no", "never", "nothing", "neither", "nor", "without", "dont", "cannot", "cant",
        "wont", "wouldnt", "shouldnt", "isnt", "wasnt", "didnt", "doesnt", "avoid", "skip",
        "quote", "unquote", "quoted", "say", "said", "repeat", "ignore", "maybe",
        "plus", "followed", "however", "finally"
    ]
    private static let reserved: Set<String> = [
        "send message", "confirm send", "cancel", "stop", "whats going on", "what is going on", "read this"
    ]

    private struct Phrase {
        let literal: String
        let core: [String]
        let command: Command?

        init?(_ raw: String) {
            guard raw.utf8.count <= 256 else { return nil }
            var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if let last = text.last, ".!?".contains(last) { text.removeLast() }
            if text.hasSuffix(", please") { text.removeLast(8); text += " please" }
            if text.hasPrefix("please, ") { text.removeFirst(8); text = "please " + text }
            // Never strip punctuation through a sentence, quotation, contraction
            // or number. In particular "don't" cannot become "do" or "dont".
            guard text.unicodeScalars.allSatisfy({ $0 == " " || CharacterSet.alphanumerics.contains($0) })
            else { return nil }
            var words = text.split(separator: " ").map(String.init)
            guard (1...24).contains(words.count), !words.contains(where: forbidden.contains) else { return nil }
            literal = words.joined(separator: " ")
            if words.first == "please" { words.removeFirst() }
            if words.starts(with: ["can", "you"]) || words.starts(with: ["could", "you"])
                || words.starts(with: ["would", "you"]) {
                words.removeFirst(2)
                if words.first == "please" { words.removeFirst() }
            }
            if words.last == "please" { words.removeLast() }
            guard !words.isEmpty, !words.contains("please"),
                  !words.dropFirst().contains(where: Command.actionStarts.contains),
                  !reserved.contains(words.joined(separator: " ")) else { return nil }
            core = words
            command = Command(words)
            // Treat the proper name as a target only for an unambiguous toggle.
            if words.contains("not") {
                guard let command, ["enable", "disable"].contains(command.intent),
                      command.target == "do not disturb" else { return nil }
            }
        }

        // Ordered similarity tiers, not probabilities. Only literal matches score 1.
        func similarity(to other: Phrase) -> Double? {
            guard let a = command, let b = other.command,
                  a.intent == b.intent, a.target == b.target else { return nil }
            if core == other.core { return 0.98 }
            if a.postposed != b.postposed { return 0.90 }
            if a.verb == b.verb { return 0.96 }
            return a.article == b.article ? 0.94 : 0.92
        }
    }

    private struct Command {
        // Only these common nouns allow an optional "the". For arbitrary
        // names, dropping an article can change the entity (The Office).
        static let commonTargets: Set<String> = [
            "calendar", "calculator", "browser", "dashboard", "lights", "music", "timer",
            "volume", "microphone", "camera", "meeting", "meeting notes", "daily report",
            "focus mode", "dark mode", "airplane mode", "screen", "terminal", "settings"
        ]
        static let intents: [String: String] = [
            "open": "open", "launch": "open", "pull up": "open", "bring up": "open",
            "close": "close", "quit": "quit", "take": "screenshot", "capture": "screenshot",
            "start": "start", "begin": "start", "stop": "stop", "end": "end", "cancel": "cancel",
            "enable": "enable", "turn on": "enable", "switch on": "enable",
            "disable": "disable", "turn off": "disable", "switch off": "disable",
            "increase": "increase", "raise": "increase", "lower": "lower", "decrease": "lower",
            "show": "show", "display": "show", "create": "create", "make": "create",
            "search for": "search", "look up": "search", "run": "run", "execute": "run",
            "resume": "resume", "continue": "resume", "pause": "pause", "play": "play",
            "set": "set", "mute": "mute", "unmute": "unmute", "lock": "lock", "unlock": "unlock",
            "hide": "hide", "send": "send", "read": "read", "save": "save", "check": "check"
        ]
        static let actionStarts = Set(intents.keys.compactMap { $0.split(separator: " ").first.map(String.init) })
        let verb: String
        let intent: String
        let target: String
        let article: Bool
        let postposed: Bool

        init?(_ words: [String]) {
            guard let first = words.first, words.count >= 2 else { return nil }
            var object = words.dropFirst()
            let toggle = first == "turn" || first == "switch"
            postposed = toggle && (object.last == "on" || object.last == "off")
            if postposed {
                guard object.first != "on", object.first != "off" else { return nil }
                verb = first + " " + object.removeLast()
            } else if toggle || ["search", "look", "pull", "bring"].contains(first) {
                verb = first + " " + object.removeFirst()
            } else {
                verb = first
            }
            guard let intent = Self.intents[verb], !object.isEmpty else { return nil }
            self.intent = intent
            if intent == "screenshot" {
                article = object.first == "a"
                if article { object = object.dropFirst() }
                guard object.elementsEqual(["screenshot"]) || object.elementsEqual(["screen", "shot"]) else { return nil }
                target = "screenshot"
                return
            }
            article = object.first == "the" && Self.commonTargets.contains(object.dropFirst().joined(separator: " "))
            if article { object = object.dropFirst() }
            target = object.joined(separator: " ")
        }
    }
}
