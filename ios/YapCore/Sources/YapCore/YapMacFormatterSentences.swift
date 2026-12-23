import Foundation

/// Rules learned from what local AI polish kept correcting after `YapMacFormatter`: marks and spacing, "I mean",
/// greetings said twice, announced lists, and the spelling of names. All of them are plain text rules
/// that leave a sentence alone when it can be read two ways.
///
/// `FormatterSentences.swift` in Yap for Mac is the same file, and a test on both sides holds
/// them to it: change one and the other has to follow.
extension YapMacFormatter {
    // MARK: - Tokens whose spelling is their meaning

    private static let wrappers = CharacterSet(charactersIn: "\"'“”‘’()`")
    private static let codeToken = pattern(
        #"^[a-z]+[A-Z]|[\p{L}\p{N}_-]\.[\p{L}\p{N}_]*\p{L}{2}|^\.[\p{L}_/.]|^--?\p{L}|[_=<>{}\[\]#@|&*\\~^/]|\(\)|://"#)
    private static let productCamelCase = pattern(#"^(?:i[A-Z]|macOS|watchOS|tvOS|visionOS|eBay|xAI)"#)

    /// A path, URL, address, flag, file name or identifier. Punctuation never goes on the end of
    /// one, and nothing inside it is respelled.
    static func isLiteralToken<S: StringProtocol>(_ piece: S) -> Bool {
        var token = piece.trimmingCharacters(in: wrappers)
        while let last = token.last, ".,;:!?".contains(last) { token.removeLast() }
        guard !token.isEmpty else { return piece.contains("..") }
        if found(productCamelCase, in: token) { return token.contains("/") }
        return found(codeToken, in: token)
    }

    private static let emailAddress = pattern(#"^[^\s@/]+@[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+$"#)

    private static let commandLine = pattern(
        #"^(?:\$ |sudo \S|git (?:status|push|pull|commit|checkout|switch|add|rebase|merge|log|diff|fetch|clone|stash|branch|reset|init|tag|cherry-pick)\b"#
            + #"|(?:npm|pnpm|yarn|bun|npx) (?:install|i|run|test|ci|add|start|build|publish|exec|create|dev)\b"#
            + #"|(?:brew|apt|pip3?|cargo|gem|pod) (?:install|uninstall|update|upgrade|build|run|test|search|list)\b"#
            + #"|(?:docker|kubectl|swift) (?:run|build|ps|exec|compose|get|apply|logs|describe|test|package)\b"#
            // "go test it", "touch base" and "cat videos" are English until a path follows.
            + #"|go (?:build|mod|vet|fmt)\b|(?:go (?:test|run|get|install)|cat|touch|tail) \S*[./~]\S"#
            + #"|(?:cd|ls|rm|cp|mv|mkdir|chmod|curl|wget|ssh|scp|grep) \S)"#, caseSensitive: false)
    private static let flag = pattern(#"(?:^|\s)--?[A-Za-z][\w-]*(?=\s|=|$)"#)
    /// "Git status is broken" and "swift build was slow" talk about the command.
    private static let talksAboutIt = pattern(
        #"\b(?:is|are|was|were|isn't|wasn't|has|does|doesn't|keeps|takes|took|needs|should|will|and|because|please|the|my|your)\b"#,
        caseSensitive: false)

    private static let commandNames: Set<String> = [
        "$", "sudo", "git", "npm", "pnpm", "yarn", "bun", "npx", "brew", "apt", "pip", "pip3", "cargo", "gem", "pod", "docker",
        "kubectl", "swift", "go", "cd", "ls", "cat", "rm", "cp", "mv", "mkdir", "chmod", "curl", "wget", "ssh", "scp", "grep",
        "tail", "touch",
    ]

    /// "git push origin main", "ls -la": typed as it is, never closed with a mark.
    static func looksLikeCommand(_ sentence: String) -> Bool {
        if sentence.contains("-"), found(flag, in: sentence) { return true }
        guard commandNames.contains(sentence.prefix(while: { $0 != " " }).lowercased()) else { return false }
        return found(commandLine, in: sentence) && !found(talksAboutIt, in: sentence)
    }

    /// Whether the text opens with a command that runs to the end of its sentence.
    static func opensCommand(_ text: Substring) -> Bool {
        guard commandNames.contains(text.prefix(while: { $0 != " " }).lowercased()) else { return false }
        let line = String(text.prefix(while: { $0 != "\n" }))
        let end = sentenceBreak.firstMatch(in: line, range: whole(line)).map { $0.range.location } ?? (line as NSString).length
        return looksLikeCommand((line as NSString).substring(to: end))
    }

    /// Whether a word that ends in a mark leaves its sentence running: "e.g.", the folder "..", an
    /// operator standing alone ("??").
    static func staysInSentence(_ word: String) -> Bool {
        word.allSatisfy { ".!?".contains($0) } || ["e.g.", "i.e.", "vs.", "approx."].contains(word.lowercased())
    }

    // MARK: - Spacing

    /// `$1` is the mark that moves back to its word. A mark with text right behind it belongs to
    /// that text (`!important`, `.env`, `.5`, `./run`, `!= nil`), and `..` is a folder.
    private static let strayMarkSpace = pattern(
        #"(?<=\S) +(?!\?\? \S)([,;:!?]+|\.{3,}|(?<!\b(?:add|cd|ls|open|code) )\.(?!\.))(?=[\s"'”’)\]]|$)"#)
    private static let strayCommaSpace = pattern(#"(?<=[\p{L}\p{N}]) +([,;])(?=\p{L}{2})"#)

    /// "this , tomorrow" → "this, tomorrow". Deletions leave such gaps and recognizers write some.
    public static func closingUpPunctuation(_ text: String) -> String {
        let closed = strayMarkSpace.stringByReplacingMatches(in: text, range: whole(text), withTemplate: "$1")
        return strayCommaSpace.stringByReplacingMatches(in: closed, range: whole(closed), withTemplate: "$1 ")
    }

    // MARK: - Greetings said twice

    private static let repeatedGreeting = pattern(
        #"\b(hello|hey|hi)((?:,? +\1)+)(,?) +(?=([\p{L}\p{N}]\S*))"#, caseSensitive: false)
    private static let addressees: Set<String> = [
        "there", "everyone", "everybody", "guys", "folks", "team", "all", "again", "man", "friends", "world",
    ]
    private static let quotation = pattern(#""[^"\n]*"|“[^”\n]*”|`[^`\n]*`"#)

    /// "Hello, hello, this is a test" → "Hello, this is a test". Two greetings with a full stop
    /// between them, a quotation and a name ("Hello, Hello Kitty") stay as they are.
    static func collapseGreetings(_ input: String) -> String {
        editing(repeatedGreeting, in: input) { match, source in
            // Only where a sentence opens: "say hello, hello world" is text.
            let before = source.substring(to: match.range.location).suffix(2)
            guard before.isEmpty || before.last == "\n" || (before.last == " " && before.first.map { ".!?".contains($0) } == true)
            else { return nil }
            let greeting = source.substring(with: match.range(at: 1))
            let repeats = source.substring(with: match.range(at: 2))
            let next = source.substring(with: match.range(at: 4))
            let nextIsName = next.first?.isUppercase == true && next != "I" && !next.hasPrefix("I'") && !next.hasPrefix("I’")
            let lastRepeat = repeats.split(whereSeparator: { $0 == " " || $0 == "," }).last ?? ""
            if nextIsName, lastRepeat.first?.isUppercase == true { return nil }
            let paused = repeats.contains(",") || match.range(at: 3).length > 0
            let addressed = nextIsName || addressees.contains(next.lowercased().trimmingCharacters(in: .punctuationCharacters))
            return greeting + (paused && !addressed ? ", " : " ")
        }
    }

    // MARK: - "I mean"

    private static let trailingIMean = pattern(#",\s+i mean(?=\s*(?:[.!?]|$))"#, caseSensitive: false)
    /// The words before ", I mean" that make it the end of what was said: "that's what, I mean".
    private static let needsIMean = pattern(
        #"\b(?:what|who|whom|which|how|where|why|when|that|if|whatever|all|know|see)$"#, caseSensitive: false)

    /// Drops a closing ", I mean." that only holds the floor ("Once it is, I mean."). Without the
    /// pause it is the verb: "That's what I mean.", "You know what I mean?"
    static func dropTrailingIMean(_ input: String) -> String {
        editing(trailingIMean, in: input) { match, source in
            found(needsIMean, in: source.substring(to: match.range.location)) ? nil : ""
        }
    }

    private static let iMeanVerb = pattern(
        #"^(?:(?:it|that|this|him|her|them|you|business|well)(?=[.,!?]|$)|(?:is|was)\b"#
            + #"|to\s+(?:say|ask|tell|do|fix|make|get|go|be|have|write|add|finish|check|call|see|use|try|start|stop|put|give|show|take|come|work)\b)"#,
        caseSensitive: false)

    /// Whether what follows "I mean" is its object ("I mean it", "I mean to say…") and so cannot be
    /// the replacement in a spoken correction ("I mean Sarah").
    static func iMeanTakesObject(_ following: String) -> Bool { found(iMeanVerb, in: following) }

    /// Whether the words before a closing "I mean" need it: "That's what" is no correction of anything.
    static func iMeanCompletes(_ preceding: String) -> Bool { found(needsIMean, in: preceding) }

    // MARK: - Corrections without punctuation

    /// The correction cues the rules resolve when punctuation sets them off, for text with none.
    private static let unpunctuatedCorrection = pattern(
        #"(?<![\p{L}\p{N}])(\d+[ \t]*(?:am|pm)|[\p{L}\p{N}'’-]+(?:[ \t]+(?:am|pm))?)[ \t]+"#
            + #"(wait[ \t]+no|no[ \t]+wait|i[ \t]+meant|or[ \t]+rather)[ \t]+(?=([\p{L}\p{N}'’-]+))"#, caseSensitive: false)
    private static let openingWaitNo = pattern(
        #"^[ \t]*wait[ \t]+no[ \t]+(?!(?:one|more|longer|matter|need|way)\b)(?=\S)"#, caseSensitive: false)
    private static let sentenceMarks = CharacterSet(charactersIn: ",.?!;:\n")
    /// What makes the cue part of the sentence: "that's what I meant to say", "there is no wait
    /// time", "please wait no one is here".
    private static let cueContinuations: [String: Set<String>] = [
        "i meant": [
            "to", "it", "that", "this", "what", "was", "is", "by", "for", "when", "every", "all", "no", "well", "a",
            "an", "the", "something", "nothing", "business", "you", "him", "her", "them", "is", "only", "exactly",
        ],
        "wait no": ["one", "more", "longer", "matter", "need", "way"],
        "no wait": ["time", "times", "list", "lists", "period", "state", "for", "at", "on", "in", "here", "there", "today", "is"],
        "or rather": [],
    ]
    private static let beforeNoWait: Set<String> = [
        "is", "was", "are", "were", "be", "there's", "has", "have", "had", "with", "and", "got", "almost", "basically",
        "of", "means", "what", "who", "which", "how", "that", "please",
    ]

    /// "meet at 3 pm wait no 4 pm" → "meet at 4 pm", only in text with no punctuation at all:
    /// where there is some, a real correction is set off by it and is already resolved.
    static func repairUnpunctuatedCorrections(_ input: String) -> String {
        guard input.rangeOfCharacter(from: sentenceMarks) == nil else { return input }
        var output = input
        var searchFrom = 0
        for _ in 0..<8 {
            let source = output as NSString
            let rest = NSRange(location: searchFrom, length: source.length - searchFrom)
            guard let match = unpunctuatedCorrection.firstMatch(in: output, range: rest) else { break }
            let slot = plain(source.substring(with: match.range(at: 1)))
            let cue = source.substring(with: match.range(at: 2)).lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let next = plain(source.substring(with: match.range(at: 3)))
            // The slot never reaches back over the cue itself ("no wait no wait").
            if cueContinuations[cue]?.contains(next) == true || beforeNoWait.contains(slot)
                || cue.split(separator: " ").contains(where: { $0 == slot })
            {
                searchFrom = NSMaxRange(match.range(at: 1))
                continue
            }
            output = source.replacingCharacters(in: match.range, with: "")
        }
        // "wait no" with nothing before it to correct: only the cue goes.
        return openingWaitNo.stringByReplacingMatches(in: output, range: whole(output), withTemplate: "")
    }

    // MARK: - Announced lists

    private static let announcedList = pattern(
        #"(?:^|(?<=[.!?] )|(?<=\n))((?:[^\n.!?:;,]{0,60} )?(three|four|five|six|3|4|5|6) (?:things|items|options|ingredients|groceries|colors|colours|topics|languages))(,?) ([^\n.!?:;]+)([.!]?)(?=\s|$)"#,
        caseSensitive: false)
    private static let announcedNoun = pattern(
        #"\b(?:things|items|options|ingredients|groceries|colors|colours|topics|languages),? \S"#, caseSensitive: false)
    private static let listCounts = ["three": 3, "four": 4, "five": 5, "six": 6, "3": 3, "4": 4, "5": 5, "6": 6]
    /// Words that make "three things …" a sentence and not a list: verbs in the plural, adverbs,
    /// and the small words of a clause.
    private static let notListItems: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "for", "from", "with", "by", "as", "or", "but", "if", "so",
        "that", "which", "who", "when", "where", "while", "because", "then", "than", "about", "i", "you", "we", "they",
        "he", "she", "it", "me", "us", "them", "him", "her", "my", "your", "our", "their", "his", "its", "this", "these",
        "those", "there", "here", "not", "no", "never", "always", "still", "also", "just", "only", "even", "now", "today",
        "tomorrow", "yesterday", "tonight", "again", "already", "soon", "later", "first", "next", "last", "before", "after",
        "at", "per", "left", "remaining", "total", "max", "each", "every", "all", "more", "most", "less", "well", "too",
        "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "has", "have", "had", "can", "could", "will",
        "would", "should", "may", "might", "must", "need", "want", "make", "makes", "matter", "matters", "worry", "bother",
        "bug", "annoy", "help", "hurt", "happen", "break", "block", "stop", "start", "seem", "look", "feel", "stand", "come",
        "go", "get", "keep", "remain", "stay", "work", "fail", "pass", "change", "define", "drive", "cause", "take", "give",
        "show", "say", "tell", "mean", "affect", "require", "include", "involve", "belong", "apply", "exist", "appear", "cost",
        "scare", "surprise", "excite", "confuse", "limit", "slow", "speed", "kill", "save", "fix", "improve", "add", "remove",
        "use", "run", "move", "lead", "turn", "become", "depend", "differ", "combine", "separate", "support", "prevent",
        "went", "broke", "got", "came", "worth", "wrong", "right", "like", "please", "due", "available", "open", "closed",
        "done", "ready", "new", "good", "bad", "important", "missing", "that's", "it's", "don't", "aren't", "can't", "won't",
    ]

    /// "three things milk eggs bread" → "Three things: milk, eggs, bread." The count has to match
    /// the words exactly, and every one of them has to be able to name a thing.
    static func announcedSeries(_ input: String) -> String {
        guard found(announcedNoun, in: input) else { return input }
        return editing(announcedList, in: input) { match, source in
            let intro = source.substring(with: match.range(at: 1))
            guard let count = listCounts[source.substring(with: match.range(at: 2)).lowercased()] else { return nil }
            let said = source.substring(with: match.range(at: 4))
            var items: [String]
            var joined = false
            if said.contains(",") {
                items = said.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if let last = items.last, last.lowercased().hasPrefix("and ") {
                    items[items.count - 1] = String(last.dropFirst(4))
                    joined = true
                }
            } else {
                // "a, b" may have been two words of one item: without commas each item is one word.
                guard match.range(at: 3).length == 0 else { return nil }
                items = said.split(separator: " ").map(String.init)
                if items.count == count + 1, items[count - 1].lowercased() == "and" {
                    items.remove(at: count - 1)
                    joined = true
                }
            }
            guard items.count == count, Set(items.map { $0.lowercased() }).count == count,
                items.allSatisfy({ item in
                    let words = item.split(separator: " ").map { plain(String($0)) }
                    guard (1...3).contains(words.count), let first = words.first else { return false }
                    let named = words.count > 1 && ["a", "an", "some"].contains(first) ? Array(words.dropFirst()) : words
                    return named.allSatisfy { word in
                        !notListItems.contains(word) && !word.hasSuffix("ly") && !word.hasSuffix("ing")
                            && !word.hasSuffix("ed") && !isLiteralToken(word) && word.contains(where: \.isLetter)
                    }
                })
            else { return nil }
            if joined { items[count - 1] = "and " + items[count - 1] }
            let mark = source.substring(with: match.range(at: 5))
            return upperFirst(intro) + ": " + items.joined(separator: ", ") + (mark.isEmpty ? "." : mark)
        }
    }

    // MARK: - Names written one way

    /// Names with one spelling. Only an all-lowercase or merely capitalized form is touched, never
    /// one somebody cased on purpose, and never inside a quotation, a path, an address or a command.
    /// "ios" is left as it was heard, which is what the iPhone has always done.
    private static let onlySpelling: [String: String] = [
        "github": "GitHub", "gitlab": "GitLab", "openai": "OpenAI", "chatgpt": "ChatGPT", "typescript": "TypeScript",
        "javascript": "JavaScript", "youtube": "YouTube", "whatsapp": "WhatsApp", "linkedin": "LinkedIn", "macos": "macOS",
        "cloudflare": "Cloudflare", "posthog": "PostHog", "supabase": "Supabase",
        "fastapi": "FastAPI", "langchain": "LangChain", "tanstack": "TanStack", "graphql": "GraphQL", "swiftui": "SwiftUI",
        "postgresql": "PostgreSQL", "mongodb": "MongoDB", "api": "API", "apis": "APIs", "url": "URL", "urls": "URLs",
        "json": "JSON", "html": "HTML", "css": "CSS", "sql": "SQL", "sdk": "SDK", "sdks": "SDKs", "pdf": "PDF",
        "pdfs": "PDFs", "llm": "LLM", "llms": "LLMs", "gpu": "GPU", "gpus": "GPUs", "cpu": "CPU", "cpus": "CPUs",
    ]
    /// Grouped by first letter, so that an ordinary word is turned down at once. The rest of the
    /// name has to be lowercase: "GITHUB" and "GitHub" were cased by somebody.
    private static let spelledName = pattern(
        #"\b("# + Dictionary(grouping: onlySpelling.keys, by: { $0.prefix(1) }).map { first, names in
            "[\(first)\(first.uppercased())](?:"
                + names.sorted { $0.count > $1.count }.map { String($0.dropFirst()) }.joined(separator: "|") + ")"
        }.joined(separator: "|") + #")(?![\p{L}\p{N}_/@=\\(<>+—–-]|[.:]\S)"#)

    private static let spokenNames: [(NSRegularExpression, String)] = [
        (pattern(#"\bi[ \t]+o[ \t]+s\b"#, caseSensitive: false), "iOS"),
        (pattern(
            #"\bi[ \t]+o\b(?=[ \t]+(?:simulators?|errors?|bound|operations?|performance|throughput|latency|ports?|devices?|requests?|threads?|streams?|bandwidth|scheduler|buffers?|pipes?|exceptions?)\b)"#,
            caseSensitive: false), "I/O"),
        (pattern(#"(?<=\b(?:file|disk|network|async|blocking|asynchronous) )i[ \t]+o\b"#, caseSensitive: false), "I/O"),
        (pattern(#"\bv[ \t]*s[ \t]+code\b"#, caseSensitive: false), "VS Code"),
        (pattern(#"\bswift[ \t]+u[ \t]*i\b"#, caseSensitive: false), "SwiftUI"),
        (pattern(#"\b(t)[ \t]+three(?=[ \t]+(?:code|chat|stack|threads?)\b)"#, caseSensitive: false), "$13"),
    ]

    /// Source code, or something close to it: names in there are identifiers.
    private static let codeLine = pattern(#"[\p{L}\p{N}_][(\[]|[{}`]|[)\]]\.| [=!<>]=? |[=!]=|[=-]>|\?\?|&&|\|\|"#)

    /// Every pattern above starts on a letter said on its own, or on "swift u".
    private static let spelledLetters = pattern(#"\b(?:i[ \t]+o|v[ \t]*s|u[ \t]*i|t[ \t]+three)\b"#, caseSensitive: false)

    static func canonicalNames(_ input: String) -> String {
        var text = input
        if found(spelledLetters, in: text) {
            for (spoken, written) in spokenNames {
                text = editing(spoken, in: text) { match, source in
                    // "T three code" keeps the letter as it was written.
                    written == "$13" ? source.substring(with: match.range(at: 1)) + "3" : written
                }
            }
        }
        guard found(spelledName, in: text), !looksLikeCommand(text), !found(codeLine, in: text) else { return text }
        return editing(spelledName, in: text) { match, source in
            let said = source.substring(with: match.range(at: 1))
            // Part of a path, an address, a flag or another word.
            if match.range.location > 0,
                let before = source.substring(with: NSRange(location: match.range.location - 1, length: 1)).first,
                before.isLetter || before.isNumber || "_./@:#$~\\=<>+—–'’-".contains(before)
            { return nil }
            // "let url be the page", "import json": the name of a variable or a module.
            let preceding = source.substring(to: match.range.location).suffix(12).split(separator: " ").last.map(String.init) ?? ""
            if ["let", "var", "const", "import", "def", "func", "function", "variable", "parameter"].contains(preceding.lowercased()) {
                return nil
            }
            return onlySpelling[said.lowercased()]
        }
    }

    // MARK: - Direct questions

    private static let people = "you|we|i|they|he|she|it"
    private static let anyones = "anyone|anybody|someone|somebody|everyone|everybody"
    private static let owners = "the|my|your|our|his|her|their"
    /// After "does it", "did that" and the like, these mean the subject was left out: "Did that
    /// yesterday", "Does it for me".
    private static let objectFollowers =
        #"(?!(?:for|every|all|again|when|whenever|because|too|in|on|with|anyway|each|so|and|but|automatically|by|at|after|before|to|the|a|an|as|if|now|not|well|sometimes|often|always|its|my|yesterday|today|already|last|once|twice|myself|just|first|earlier|wrong|manually|right|morning|afternoon|week|month|time|thing|one|way|until|from|or)\b)"#
    private static let baseVerbs =
        "need|have|work|support|run|use|look|make|know|get|go|exist|handle|match|mean|start|stop|show|include|require|fit|take|come|return|crash|load|open|close|still|actually|even|finish|pass|fail|ship|land|merge|succeed|complete|change|break|sound|seem|want"
    private static let states =
        "ready|done|finished|working|broken|live|down|online|offline|available|safe|running|passing|failing|merged|deployed|open|closed|okay|correct"

    /// A verb in front of its subject. English does that to ask; the forms that do it for another
    /// reason ("should you need", "had I known", "were we to", "do it now") are not here.
    private static let invertedQuestion = pattern(
        "^(?:"
            + "(?:can|could|would|will) (?:\(people)|these|those|there|\(anyones)) (?!(?:too|also|if|and|or|but)\\b)\\w+"
            + "|(?:can|could|will) (?:this|that) (?!(?:is|was|and|or|too)\\b)\\w+|would this \\w+"
            + "|should (?:i|we) (?!(?:need|want|wish|require|fail|encounter|ever|decide|choose|happen|have|not)\\b|run (?:into|out))\\w+"
            + "|do (?:you|we|i|they) (?!(?:too|not)\\b)\\w+"
            + "|does (?:he|she|it|this|that|\(anyones)) \(objectFollowers)\\w+"
            + "|did (?:you|we|i|they|he|she|\(anyones)) (?!(?:too|not)\\b)\\w+"
            + "|did (?:it|this|that) \(objectFollowers)\\w+"
            + "|(?:do|does|did|can) (?:\(owners)) (?:(?!(?:and|or)\\b)\\w+ ){1,2}(?:\(baseVerbs))\\b"
            + "|(?:could|will|would) (?:\(owners)) \\w+ \\w+"
            + "|(?:is|was) (?:it|he|she|this|\(anyones)) (?!(?:is|was|and)\\b)\\w+"
            + "|(?:is|was) that (?!(?:\(people)|is|was|the|a|an|and|when|if)\\b)\\w+"
            + "|(?:is|was|are|were) there (?!(?:for|at|in|on|when|with|now|today|yesterday|by|if|because|and|but|so|to|until|all|last|already|before)\\b)\\w+"
            + "|(?:are|were) (?:you|we|they|these|those) (?!(?:to|too|and)\\b)\\w+"
            + "|(?:is|are) (?:\(owners)) (?:(?!(?:and|or|that|one|only|best|same)\\b)\\w+ ){1,2}(?:\(states))\\b"
            + "|am i \\w+|(?:may|shall) (?:i|we) \\w+"
            + "|have (?:you|we|they|i) (?!(?:to|and)\\b)\\w+"
            + "|has (?:he|she|it|\(anyones)) (?!(?:all|to|and|the|a|an|its)\\b)\\w+"
            + "|(?:can't|couldn't|shouldn't|aren't|isn't|didn't|won't|haven't|wasn't|doesn't) (?:\(people)) \\w+"
            + ")")
    private static let nameInQuestion = pattern(
        "^(?:[Ii]s|[Ww]as|[Dd]id|[Dd]oes|[Cc]an|[Cc]ould|[Hh]as) (?!I\\b)[A-Z][a-z]+ \(objectFollowers)[a-z]+\\b")

    private static let subjects = "\(people)|\(owners)|this|that|these|those|there|a|an|\(anyones)|people|users"
    /// "what do you", "when can we", "how many people are there", "why is it".
    private static let invertedWh = pattern(
        "^(?:"
            + "(?:what|where|when|why|how|who)(?: else| exactly)? (?:do|does|did|can|could|should|would|will|have|has) (?:\(subjects)) \\w+"
            + "|(?:where|when|why|how)(?:'s| is| are| was| were|'re| am) \\w+"
            + "|what (?:is|was|are|were) (?:it|this|that|these|those|they|he|she|we|you|i) (?!(?:is|was|are|were)\\b)\\w+"
            + "|(?:(?:what|which) (?:time|day|date|version|color|colour|one|kind of \\w+|type of \\w+|sort of \\w+)|how (?:many|much|long|often|far|soon|fast|big|old|hard)(?: (?!(?:\(people)|\(owners)|this|that|these|those|there)\\b)\\w+)?)"
            + " (?:do|does|did|is|are|was|were|can|could|should|would|will|have|has) (?:\(subjects))\\b"
            + "|how (?:(?:many|much) \\w+|many|much|often|long|far|fast|soon) (?:do|does|did) \\w+ \\w+"
            + "|how (?:old|tall|big|fast|long|far|deep|high|heavy|hard|good|bad) (?:is|are|was|were) (?!(?:irrelevant|unclear|important|up|not|beyond|less|more)\\b)\\w+"
            + "|why (?:don't|didn't|doesn't|can't|won't|isn't|aren't|wasn't|shouldn't) (?:\(subjects)) \\w+"
            + "|(?:what|how) about (?:the|this|that|my|our|your|these|those|we|you|if|a|an) \\w+"
            + ")")
    /// "What is …" and "who is …" also open a noun clause ("What is done is done"), so these count
    /// only while no second verb follows.
    private static let plainWh = pattern(#"^(?:(?:what|who)(?: is| was| are| were|'s|'re) (?!(?:new|more|worse|better|best|left)\b)|what happened (?:to|with) )\w+(?: \S+)*$"#)
    private static let secondVerb = pattern(
        #"\b(?:is|was|are|were|isn't|wasn't|aren't|means|meant|matters?|depends?|remains?|will|can|should|would|has|had|makes|makes)\b"#)
    private static let topicVerb = pattern(#"\b(?:matters?|depends?|is (?:the|a|unclear|important|irrelevant|beyond|up to))\b"#)
    /// A new sentence that began without a mark, or a request that is over: a "?" at the very end
    /// would land on the wrong words.
    private static let movedOn = pattern(
        #"\b(?:i think|i guess|i believe|i mean|let me know|let's|i don't know|i'm not sure|i was just|thanks|thank you|cheers|otherwise)\b"#)
    private static let questionLead = pattern(
        #"^(?:(?:okay|ok|and|but|also|well|actually|then|alright|please|sorry|now)[, ] ?)?(?:so[, ] ?(?=(?:can|could|would|will) you (?!too\b|if\b)\w+ \w+))?"#)
    private static let openingGreeting = pattern(
        #"^(hello|hey|hi)((?: (?:there|everyone|everybody|guys|folks|team|all)| (?!I\b)[A-Z][a-z]+)?)(,?) (?=\S)"#, caseSensitive: false)
    private static let capitalizedName = pattern(#"^ [A-Z]"#)

    private static func questionBody(_ sentence: String) -> String {
        // What is quoted counts as one word: a question may be about it, but never comes from it.
        var body = quotation.stringByReplacingMatches(in: sentence, range: whole(sentence), withTemplate: "quoted")
            .replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespaces)
        while let last = body.last, ".!?".contains(last) { body.removeLast() }
        if let greeting = greeting(in: body) { body = String(body.dropFirst(greeting.length)) }
        return body
    }

    private static func greeting(in sentence: String) -> (words: String, paused: Bool, length: Int)? {
        let source = sentence as NSString
        guard let match = openingGreeting.firstMatch(in: sentence, range: whole(sentence)) else { return nil }
        let addressee = source.substring(with: match.range(at: 2))
        // The pattern ignores case for the greeting; a name still has to be written as one.
        let isAddressed = addressees.contains(plain(addressee)) || found(capitalizedName, in: addressee)
        guard addressee.isEmpty || isAddressed else {
            let words = source.substring(with: match.range(at: 1))
            return source.length > match.range(at: 1).length + 1 ? (words, false, match.range(at: 1).length + 1) : nil
        }
        return (source.substring(with: match.range(at: 1)) + addressee, match.range(at: 3).length > 0, match.range.length)
    }

    /// Whether one sentence, with or without its closing mark, can only be a question. A sentence
    /// that might be a statement is not one: a missing "?" costs less than a wrong one.
    static func isDirectQuestion(_ sentence: String) -> Bool {
        let written = questionBody(sentence)
        guard !written.isEmpty, !written.contains("\n") else { return false }
        var body = written
        if let lead = questionLead.firstMatch(in: body.lowercased(), range: whole(body.lowercased())), lead.range.length > 0 {
            body = (body as NSString).substring(from: lead.range.length)
        }
        let lower = body.lowercased()
        let words = lower.split(separator: " ")
        guard (3...30).contains(words.count), !found(movedOn, in: lower) else { return false }
        if found(invertedQuestion, in: lower) || found(nameInQuestion, in: body) { return true }
        if found(invertedWh, in: lower) { return !found(topicVerb, in: words.dropFirst(3).joined(separator: " ")) }
        return found(plainWh, in: lower) && !found(secondVerb, in: words.dropFirst(2).joined(separator: " "))
    }

    // MARK: - The end of a dictation

    private static let questionOpener = pattern(
        #"^(?:(?:what|who|whom|whose|which|where|when|why|how)\b|(?:is|are|was|were|does|did|has)(?:n't)?\b"#
            + #"|(?:can|could|would|will|should|have|had|may|do)(?:n't|'t)? (?:you|we|i|they|he|she|it|this|that|these|those|there|the|my|your|our|his|her|their|anyone|someone|everyone)\b)"#)
    /// "hey sam can you look", "the build is broken can you fix it": a question that began without a
    /// mark in front of it. A period at the end would be wrong, and so might a "?" be.
    private static let questionInside = pattern(#"\S (?:can|could|would|will|do|did|are|have) you\b"#)
    private static let doIt = pattern(#"^(?:do|have) (?:it|this|that|these|those|the|my|your|our|his|her|their)\b"#)
    /// "What I meant was …", "how it works is …": the subject comes first, so it is a statement.
    private static let nounClause = pattern(
        #"^(?:what|how|where|when|why|who|which) (?:i|we|you|they|he|she|it) .*\b(?:is|was|are|were|matters|depends)\b \S"#)
    private static let strandedPreposition = pattern(#"^(?:what|who|where)\b.* (?:for|from|like|about|of)$"#)
    private static let danglingEnd = pattern(
        #"\b(?:the|a|an|my|your|our|their|and|or|but|because|if|whether|than|and then|do you|can you|could you|is|are|was|were|very|really)$"#)
    private static let statementOpener = pattern(
        #"^(?:(?:i|we|you|they|he|she|it)(?:'m|'re|'s|'ve|'ll|'d)? (?!(?:and|or)\b)\S+ \S|(?:that|there|here|let|what)'s \S+ \S"#
            + #"|(?:this|that|these|those|there|the|my|our|your|his|her|their|[\p{L}'-]+) (?:[\p{L}'-]+ ){0,3}(?:is|are|was|were|isn't|aren't|wasn't|weren't|has|have|had|will|won't|can|can't|could|should|would|does|doesn't|didn't|needs|looks|works|seems|keeps) \S"#
            + #"|(?:please |also |then |just )?(?:review|check|fix|add|update|remove|delete|change|move|send|call|ship|deploy|use|try|keep|take|give|set|put|make|open|close|create|write|rename|run|test|build|tell|ask|remind|show|look|find|merge|push|revert|clean|schedule|book|email|text|let) "#
            + #"(?:this|that|these|those|the|it|me|us|them|him|her|my|our|your|a|an|all|sure|at)\b)"#)
    private static let statementLead = pattern(#"^(?:(?:okay|ok|and|but|so|also|then|well|now|yes|yeah|no|actually|maybe)[, ] ?)"#)

    private static func isStatement(_ sentence: String) -> Bool {
        var lower = sentence.replacingOccurrences(of: "’", with: "'").lowercased()
        lower = statementLead.stringByReplacingMatches(in: lower, range: whole(lower), withTemplate: "")
        return found(nounClause, in: lower) || (!found(questionOpener, in: lower) && found(statementOpener, in: lower))
    }

    /// Where the last sentence starts. The dot of "App.swift", "3.5" or "e.g." ends nothing.
    private static let sentenceBreak = pattern(#"[.!?…](?<=[^\s.!?…].)(?<!\b(?:e\.g|i\.e|etc|vs|mr|mrs|ms|dr|prof|st|inc|ltd|a\.m|p\.m|u\.s|u\.k)\.)[.!?…]*["”')]*\s+|\n+"#, caseSensitive: false)

    private static func lastSentence(of text: String) -> String {
        guard let end = sentenceBreak.matches(in: text, range: whole(text)).last else { return text }
        return (text as NSString).substring(from: NSMaxRange(end.range))
    }

    /// Closes a dictation the recognizer left open, and sets off its greeting:
    /// "hello can you hear me" → "hello, can you hear me?", "Review this, tomorrow" → "Review this, tomorrow."
    ///
    /// Only the very end is touched. A command, a path, a URL, a list, an unfinished phrase and
    /// anything that could be read two ways stay open.
    /// - Parameter anyThreeWords: close any three words with a period, as the iPhone's Smart
    ///   Punctuation does. Without it only what is plainly a sentence gets one.
    static func closingSentence(_ input: String, anyThreeWords: Bool = false, period: Bool = true) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = text.last else { return input }
        text = pausingAfterGreeting(text)
        // A list or several paragraphs is laid out on purpose: leave its last line alone.
        guard last.isLetter || last.isNumber || last == "%", !text.contains("\n") else { return text }
        let sentence = lastSentence(of: text)
        let lower = sentence.lowercased().replacingOccurrences(of: "’", with: "'")
        let ending = String(sentence.split(whereSeparator: \.isWhitespace).last ?? "")
        let endsInCode = isLiteralToken(ending)
        guard !looksLikeCommand(sentence), !endsInCode || (anyThreeWords && found(emailAddress, in: ending)) else { return text }

        if !endsInCode, isDirectQuestion(sentence) {
            let open = found(danglingEnd, in: lower) || (endsOpen(text) && !found(strandedPreposition, in: questionBody(lower)))
            return open ? text : text + "?"
        }
        guard period, !endsOpen(text), !found(questionInside, in: lower),
            (anyThreeWords ? text : sentence).split(whereSeparator: \.isWhitespace).count >= 3
        else { return text }
        if anyThreeWords {
            // Opens like a question without being plainly one: neither mark is safe.
            let unsure = found(questionOpener, in: questionBody(lower)) && !found(doIt, in: lower) && !found(nounClause, in: lower)
            return unsure ? text : text + "."
        }
        // "Ship it tomorrow" may be a title or a note to self. A pause or a fourth word makes it a sentence.
        guard sentence.contains(",") || sentence.split(separator: " ").count >= 4 else { return text }
        return isStatement(sentence) && !sentence.split(separator: " ").contains(where: { isLiteralToken($0) }) ? text + "." : text
    }

    /// "Hello can you hear me?" → "Hello, can you hear me?", only in front of a direct question.
    private static func pausingAfterGreeting(_ text: String) -> String {
        guard let greeting = greeting(in: text), !greeting.paused else { return text }
        let rest = String(text.dropFirst(greeting.length))
        let first = sentenceBreak.firstMatch(in: rest, range: whole(rest)).map { (rest as NSString).substring(to: NSMaxRange($0.range)) } ?? rest
        let sentence = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sentence.last != ".", sentence.last != "!", !isLiteralToken(sentence.split(separator: " ").last ?? ""),
            isDirectQuestion(sentence)
        else { return text }
        return greeting.words + ", " + rest
    }

    private static let loneI = pattern(#"(?<![\p{L}\p{N}_.@/'’-])i(?![\p{L}\p{N}_@/'’=\[-]|\.\p{L}| (?:=|<|>|\+|in )|\+)"#)
    private static let shortenedI = pattern(#"(?<![\p{L}\p{N}_.@/'’-])i(['’])(m|ll|ve|d)\b"#)

    /// The pronoun is a capital. A loop variable ("for i in items", "i = 0"), "i.e." and an address are not it.
    static func capitalizingPronoun(_ input: String) -> String {
        let text = editing(loneI, in: input) { _, _ in "I" }
        return editing(shortenedI, in: text) { match, source in "I" + source.substring(with: match.range).dropFirst() }
    }

    // MARK: - Pattern helpers

    private static func pattern(_ source: String, caseSensitive: Bool = true) -> NSRegularExpression {
        try! NSRegularExpression(pattern: source, options: caseSensitive ? [] : [.caseInsensitive])
    }

    private static func whole(_ text: String) -> NSRange { NSRange(text.startIndex..., in: text) }

    private static func found(_ pattern: NSRegularExpression, in text: String) -> Bool {
        pattern.firstMatch(in: text, range: whole(text)) != nil
    }

    private static func plain(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:!?\"“”")))
    }

    private static func upperFirst(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Rewrites every match outside quotation marks and backticks. nil leaves a match alone.
    static func editing(
        _ pattern: NSRegularExpression, in text: String, with replacement: (NSTextCheckingResult, NSString) -> String?
    ) -> String {
        let matches = pattern.matches(in: text, range: whole(text))
        guard !matches.isEmpty else { return text }
        let source = text as NSString
        let quoted = text.contains(where: { "\"“`".contains($0) })
            ? quotation.matches(in: text, range: whole(text)).map(\.range) : []
        let out = NSMutableString(string: text)
        for match in matches.reversed() {
            guard !quoted.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                let new = replacement(match, source)
            else { continue }
            out.replaceCharacters(in: match.range, with: new)
        }
        return out as String
    }
}
