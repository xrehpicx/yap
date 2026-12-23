import Foundation
import NaturalLanguage

/// Cleans up Parakeet's output with plain text rules: spoken commands, filler words, false
/// starts and spoken lists. Parakeet already punctuates, capitalizes and writes most numbers, so
/// this only fixes what it leaves verbatim. It runs in well under a millisecond, where a
/// language model pass would add hundreds.
enum Formatter {
    /// Which groups of passes run. Everything on is what dictation on this Mac always does; a
    /// paired iPhone that sends its audio here may have some of its own switches off. Kept in
    /// step with `YapMacFormatter.Options` on the iPhone.
    struct Options: Equatable, Sendable {
        /// "um", "uh", a filler "like", "you know", and stuttered words.
        var removeFillers = true
        /// False starts, "scratch that", and spoken self-corrections ("at 3, wait no, 4").
        var cleanRestarts = true
        /// Spoken punctuation such as "comma" and "question mark".
        var spokenPunctuation = true
        /// Capitalize the first word of each sentence the edits may have left lowercase.
        var capitalizeSentences = true

        static let all = Options()
    }

    static func format(_ input: String, options: Options = .all) -> String {
        var text = input
        if options.cleanRestarts { text = retractScratchThat(text) }
        if options.spokenPunctuation { text = spokenPunctuation(text) }
        text = lineBreaks(text)
        if options.removeFillers { text = stripFillers(text) }
        text = spokenEmails(text)
        text = spokenCodeNames(text)
        if options.cleanRestarts { text = fragments(text) }
        // "like" goes before the repeats it sat between are looked for: "get a like a response".
        if options.removeFillers { text = fillerLike(text) }
        if options.cleanRestarts {
            text = restarts(text)
            text = sentenceRestarts(text)
            text = prefixRepairs(text)
        }
        if options.removeFillers {
            text = collapseGreetings(text)
            // A repeat inside a quotation is what was said, not a stutter.
            for repeated in [stutters, commaStutters] {
                text = editing(repeated, in: text) { match, source in source.substring(with: match.range(at: 1)) }
            }
        }
        if options.cleanRestarts {
            text = cleanDoubleTo(text)
            // Resolve cued/inline/trailing self-corrections BEFORE fillerWords (which strips trailing ", I mean")
            // and BEFORE full-sentence retraction cues wipe S1 when only a single slot was corrected.
            text = selfCorrections(text)
            text = retractCues(text)
        }
        if options.removeFillers { text = fillerWords(text) }
        text = slashPaths(text)
        text = repairTechHomophones(text)
        text = canonicalBrands(text)
        text = canonicalNames(text)
        text = indefiniteArticles(text)
        text = consistentAcronyms(text)
        text = spokenNumbers(text)
        text = spokenHashNumbers(text)
        text = quantities(text)
        text = list(text)
        text = spokenSeries(text)
        text = announcedSeries(text)
        return tidy(text, capitalize: options.capitalizeSentences)
    }

    /// Returns `true` when `candidate` immediately after `previous` would be collapsed by
    /// `Formatter.stutters` (sharing its exact exclusion list: `"had had"`, `"that that"`,
    /// `"very very"`, numbers, etc.) while NEVER collapsing across sentence-ending punctuation
    /// such as `"this. This"`.
    static func wouldCollapseStutter(previous: String, candidate: String) -> Bool {
        guard !previous.isEmpty, !candidate.isEmpty else { return false }
        // Never collapse across sentence-ending punctuation or line breaks.
        if let last = previous.last, ".!?…\n".contains(last) {
            return false
        }
        // Only guard exact repeated word tokens (ignoring case and outer non-sentence punctuation).
        let prevNorm = StablePrefixConsensus.normalizeToken(previous)
        let candNorm = StablePrefixConsensus.normalizeToken(candidate)
        guard !prevNorm.isEmpty, prevNorm == candNorm else { return false }
        let pair = "\(previous) \(candidate)"
        let collapsed = stutters.stringByReplacingMatches(in: pair, range: pair.fullRange, withTemplate: "$1")
        return collapsed != pair
    }

    /// Lightweight deletion/repair-only pass used by Live Dictation Pause Snap (`>= 0.45 s`
    /// trailing silence) on the currently open sentence only. Runs stutter, filler, restart, and
    /// spoken self-correction cleanup WITHOUT digit/number, list, brand, or paragraph rewrites
    /// (which wait cleanly until key-up).
    static func formatLivePauseSnap(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        let hadTrailingSpace = input.hasSuffix(" ")
        var text = input
        text = retractScratchThat(text)
        text = stripFillers(text)
        text = fragments(text)
        text = fillerLike(text)
        text = restarts(text)
        text = sentenceRestarts(text)
        text = prefixRepairs(text)
        text = stutters.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "$1")
        text = cleanDoubleTo(text)
        text = selfCorrections(text)
        text = retractCues(text)
        text = repairTechHomophones(text)
        text = tidy(text)
        if hadTrailingSpace, !text.isEmpty, !text.hasSuffix(" ") {
            text.append(" ")
        }
        return text
    }

    // MARK: - Deterministic Tech Homophone Repairs

    private static let pseudoSudoSuffixPhrase = regex(
        #"\b(pseudo)(\s+(?:access|password|passwords|command|commands|mode|privilege|privileges|permission|permissions))\b"#
    )
    private static let pseudoSudoPrefixPhrase = regex(
        #"\b(run|with)(\s+)(pseudo)(\s+)(?!(?:code|random|class|classes|element|elements|science|number|numbers)\b)"#
    )

    /// Repairs unambiguous ASR `"pseudo"` → `"sudo"` homophone phrases while preserving capitalization
    /// and never touching genuine `"pseudocode"`, `"pseudo-code"`, `"pseudo random"`, or `"pseudonym"`.
    static func repairTechHomophones(_ input: String) -> String {
        guard input.range(of: "pseudo", options: .caseInsensitive) != nil else { return input }
        var text = input

        func matchedSudoCase(for surface: String) -> String {
            if surface.allSatisfy({ !$0.isLetter || $0.isUppercase }) { return "SUDO" }
            if surface.first?.isUppercase == true { return "Sudo" }
            return "sudo"
        }

        for match in pseudoSudoSuffixPhrase.matches(in: text, range: text.fullRange).reversed() {
            guard let pseudoRange = Range(match.range(at: 1), in: text) else { continue }
            let replacement = matchedSudoCase(for: String(text[pseudoRange]))
            text.replaceSubrange(pseudoRange, with: replacement)
        }

        for match in pseudoSudoPrefixPhrase.matches(in: text, range: text.fullRange).reversed() {
            guard let pseudoRange = Range(match.range(at: 3), in: text) else { continue }
            let replacement = matchedSudoCase(for: String(text[pseudoRange]))
            text.replaceSubrange(pseudoRange, with: replacement)
        }

        return text
    }

    // MARK: - Spoken commands

    private static let scratchThat = regex(#"[,;:]?\s*\b(?:scratch|strike) that\b[.,;:!?]?\s*"#)
    /// Unambiguous spoken sentence-level retraction cues when followed by a replacement clause:
    /// "Ship it today. Wait, no, ship it tomorrow." -> "Ship it tomorrow."
    private static let retractionCue = regex(
        #"(?:(?<=[.!?]\s)|(?<=,\s)|^)\b(?:wait,?\s+no|no,?\s+wait|actually,?\s+no|never\s*mind)\b[.,;:!?]?\s+(?=\S)"#)

    /// "Let's meet at 5, scratch that, let's meet at 6" → "Let's meet at 6". Drops the sentence
    /// (or the clause, when spoken mid-sentence) before the command, or splices a 1–2 token slot.
    private static func retractScratchThat(_ input: String) -> String {
        var text = input
        while let match = scratchThat.firstMatch(in: text, range: text.fullRange),
            let range = Range(match.range, in: text)
        {
            var before = text[..<range.lowerBound]
            // When "Scratch that." is its own sentence, it retracts the previous one.
            while let last = before.last, last.isWhitespace || ",.!?".contains(last) { before.removeLast() }
            let cut = before.lastIndex { ".!?\n".contains($0) }.map { text.index(after: $0) } ?? text.startIndex
            let s1Leading = text[cut..<before.endIndex].prefix(while: { $0 == " " })
            let s1ContentStart = text.index(cut, offsetBy: s1Leading.count)
            let s1Body = String(text[s1ContentStart..<before.endIndex])
            let rest = String(text[range.upperBound...])
            // If `rest` starts with a short 1-2 token slot matching S1 ("Meet at 5, scratch that, 6."), splice it instead of wiping S1.
            let restSentenceEnd = rest.firstIndex(where: { ".!?\n".contains($0) }).map { rest.index(after: $0) } ?? rest.endIndex
            let firstRest = String(rest[..<restSentenceEnd]).trimmingCharacters(in: .whitespaces)
            let restTerm = firstRest.last.map { ".!?".contains($0) ? String($0) : "" } ?? ""
            let restBody = restTerm.isEmpty ? firstRest : String(firstRest.dropLast()).trimmingCharacters(in: .whitespaces)
            let restToks = slotTokenMatches(in: restBody)
            if !s1Body.isEmpty, (1...2).contains(restToks.count),
                let spliced = spliceSlotOrAnchor(
                    s1Body: s1Body, repBody: restBody, s1Term: "", repTerm: restTerm,
                    allowFullSentence: false, isStrongCue: true, requireImmediateTail: false)
            {
                let keptPrefix = String(text[..<s1ContentStart])
                let afterRest = String(rest[restSentenceEnd...])
                text = keptPrefix + spliced + afterRest
                continue
            }
            let kept = String(text[..<cut])
            text = kept.isEmpty || rest.isEmpty ? kept + rest : kept + " " + rest
        }
        return text
    }

    /// Sentence-level hard retraction cues that were not already spliced as slot/phrase repairs:
    /// "Delete the branch. No, wait, rebase it first." -> "Rebase it first."
    private static func retractCues(_ input: String) -> String {
        var text = input
        while let match = retractionCue.firstMatch(in: text, range: text.fullRange),
            let range = Range(match.range, in: text)
        {
            var before = text[..<range.lowerBound]
            while let last = before.last, last.isWhitespace || ",.!?".contains(last) { before.removeLast() }
            guard !before.isEmpty else { break }
            let cut = before.lastIndex { ".!?\n".contains($0) }.map { text.index(after: $0) } ?? text.startIndex
            let kept = String(text[..<cut])
            let rest = String(text[range.upperBound...])
            let capRest = capitalizedFirst(rest)
            text = kept.isEmpty ? capRest : kept + " " + capRest
        }
        return text
    }

    private static let questionMark = regex(#"\s*,?\s*\bquestion mark\b[?.,!]?"#)
    private static let exclamationMark = regex(#"\s*,?\s*\bexclamation (?:mark|point)\b[!.,?]?"#)

    private static func spokenPunctuation(_ text: String) -> String {
        let text = questionMark.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "?")
        return exclamationMark.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "!")
    }

    private static let lineBreak = regex(#"\s*[,;:.]?\s*\bnew (line|paragraph)\b[,;:.]?\s*"#)
    private static let quotedSpan = regex(#"(?:"[^"\n]*"|“[^”\n]*”)"#)

    /// "Dear team, new paragraph, the release slipped, new line, thanks" →
    /// "Dear team,\n\nThe release slipped.\nThanks". Short lines such as greetings and
    /// sign-offs end in a comma, longer ones in a period. Quoted mentions ("new paragraph") stay literal.
    private static func lineBreaks(_ input: String) -> String {
        let quotedRanges = quotedSpan.matches(in: input, range: input.fullRange).map(\.range)
        var text = input
        for match in lineBreak.matches(in: input, range: input.fullRange).reversed() {
            if quotedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                continue
            }
            guard let range = Range(match.range, in: text), let kind = Range(match.range(at: 1), in: text)
            else { continue }
            let breakText = text[kind].lowercased() == "paragraph" ? "\n\n" : "\n"
            let line = text[..<range.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
            var ending = ""
            if let last = line.last, last.isLetter || last.isNumber {
                let words = line.split(separator: " ")
                let hadPeriod = text[range.lowerBound..<kind.lowerBound].contains(".")
                if hadPeriod, let word = words.last, protectedTrailingAbbreviations.contains(word.lowercased() + ".") {
                    // "Dear Dr. new line": the period belongs to the word.
                    ending = "."
                } else if words.count <= 3 {
                    ending = ","
                } else if hadPeriod || !endsOpen(String(line)) {
                    // A period that was there before the command stays, whatever word it follows.
                    ending = "."
                }
            }
            text.replaceSubrange(range, with: ending + breakText)
        }
        return text
    }

    // MARK: - Unfinished phrases

    /// Words that leave a phrase hanging when it stops on them: "It was built by". Only words
    /// that rarely end a sentence: "over", "on", "out", "before" or "her" finish too many of
    /// them ("The meeting is over"). Kept in step with `YapMacFormatter.openEndWords` on the iPhone.
    private static let openEndWords: Set<String> = [
        "and", "or", "but", "nor", "because", "like", "if", "when", "where", "while", "which", "as", "than",
        "whether", "although", "though", "unless", "until", "since",
        "with", "without", "within", "to", "for", "of", "at", "from", "into", "onto", "upon", "by", "about",
        "between", "among", "amongst", "against", "during", "toward", "towards", "beside", "beneath",
        "underneath", "per", "via", "except", "despite",
        "the", "a", "an", "my", "your", "its", "our", "their",
    ]

    /// Words that end a sentence on their own ("See you then", "I think so", "I know that") and
    /// leave it hanging only after one of these: "I can just talk and then".
    private static let openEndPairs: [String: Set<String>] = [
        "then": ["and", "but", "so", "or"], "so": ["and", "but", "or"], "that": ["so", "and", "but"],
    ]

    /// The speaker stopped mid-thought: the last word is one of `openEndWords` or ends one of
    /// `openEndPairs`, and nothing after it ends the sentence. A comma or a dash does not; a
    /// period, a question mark or a closing quote does, and so does the period of an
    /// abbreviation ("etc.").
    static func endsOpen(_ text: String) -> Bool {
        var rest = text[...]
        while let last = rest.last, last.isWhitespace || ",;-–—".contains(last) { rest.removeLast() }
        let words = rest.split(whereSeparator: \.isWhitespace).suffix(2).map { $0.drop { "\"'“‘([".contains($0) } }
        // A capital "A" is a name: "We chose plan A".
        guard let last = words.last, last != "A" else { return false }
        let word = last.lowercased()
        if openEndWords.contains(word) { return true }
        guard words.count == 2, let before = openEndPairs[word] else { return false }
        return before.contains(words[0].trimmingCharacters(in: .punctuationCharacters).lowercased())
    }

    /// `edited` without a closing period the speaker never said: when `original` stops
    /// mid-thought and the edit stops on such a word too, the phrase stays open.
    static func keepingOpenEnd(_ edited: String, of original: String) -> String {
        guard endsOpen(original) else { return edited }
        var open = edited[...]
        while let last = open.last, last.isWhitespace || last == "." || last == "…" { open.removeLast() }
        return endsOpen(String(open)) ? String(open) : edited
    }

    // MARK: - Disfluencies

    private static let fillers = regex(#"(?:,\s*)?(?<![\w'/\\-])(?:u+m+|u+h+m*|e+r+m+|h+m+)\b(?![/\\])(?:[,.](?=\s|$))?"#)
    private static let nonEnglishUmPredecessors: Set<String> = [
        // Portuguese indefinite article "um" and German preposition "um"
        "tenho", "tem", "tinha", "teve", "ter", "com", "para", "por", "como", "mais", "ser", "fazer",
        "preciso", "quero", "era", "foi", "é", "há", "eu", "ele", "ela", "isso", "isto", "esse", "este",
        "sem", "sobre", "entre", "cada", "só", "apenas", "aqui", "ali", "onde",
        "ich", "wir", "es", "geht", "uhr", "bitte", "fragen", "bitten", "geht's",
    ]
    private static let nonEnglishUmDiacritics = CharacterSet(charactersIn: "ãõçáéíóúâêôàäöüßÃÕÇÁÉÍÓÚÂÊÔÀÄÖÜ")

    /// Strips spoken fillers while preserving literal file paths (`/tmp/um/data.txt`), quoted text,
    /// and valid Portuguese/German uses of the word "um" ("Eu tenho um problema.").
    private static func stripFillers(_ input: String) -> String {
        let matches = fillers.matches(in: input, range: input.fullRange)
        guard !matches.isEmpty else { return input }
        let quotedRanges = quotedSpan.matches(in: input, range: input.fullRange).map(\.range)
        let hasDiacritics = input.unicodeScalars.contains { nonEnglishUmDiacritics.contains($0) }
        var text = input
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            if quotedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                continue
            }
            let matched = String(text[range])
            let trimmed = matched.trimmingCharacters(in: CharacterSet(charactersIn: " ,.")).lowercased()
            if trimmed == "um" && !matched.contains(",") && !matched.contains(".") {
                if hasDiacritics { continue }
                let before = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let prevWord = before.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map { $0.lowercased() } ?? ""
                if nonEnglishUmPredecessors.contains(prevWord) { continue }
            }
            text.replaceSubrange(range, with: "")
        }
        return text
    }

    private static let stutters = regex(
        #"\b(?!had\b|that\b|very\b|bye\b|ha\b|no\b|yes\b|so\b|really\b|to\b|zero\b|oh\b|one\b|two\b|three\b|four\b|five\b|six\b|seven\b|eight\b|nine\b|ten\b|eleven\b|twelve\b|thirteen\b|fourteen\b|fifteen\b|sixteen\b|seventeen\b|eighteen\b|nineteen\b|twenty\b|thirty\b|forty\b|fifty\b|sixty\b|seventy\b|eighty\b|ninety\b)([a-z]{2,16}|i|a|i'm|it's)(?:\s+\1)+\b"#)

    /// Comma-split stutters Parakeet punctuates as a pause (`"Write, write the tests"` →
    /// `"Write the tests"`). Only when the clause continues after the repeat, and never for words
    /// people repeat on purpose (`"no, no"`, `"very, very"`, `"wait, wait"`, `"far, far away"`).
    private static let commaStutters = regex(
        #"\b(?!(?:had|that|very|bye|ha|no|yes|so|really|zero|oh|one|two|three|four|five|six|seven|eight|nine|ten|wait|okay|ok|please|go|come|stop|hello|hey|hi|well|right|sure|yeah|yep|nope|now|again|more|never|always|too|much|many|far|long|little|why|what|how|where|when|who|look|listen|hold|slowly|quickly|faster|harder|knock|day|bit|step|over|round|around|out|up|down|away|ever|on|off)\b)([a-z]{2,16}|i)\s*,\s+\1\b(?=\s+[a-z0-9'])"#)

    /// Collapse "to to" only when NOT preceded by a verb/particle that legitimately takes a
    /// prepositional "to" object followed by an infinitive ("talking to to rename", "going to to get").
    private static let doubleTo = regex(#"\bto\s+to\b"#)
    private static let legitimateToPredecessors: Set<String> = [
        "talk", "talks", "talked", "talking", "speak", "speaks", "spoke", "speaking",
        "listen", "listens", "listened", "listening", "reply", "replies", "replied", "replying",
        "respond", "responds", "responded", "responding", "connect", "connected", "connecting",
        "refer", "refers", "referred", "referring", "point", "points", "pointed", "pointing",
        "link", "links", "linked", "linking", "send", "sent", "sending", "write", "wrote", "writing",
        "go", "goes", "went", "going", "come", "came", "coming", "reach", "reaches", "reached", "reaching",
        "out", "up", "back", "over",
    ]

    private static func cleanDoubleTo(_ input: String) -> String {
        var text = input
        let nonInfinitiveNext: Set<String> = ["the", "a", "an", "my", "your", "our", "their", "this", "that", "these", "those", "him", "her", "me", "us", "them"]
        for match in doubleTo.matches(in: input, range: input.fullRange).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let before = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let prevWord = before.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map { $0.lowercased() } ?? ""
            let after = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
            let nextWord = after.split(whereSeparator: { !$0.isLetter && $0 != "'" }).first.map { $0.lowercased() } ?? ""
            // Only keep "to to" when preceded by a prepositional-object verb AND followed by an infinitive verb
            // ("talking to to rename", "going to to get"), never "going to to the store".
            if legitimateToPredecessors.contains(prevWord), !nextWord.isEmpty, !nonInfinitiveNext.contains(nextWord) {
                continue
            }
            let replacement = text[range].first?.isUppercase == true ? "To" : "to"
            text.replaceSubrange(range, with: replacement)
        }
        return text
    }

    /// Word-prefix self-repair: "tangent tangential" -> "tangential", "config configuration" -> "configuration".
    /// Requires both words lowercase, `cur` >= 4 chars, strict prefix of `next`, and the remainder not itself
    /// an inflection or standalone everyday word (so "pass password", "call callbacks", "back backend",
    /// "read README", "type TypeScript", "time timeout" are never corrupted).
    private static func prefixRepairs(_ input: String) -> String {
        let tokens = word.matches(in: input, range: input.fullRange).compactMap { Range($0.range, in: input) }
        var text = input
        for index in tokens.indices.reversed() where index + 1 < tokens.count {
            let cur = input[tokens[index]]
            let next = input[tokens[index + 1]]
            guard cur.count >= 4, next.count >= cur.count + 2,
                input[tokens[index].upperBound..<tokens[index + 1].lowerBound] == " ",
                cur.allSatisfy({ $0.isLowercase }),
                next.allSatisfy({ $0.isLowercase }),
                next.hasPrefix(cur)
            else { continue }
            let suffix = String(next.dropFirst(cur.count))
            // Skip inflections ("work working", "test tests") and real compound words ("pass password", "time timeout").
            if ["s", "es", "ed", "er", "ly", "ing", "al", "ic", "ist", "ism"].contains(suffix) { continue }
            if suffix.count >= 3 && Vocabulary.isEveryday(suffix) { continue }
            // Also skip if `suffix` minus trailing 's' is a real word ("call callbacks" -> "back").
            if suffix.hasSuffix("s") && suffix.count >= 4 && Vocabulary.isEveryday(String(suffix.dropLast())) { continue }
            text.removeSubrange(tokens[index].lowerBound..<tokens[index + 1].lowerBound)
        }
        return text
    }

    // MARK: - False starts

    private static let word = regex(#"[A-Za-z0-9]+(?:['’][A-Za-z]+)*"#)

    /// Every two-letter word and abbreviation worth keeping. Anything else that short, in
    /// lowercase, is the start of a word the speaker abandoned: "th", "ta", "wh".
    private static let twoLetterWords: Set<String> = [
        "ad", "ah", "ai", "am", "an", "as", "at", "ax", "be", "by", "cc", "cd", "ci", "cm", "co", "db", "dc", "do",
        "dr", "eg", "eh", "eu", "ex", "ft", "gb", "go", "ha", "he", "hi", "hm", "hr", "hz", "id", "ie", "if", "in",
        "ip", "is", "it", "js", "kb", "kg", "km", "la", "lb", "ma", "mb", "me", "mg", "ml", "mm", "mr", "ms", "my",
        "no", "ny", "of", "oh", "ok", "on", "or", "os", "ox", "oz", "pa", "pc", "pi", "pm", "pr", "pt", "px", "py",
        "qa", "re", "rs", "sf", "so", "st", "tb", "to", "ts", "tv", "ui", "uk", "um", "uh", "up", "us", "ux", "vm",
        "vs", "we", "ya", "ye", "yo",
    ]

    /// Pure consonant clusters that appear as spoken word cut-offs ("I think th if...").
    /// Two-letter tokens with a vowel (like code-switched "ki", "na", "de", "el", "se", "tu")
    /// or tech abbreviations ("pb", "cn", "li", "vr", "sh") are kept unless they match the prefix
    /// of a following word or sit directly between a repeated phrase.
    private static let cutOffTwoLetterClusters: Set<String> = [
        "th", "wh", "ch", "tr", "cr", "br", "dr", "gr", "fr", "pl", "cl", "fl", "sl",
        "sp", "sc", "sk", "sm", "sn", "sw", "bl", "gl", "wr", "kn",
    ]
    private static let cutOffSyllableStubs: Set<String> = ["ta", "da", "ca", "ba", "fa", "ga", "ka", "pa", "wa"]

    /// Drops the stub of a word the speaker cut off, which Parakeet writes as given:
    /// "so I think th if you give" → "so I think if you give", "to t test alerts" → "to test alerts".
    /// A lone letter goes only when the next word or the one after starts with it, so "plan b"
    /// and "x axis" are safe. Nothing next to a number is touched ("5 km", "v 2").
    private static func fragments(_ input: String) -> String {
        let tokens = word.matches(in: input, range: input.fullRange).compactMap { Range($0.range, in: input) }
        var text = input
        for index in tokens.indices.reversed() where index + 1 < tokens.count {
            let token = input[tokens[index]]
            guard token.count <= 2, token.allSatisfy({ $0.isLowercase }) else { continue }
            // Never delete a file extension (`.sh`, `.py`, `.ts`, `.go`) or path/identifier segment (`/a/`, `-x`).
            if tokens[index].lowerBound > input.startIndex {
                let prevChar = input[input.index(before: tokens[index].lowerBound)]
                if "./-_@".contains(prevChar) { continue }
            }
            let next = input[tokens[index + 1]]
            // Only a space may separate the stub from the word that replaced it.
            guard input[tokens[index].upperBound..<tokens[index + 1].lowerBound] == " ",
                !next.contains(where: \.isNumber), index == 0 || !input[tokens[index - 1]].contains(where: \.isNumber)
            else { continue }
            if token.count == 2 {
                let tokStr = String(token)
                guard !twoLetterWords.contains(tokStr) else { continue }
                let following = [next] + (index + 2 < tokens.count ? [input[tokens[index + 2]]] : [])
                let matchesNextPrefix = following.contains(where: { $0.count > 2 && $0.lowercased().hasPrefix(tokStr) })
                let isConsonantStub = cutOffTwoLetterClusters.contains(tokStr)
                let bridgesRestart: Bool = {
                    guard cutOffSyllableStubs.contains(tokStr), index >= 2, index + 2 < tokens.count else { return false }
                    let nextLow = next.lowercased()
                    let lookbackStart = max(0, index - 6)
                    for prev in lookbackStart..<index where input[tokens[prev]].lowercased() == nextLow {
                        return true
                    }
                    return false
                }()
                guard isConsonantStub || matchesNextPrefix || bridgesRestart else { continue }
            } else {
                guard !"aio".contains(token) else { continue }
                let following = [next] + (index + 2 < tokens.count ? [input[tokens[index + 2]]] : [])
                guard following.contains(where: { $0.count > 2 && $0.lowercased().hasPrefix(token) }) else { continue }
            }
            text.removeSubrange(tokens[index].lowerBound..<tokens[index + 1].lowerBound)
        }
        return text
    }

    private static let alternatives: Set<String> = ["or", "and", "but", "nor", "then", "versus", "not"]
    private static let restartGapWords: Set<String> = [
        "the", "a", "an", "to", "of", "that", "it", "uh", "um", "like",
        "i", "you", "we", "they", "he", "she", "this", "just", "actually", "basically", "well", "so",
    ]
    private static let numberWordSet: Set<String> = Set(digitWords.keys).union(teenWords.keys).union(tensWords.keys)
    /// "The the", "a an": the speaker changed article; the second is the one they meant.
    private static let articleSwitch = regex(#"\b(?:the|a|an)\s+(the|a|an)\b(?=\s+\w)"#)
    /// "you're you just", "it's it keeps", "your you just": the same subject, started twice.
    private static let subjectRestart = regex(
        #"\b(?:(i|you|we|they|he|she|it|that|there)['’](?:m|re|s|ll|d|ve)\s+\1|your\s+(you))\b(?=\s+\w)"#)
    /// "this was this is": the same subject with the verb corrected.
    private static let verbRestart = regex(
        #"\b(i|you|we|they|he|she|it|this|that|there)\s+(?:is|was|are|were|am)\s+(\1\s+(?:is|was|are|were|am))\b"#)

    /// 2-word spoken clause openers that frequently restart an abandoned mid-sentence fragment
    /// ending on a dangling determiner/preposition (e.g. "I think we can use the I think it's...").
    private static let danglingClauseOpeners: Set<String> = [
        "i think", "i want", "i need", "i guess", "i feel", "i hope",
        "we can", "we should", "we need", "we could", "we will",
        "i'm going", "you can", "they can", "it's just",
    ]
    /// Strict subset of trailing function words that cannot grammatically end a clause before
    /// a repeated opener (so parallel clauses like "I think X because I think Y" are never dropped).
    private static let danglingPreOpenerWords: Set<String> = [
        "the", "a", "an", "to", "for", "of", "with", "into", "from", "about",
        "my", "our", "your", "their", "this", "that",
    ]

    // A stranded degree modifier before a repeated subject and verb.
    // Keep adjectives such as “pretty” in “it looks pretty” intact.
    private static let degreeRestart = regex(
        #"\b((?:it|this|that|they|we|you|i)\s+(?:works?|runs?|performs?|functions?|behaves?|responds?|loads?))\s+(?:pretty|really|very|quite)\s+\1(?=\s+(?:\w+ly|well|fine|great|better|worse|fast|slow)\b)"#)

    // An abandoned infinitive followed by a restart with the same subject.
    // Retain the adverb and require the second attempt to continue with a gerund.
    private static let startedRestart = regex(
        #"\b(it|he|she|they|we|you|i|this|that)[ \t]+started[ \t]+(?:just[ \t]+)?(randomly|suddenly|unexpectedly|automatically)[ \t]+start[ \t]+\1[ \t]+just[ \t]+started(?=[ \t]+[a-z]+ing\b)"#)

    // Only expand adjacent counts in an approximate duration. Leave lists, dates,
    // decimals, reversed counts and corrections alone.
    private static let approximateDuration = regex(
        #"\b(for|until|after)[ \t]+(?:a[ \t]+)?solid[ \t]+([a-z]+),[ \t]+([a-z]+)(?=[ \t]+(?:seconds|minutes|hours|days|weeks|months|years)\b)"#)

    /// Keeps the second attempt when the speaker starts a phrase twice:
    /// "you should you should still store it" → "you should still store it",
    /// "enable it for the enable it for the workspace" → "enable it for the workspace",
    /// "I think we can use the I think it's open source" → "I think it's open source".
    /// A run of two or more words said twice in a row is a restart; a 1–2 word gap is allowed
    /// ONLY when every gap word is a short function/disfluency stub (never content words or
    /// clause-separating commas/parentheses, which indicate parallel clauses or lists).
    private static func restarts(_ input: String) -> String {
        var text = degreeRestart.stringByReplacingMatches(in: input, range: input.fullRange, withTemplate: "$1")
        text = startedRestart.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "$1 just $2 started")
        for match in approximateDuration.matches(in: text, range: text.fullRange).reversed() {
            guard let span = Range(match.range, in: text),
                  let first = Range(match.range(at: 2), in: text),
                  let second = Range(match.range(at: 3), in: text),
                  let count = digitWords[text[first].lowercased()], count >= 1,
                  (digitWords[text[second].lowercased()] ?? teenWords[text[second].lowercased()]) == count + 1
            else { continue }
            let phrase = approximateDuration.replacementString(for: match, in: text, offset: 0,
                                                               template: "$1 a solid $2 or $3")
            text.replaceSubrange(span, with: phrase)
        }
        var changed = true
        // Collapsing one restart can bring the halves of another together.
        var passes = 0
        while changed, passes < 4 {
            changed = false
            passes += 1
            let tokens = word.matches(in: text, range: text.fullRange).compactMap { Range($0.range, in: text) }
            let words = tokens.map { text[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
            var removals: [Range<String.Index>] = []
            var index = 0
            search: while index < tokens.count {
                for length in stride(from: min(6, (tokens.count - index) / 2), through: 2, by: -1) {
                    for gap in 0...(length >= 3 ? 2 : 1) {
                        let second = index + length + gap
                        guard second + length <= tokens.count,
                            words[index..<(index + length)] == words[second..<(second + length)],
                            // Any words in the gap between repeats must be short function/disfluency stubs,
                            // never content words ("align the sides of the Popover with the sides of the Chat input").
                            gap == 0 || words[(index + length)..<second].allSatisfy({ restartGapWords.contains($0) }),
                            // "this one or this one first" offers two things, and "on and on and on"
                            // is said on purpose; nothing was abandoned.
                            !words[(index + length)..<second].contains(where: { alternatives.contains($0) }),
                            (length > 2 && gap == 0) || !words[index..<(index + length)].contains(where: { alternatives.contains($0) }),
                            // Counting aloud is not a restart: "one two one two".
                            !words[index..<(index + length)].contains(where: { numberWordSet.contains($0) || $0.first!.isNumber }),
                            // A restart stays within a single unpunctuated clause (never across commas, parens, or quotes).
                            !text[tokens[index].upperBound..<tokens[second + length - 1].lowerBound].contains(where: {
                                ".!?;:,\n()[]\"“”".contains($0)
                            })
                        else { continue }
                        removals.append(tokens[index].lowerBound..<tokens[second].lowerBound)
                        index = second
                        changed = true
                        continue search
                    }
                }
                // Targeted dangling-clause opener restart:
                // "I think we can use the I think it's probably open source" -> "I think it's probably open source"
                if index + 4 < tokens.count {
                    let opener = "\(words[index]) \(words[index + 1])"
                    if danglingClauseOpeners.contains(opener) {
                        for gap in 2...5 {
                            let second = index + 2 + gap
                            guard second + 2 <= tokens.count,
                                words[second] == words[index],
                                words[second + 1] == words[index + 1],
                                danglingPreOpenerWords.contains(words[second - 1]),
                                !words[(index + 2)..<second].contains(where: { alternatives.contains($0) }),
                                !text[tokens[index].upperBound..<tokens[second + 1].lowerBound].contains(where: {
                                    ".!?;:,\n()[]\"“”".contains($0)
                                })
                            else { continue }
                            removals.append(tokens[index].lowerBound..<tokens[second].lowerBound)
                            index = second
                            changed = true
                            continue search
                        }
                    }
                }
                index += 1
            }
            for range in removals.reversed() { text.removeSubrange(range) }
        }
        text = articleSwitch.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "$1")
        text = subjectRestart.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "$1$2")
        return verbRestart.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "$2")
    }

    private static let danglingEndWords: Set<String> = [
        "to", "the", "a", "an", "for", "with", "of", "that", "if", "when", "whether", "about", "into", "from",
        "or", "and", "but", "should", "would", "could", "can", "will", "my", "your", "our", "their", "this",
        "these", "those",
    ]
    private static let emphaticOpeners: Set<String> = [
        "wait", "really", "seriously", "no", "yes", "yeah", "hey", "oh", "wow", "please", "never", "stop", "hold",
    ]
    private static let continuationBlockers: Set<String> = [
        "also", "too", "and", "or", "but", "then", "next", "instead", "either", "plus", "still", "again",
    ]
    private static let trailingContrastBlockers: Set<String> = ["too", "instead", "either"]

    /// High-precision Tier-1 cross-punctuation false-start restarts:
    /// 1) Verbatim strict-prefix restart across `.`, `?`, or `,` ("Fix the crash. Fix the crash that happens...").
    /// 2) Syntactically dangling clause before `.` or `?` followed by a restart sharing its opening
    ///    ("Can you add an option to? Can you add a setting that...").
    private static func sentenceRestarts(_ input: String) -> String {
        var text = input
        var passes = 0
        while passes < 4 {
            passes += 1
            // Split into clause/sentence spans separated by `.`, `?`, `!`, or `,` followed by whitespace.
            struct Span {
                let range: Range<String.Index>
                let words: [String]
                let terminator: Character?
            }
            var spans: [Span] = []
            var segStart = text.startIndex
            var i = text.startIndex
            while i < text.endIndex {
                let ch = text[i]
                if ".!?,;\n".contains(ch) {
                    let next = text.index(after: i)
                    let isBoundary = ch == "\n" || next == text.endIndex || text[next].isWhitespace
                    if isBoundary {
                        let rawSeg = String(text[segStart..<i])
                        let w = word.matches(in: rawSeg, range: rawSeg.fullRange)
                            .compactMap { Range($0.range, in: rawSeg) }
                            .map { rawSeg[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
                        if !w.isEmpty {
                            spans.append(Span(range: segStart..<next, words: w, terminator: ch))
                        }
                        var after = next
                        while after < text.endIndex && text[after] == " " { after = text.index(after: after) }
                        segStart = after
                        i = after
                        continue
                    }
                }
                i = text.index(after: i)
            }
            if segStart < text.endIndex {
                let rawSeg = String(text[segStart..<text.endIndex])
                let w = word.matches(in: rawSeg, range: rawSeg.fullRange)
                    .compactMap { Range($0.range, in: rawSeg) }
                    .map { rawSeg[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
                if !w.isEmpty {
                    spans.append(Span(range: segStart..<text.endIndex, words: w, terminator: nil))
                }
            }
            guard spans.count >= 2 else { break }

            var dropRange: Range<String.Index>?
            var shouldCapitalizeNext = false
            for idx in 0..<(spans.count - 1) {
                let s1 = spans[idx]
                let s2 = spans[idx + 1]
                guard let term = s1.terminator, term != "\n", term != "!", term != ";" else { continue }
                let w1 = s1.words
                let w2 = s2.words
                guard (2...8).contains(w1.count), w2.count > w1.count else { continue }
                if w1.contains(where: { numberWordSet.contains($0) || $0.first?.isNumber == true }) { continue }
                if w1.count <= 2, let first = w1.first, emphaticOpeners.contains(first) { continue }

                // Tier 1a: exact strict-prefix restart across `.`, `?`, or `,` (require >=3 words across `,`).
                let minPrefixLen = term == "," ? 3 : 2
                let isVerbatimPrefix = w1.count >= minPrefixLen && Array(w2.prefix(w1.count)) == w1
                if isVerbatimPrefix {
                    let tail = Array(w2.dropFirst(w1.count))
                    if let firstTail = tail.first, continuationBlockers.contains(firstTail) { continue }
                    if let lastTail = tail.last, trailingContrastBlockers.contains(lastTail) { continue }
                    if tail.count >= 2 && tail.suffix(2) == ["as", "well"] { continue }
                    dropRange = s1.range.lowerBound..<s2.range.lowerBound
                    shouldCapitalizeNext = term != "," || s1.range.lowerBound == text.startIndex
                    break
                }

                // Tier 1b: syntactically dangling clause before `.` or `?` followed by a restart sharing >=2 opening words.
                if (term == "." || term == "?"),
                    let lastW1 = w1.last, danglingEndWords.contains(lastW1),
                    w2.count >= 3,
                    Array(w1.prefix(2)) == Array(w2.prefix(2))
                {
                    let tail = Array(w2.dropFirst(2))
                    if let firstTail = tail.first, continuationBlockers.contains(firstTail) { continue }
                    dropRange = s1.range.lowerBound..<s2.range.lowerBound
                    shouldCapitalizeNext = true
                    break
                }
            }

            guard let drop = dropRange else { break }
            let prefix = String(text[..<drop.lowerBound])
            let suffix = String(text[drop.upperBound...])
            text = prefix + (shouldCapitalizeNext ? capitalizedFirst(suffix) : suffix)
        }
        return text
    }

    // MARK: - Filler words

    private static let like = regex(#"\blike\b"#)
    /// Words after which "like" is the verb or a comparison, not a filler: "feels like",
    /// "I like", "would like", "something like".
    private static let likeKeepers: Set<String> = [
        "feel", "feels", "felt", "feeling", "look", "looks", "looked", "looking", "sound", "sounds", "sounded",
        "sounding", "seem", "seems", "seemed", "taste", "tastes", "smell", "smells", "act", "acts", "acted",
        "behave", "behaves", "work", "works", "worked",
        "i", "you", "we", "they", "people", "don't", "doesn't", "didn't", "do", "does", "did", "would", "wouldn't",
        "i'd", "you'd", "we'd", "they'd", "he'd", "she'd", "will", "i'll", "you'll", "we'll", "they'll", "might",
        "really", "not", "never", "always", "also", "still", "who",
        "something", "anything", "nothing", "everything", "things", "stuff", "someone", "anyone", "everyone",
        "more", "much", "exactly", "kinda", "unlike",
    ]
    private static let likePointers: Set<String> = ["this", "that", "these", "those"]

    /// Verbs that compare: "was like him", "smells almost like coffee".
    private static let comparingVerbs: Set<String> = [
        "am", "is", "are", "was", "were", "be", "been", "being", "isn't", "aren't", "wasn't", "weren't", "ain't",
        "feel", "feels", "felt", "feeling", "look", "looks", "looked", "looking", "sound", "sounds", "sounded",
        "sounding", "seem", "seems", "seemed", "taste", "tastes", "tasted", "smell", "smells", "smelled", "act", "acts",
        "acted", "acting", "behave", "behaves", "behaved", "become", "becomes", "became",
    ]
    /// What may stand between the verb and its "like": "just like", "kind of like", "a lot like".
    private static let likeDegrees: Set<String> = [
        "almost", "just", "nearly", "kind", "sort", "of", "kinda", "sorta", "so", "very", "really", "quite", "rather",
        "pretty", "more", "less", "most", "much", "exactly", "already", "still", "also", "even", "only", "not", "never",
        "always", "a", "lot", "bit", "little", "nothing", "something", "anything", "somewhat", "basically", "totally",
    ]
    /// "Just like her sister" compares without a verb to lean on; "just like open it" does not.
    private static let closeDegrees: Set<String> = ["almost", "just", "nearly", "exactly", "very", "lot", "bit", "little"]
    private static let likePeople: Set<String> = [
        "me", "him", "her", "us", "them", "mine", "hers", "ours", "yours", "theirs", "myself", "himself", "herself",
        "ourselves", "themselves", "yourself",
    ]
    private static let likeDeterminers: Set<String> = [
        "a", "an", "the", "my", "your", "our", "his", "her", "its", "their", "it", "you", "before", "when", "how",
        "what", "one", "any", "every", "all", "no",
    ]
    /// Amounts and states nothing is compared to: "are like five files", "is like ready".
    private static let likeAmounts: Set<String> = [
        "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "fifteen", "twenty",
        "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "half",
        "couple", "few", "dozen",
    ]
    private static let likeStates: Set<String> = [
        "ready", "done", "passing", "finished", "fixed", "broken", "merged", "deployed", "shipped", "live", "up", "down", "working",
        "running", "failing", "stuck", "gone", "complete", "completed", "fine", "good", "bad", "slow", "fast", "late",
        "open", "closed", "empty", "full", "wrong", "right", "crashing", "blocked", "green", "red",
    ]
    private static let likeIntensifiers: Set<String> = ["really", "very", "so", "super", "totally", "completely", "not", "too"]
    /// A state word before one of these, or at an end, is the whole state; before a noun
    /// ("like broken glass") it describes what is compared.
    private static let afterStates: Set<String> = [
        "and", "but", "so", "or", "to", "for", "on", "in", "at", "now", "by", "with", "again", "already", "today", "if",
        "when", "because", "then", "since", "after", "before", "enough", "here", "there", "right", "i", "we", "you",
    ]

    /// "that okay, the user is away": "okay" introducing what someone should understand.
    private static let quotedOkay = regex(
        #"(?<!\b(?:is|was|isn't|wasn't|if|whether|hope|all)\s)\bthat,?\s+okay(?:,\s+(?=\w)|\s+(?=(?:the|it|it's|they|there|there's|we|you|i|i'm|he|she|a|an|this|these|those)\b))"#)
    private static let trailingFiller = regex(#",?\s+basically(?=\s*(?:[.!?]|$))"#)
    /// "So" opening a sentence as a filler. Kept where it carries meaning: "So that…", "So far…",
    /// "So do I", "So what?".
    private static let openingSo = regex(
        #"(?:^\s*|(?<=[.!?] )|(?<=\n))so,?\s+(?!what\s*[?.!]|(?:that|far|long|much|many|be|do|does|did|is|are|was|were|am|can|could|will|would|should|have|has|had)\b)(?=\w)"#)
    private static let casual: [(NSRegularExpression, String)] = [
        (regex(#"\bgonna\b"#), "going to"), (regex(#"\bwanna\b"#), "want to"),
    ]

    /// Takes out words said to hold the floor: "that okay, …", a trailing "I mean" or
    /// "basically", and "So" opening a sentence. "Gonna" and "wanna" are written out.
    private static func fillerWords(_ input: String) -> String {
        var text = quotedOkay.stringByReplacingMatches(in: input, range: input.fullRange, withTemplate: "that ")
        text = trailingFiller.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "")
        text = dropTrailingIMean(text)
        text = openingSo.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "")
        for (pattern, written) in casual {
            for match in pattern.matches(in: text, range: text.fullRange).reversed() {
                guard let range = Range(match.range, in: text) else { continue }
                text.replaceSubrange(range, with: text[range].first!.isUppercase ? capitalizedFirst(written) : written)
            }
        }
        return text
    }

    /// Drops "like" where it is a filler ("it should like be able to", "for like an hour") and
    /// keeps it where it means something: after the words in `likeKeepers`, before "to", before
    /// "this" or "that", before a name ("platforms like Netflix"), at the end of a sentence
    /// ("what does it look like?"), and wherever it compares (see `comparesWithLike`).
    private static func fillerLike(_ input: String) -> String {
        var text = input
        var previousDropped = false
        var firstDropped = input.startIndex
        var edits: [(Range<String.Index>, String)] = []
        let matches = like.matches(in: input, range: input.fullRange).compactMap { Range($0.range, in: input) }
        for range in matches {
            let before = input[..<range.lowerBound]
            let after = input[range.upperBound...]
            let leading = before.reversed().prefix(while: { $0 == " " || $0 == "," })
            let previous = before.dropLast(leading.count).reversed().prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" })
            let previousWord = String(previous.reversed()).lowercased().replacingOccurrences(of: "’", with: "'")
            let opensSentence = before.dropLast(leading.count).last.map { ".!?\n".contains($0) } ?? true
            let trailing = after.prefix(while: { $0 == " " || $0 == "," })
            let rest = after.dropFirst(trailing.count)
            let nextWord = String(rest.prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" }))
            let endsSentence = rest.first.map { ".!?\n".contains($0) } ?? true

            // A "like" just dropped does not vouch for the next one ("like, like I had"): what
            // came before both of them does.
            let repeats = previousDropped && previousWord == "like"
            let afterKeeper = likeKeepers.contains(previousWord) && !repeats
            let isName = nextWord.first?.isUppercase == true && nextWord != "I" && !nextWord.hasPrefix("I'")
                && !nextWord.hasPrefix("I’")
            // "a hook like useEffect", "files like main.swift": what follows is an example, not a filler.
            // An amount ("like $20", "like 5pm") is not.
            let nextToken = String(rest.prefix(while: { !$0.isWhitespace }))
            let isCode = nextToken.first?.isNumber == false && nextToken.contains(where: \.isLetter)
                && !LiteralCodeGuard.exactTokens(in: nextToken).isEmpty
            let keep = endsSentence || afterKeeper || isCode || nextWord.lowercased() == "to"
                || (!opensSentence && (likePointers.contains(nextWord.lowercased()) || isName))
                || comparesWithLike(before: input[..<(repeats ? firstDropped : range.lowerBound)], after: after)
            if !keep, !repeats { firstDropped = range.lowerBound }
            previousDropped = !keep
            guard !keep else { continue }
            // ", like," leaves one comma; otherwise the comma that set the filler off goes with it.
            let commaBefore = leading.contains(",")
            let start = commaBefore ? range.lowerBound : input.index(range.lowerBound, offsetBy: -leading.count)
            let end = input.index(range.upperBound, offsetBy: trailing.count)
            edits.append((start..<end, commaBefore || leading.isEmpty ? "" : " "))
        }
        for (range, replacement) in edits.reversed() { text.replaceSubrange(range, with: replacement) }
        return text
    }

    /// Whether a "like" between these two compares: "was almost like him", "just like her sister",
    /// "it is like a dream". When it could be either, it does, since a filler left in costs less
    /// than a changed meaning.
    private static func comparesWithLike(before: Substring, after: Substring) -> Bool {
        let pausedAfter = after.first(where: { $0 != " " }) == ","
        let pausedBefore = before.last(where: { $0 != " " }) == ","
        // ", like," is said to hold the floor.
        if pausedBefore, pausedAfter { return false }

        let next = after.drop(while: { $0 == " " || $0 == "," }).prefix(while: { !".!?;:\n".contains($0) })
            .split(separator: " ", maxSplits: 3).map(plainWord)
        guard let first = next.first, first != "like" else { return false }
        if likePeople.contains(first), first != "her" || !pausedBefore { return true }
        if first == "you", next.count == 1, !pausedBefore { return true }
        if pausedBefore || first.first?.isNumber == true || first.first == "$" { return false }
        let second = next.count > 1 ? next[1] : ""
        if likeAmounts.contains(first) || (first == "a" && likeAmounts.contains(second)) { return false }
        if likeIntensifiers.contains(first) { return false }
        if likeStates.contains(first), next.count == 1 || afterStates.contains(second) || pauseFollows(first, in: after) {
            return false
        }

        let clause = before.suffix(120).split(whereSeparator: { ".!?;\n,".contains($0) }).last ?? ""
        var words = before.last.map { ".!?;\n".contains($0) } == true ? [] : clause.split(separator: " ").map(plainWord)
        var close = false
        while let last = words.last, likeDegrees.contains(last) {
            close = close || closeDegrees.contains(last)
            words.removeLast()
        }
        if close, likeDeterminers.contains(first) { return true }
        guard let anchor = words.last else { return false }
        // "There is like a bug" only says there is one.
        let subject = words.dropLast().last ?? ""
        if ["there's", "here's"].contains(anchor) || ["there", "here"].contains(subject) { return false }
        if comparingVerbs.contains(anchor) { return true }
        if ["'s", "'re", "'m"].contains(where: anchor.hasSuffix), anchor != "let's" { return true }
        // "What is it like when it rains"
        if let what = words.lastIndex(where: { ["what", "what's"].contains($0) }), words.count - what <= 5,
           words[what] == "what's" || (what + 1 < words.count && comparingVerbs.contains(words[what + 1]))
        {
            return ["when", "in", "on", "at", "with", "for", "there", "here", "now", "after", "before", "working"].contains(first)
        }
        return false
    }

    private static func plainWord(_ piece: Substring) -> String {
        piece.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: CharacterSet(charactersIn: ",\"“”()"))
    }

    private static func pauseFollows(_ word: String, in text: Substring) -> Bool {
        let rest = text.drop(while: { $0 == " " || $0 == "," }).dropFirst(word.count)
        return rest.first == ","
    }

    // MARK: - Self-corrections, slash paths, articles, acronym consistency

    /// Matches explicit "not <retracted phrase>" retractions both WITH and WITHOUT "I mean":
    /// - "Please sync and update the, not sync, I mean just update the proxy." -> "Please just update the proxy."
    /// - "We should ship Friday, no not Friday, Monday." -> "We should ship Monday."
    /// - "Update App.swift, not App.swift, Updater.swift." -> "Update Updater.swift."
    /// - "Check season three, no not season three, season two." -> "Check season two."
    /// Only fires when `<retracted phrase>` literally occurred earlier in the same (or immediately prior) clause,
    /// so contrasts like "Send it to John, not Sarah." and "We use Docker, not Podman." are NEVER touched.
    private static let notXRetractionRegex = regex(
        #"(?:[.,;:]\s*|\s+)(?:(?:no|sorry|wait|actually)[,;:\s]+)?\bnot\s+([A-Za-z0-9$][A-Za-z0-9._'%-]*(?:\s+[A-Za-z0-9$][A-Za-z0-9._'%-]*){0,2})(?:[,;:]\s*(?:(?:i mean|i meant|actually|sorry|but)[,;:\s]+)?|\s+(?:i mean|i meant)[,;:\s]+)"#)
    /// Require NO comma after "I mean" so parenthetical filler ("It's fine, I mean, really,") is never mistaken for a correction.
    private static let wordIMeanWord = regex(#"\b([A-Za-z][A-Za-z0-9'-]{1,24}),\s+i mean\s+([A-Za-z][A-Za-z0-9'-]{1,24}),(?=\s)"#)
    /// Trailing cue after a short replacement: "Let's meet at 3. 4, I mean.", "Send it to John. Sarah, I mean."
    private static let trailingCueRegex = regex(
        #"([.!?]\s+|,\s+)((?:[^.!?,;\n]|\.(?=[A-Za-z0-9])){1,44}?)(?:,\s*|\s+)\b(?:i mean|i meant|sorry|actually)\b([.!?]?)(?=\s|$)"#)
    /// Inline mid-sentence parenthetical slot correction:
    /// "Can you send it to John, sorry, Sarah, before standup?" -> "Can you send it to Sarah before standup?"
    /// "Set the timeout to 5 seconds, actually 15 seconds, so it doesn't flake." -> "Set the timeout to 15 seconds so it doesn't flake."
    private static let inlineCueRegex = regex(
        #",\s+(?:no,?\s+wait|wait,?\s+no|actually,?\s+no|i meant|i mean|my bad|or rather|sorry|actually|wait|no)\b(?:,\s*|\s+)((?:(?:let's\s+)?make it\s+)?(?:[^.!?,;\n]|\.(?=[A-Za-z0-9])){1,44}?)(,\s+)"#)
    /// Sentence- or clause-end cued corrections across all natural spoken repair cues.
    /// Optional 1-word stumble (group 2) is scoped ONLY to `i mean` / `i meant` ("In I mean season two...")
    /// so multi-word cues like `no wait` or `wait no` are never mis-parsed as stumble + cue.
    private static let cuedCorrectionRegex = regex(
        #"([.!?]\s+|,\s+)(?:(?:([A-Za-z']{1,12})\s+)?(i meant|i mean)|(no,?\s+wait|wait,?\s+no|actually,?\s+no|my bad|or rather|never\s*mind|let's make it|make it|sorry|actually|wait|no))\b(,\s*|\s+)([^.!?\n]+(?:\.[A-Za-z0-9]+[^.!?\n]*)*[.!?]?)"#)
    /// Starts with another correction cue (used to keep the comma between chained inline repairs).
    private static let startsWithCueRegex = regex(
        #"^(?:no,?\s+wait|wait,?\s+no|actually,?\s+no|i meant|i mean|my bad|or rather|sorry|actually|wait|no)\b"#)
    /// Optional lead-in phrase after a cue ("Actually, make it 5." -> "5").
    private static let makeItLeadRegex = regex(#"^(?:let's\s+make\s+it|make\s+it|let's\s+do)\s+"#)
    /// Atomic slot tokenizer keeping code filenames (`App.swift`), money (`$50`), percents (`20%`),
    /// clock times (`3:30`), attached units (`4pm`, `10ms`), and slash routes (`/pricing`) whole.
    private static let slotToken = regex(
        #"\$[0-9]+(?:\.[0-9]+)?|[0-9]+(?::[0-9]{2})?(?:%|[A-Za-z]{1,4})?|/[A-Za-z0-9._-]+|[A-Za-z][A-Za-z0-9_-]*\.[A-Za-z0-9]{1,8}|[A-Za-z0-9]+(?:['’][A-Za-z]+)*"#)

    private static let iMeanStumbleWords: Set<String> = [
        "in", "on", "at", "to", "for", "of", "the", "a", "an", "or", "no", "wait", "sorry", "well",
        "is", "are", "was", "were", "do", "did", "does", "can", "could", "i", "we", "you", "it",
    ]
    private static let iMeanStopWords: Set<String> = [
        "the", "a", "an", "in", "on", "at", "to", "for", "of", "with", "by", "from", "is", "are", "was", "were",
        "be", "been", "being", "it", "this", "that", "there", "here", "and", "or", "but", "if", "so", "as",
        "i", "you", "we", "they", "he", "she", "my", "your", "our", "their", "do", "does", "did", "can", "could",
        "will", "would", "should", "have", "has", "had",
    ]
    private static let strongCues: Set<String> = [
        "i mean", "i meant", "no wait", "no, wait", "wait no", "wait, no",
        "actually no", "actually, no", "my bad", "or rather", "never mind", "nevermind",
    ]
    private static let slotOnlyCues: Set<String> = ["make it", "let's make it"]
    private static let weekdaySet: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]
    private static let monthSet: Set<String> = [
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
    ]
    private static let relativeTimeSet: Set<String> = [
        "today", "tomorrow", "yesterday", "tonight", "morning", "afternoon", "evening", "night", "noon", "midnight",
    ]
    private static let colorSet: Set<String> = [
        "red", "orange", "yellow", "green", "blue", "purple", "violet", "pink", "brown", "black", "white",
        "gray", "grey", "cyan", "teal", "magenta", "indigo", "gold", "silver", "amber", "emerald", "crimson",
        "navy", "beige",
    ]
    private static let directionSet: Set<String> = [
        "left", "right", "top", "bottom", "up", "down", "center", "middle", "above", "below",
        "inside", "outside", "horizontal", "vertical",
    ]
    private static let sizeSet: Set<String> = [
        "tiny", "small", "medium", "large", "huge", "xs", "sm", "md", "lg", "xl",
    ]
    private static let envSet: Set<String> = [
        "local", "dev", "development", "staging", "stage", "preview", "canary", "beta", "alpha",
        "prod", "production", "remote",
    ]
    private static let themeSet: Set<String> = ["light", "dark", "system"]
    private static let httpMethodSet: Set<String> = ["get", "post", "put", "patch", "delete"]
    private static let boolToggleSet: Set<String> = [
        "true", "false", "on", "off", "enabled", "disabled", "public", "private",
        "open", "closed", "ascending", "descending", "asc", "desc",
    ]
    private static let slotOrdinalWords: Set<String> = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "eleventh", "twelfth",
    ]
    private static let nonProperWords: Set<String> = [
        "i", "thanks", "thank", "yes", "no", "yeah", "yep", "nope", "okay", "ok", "sure", "great", "good",
        "fine", "cool", "nice", "done", "right", "maybe", "probably", "honestly", "really", "actually",
        "basically", "anyway", "please", "sorry", "wait", "never", "always", "here", "there", "now", "later",
        "soon", "first", "then", "next", "also", "too", "well", "still", "just", "this", "that", "these",
        "those", "what", "when", "where", "why", "how", "who", "which", "the", "a", "an", "my", "our", "your",
        "his", "her", "its", "their", "he", "she", "we", "they", "you", "it", "let", "let's", "can", "could",
        "would", "should", "will", "do", "does", "did", "is", "are", "was", "were", "have", "has", "had",
        "not", "but", "and", "or", "so", "if", "in", "on", "at", "to", "for", "from", "with", "of", "by", "as",
        "about", "into", "before", "after", "once", "make", "send", "open", "check", "ship", "set", "update",
        "move", "change", "use", "call", "book", "meet", "run", "build", "test", "fix", "add", "delete",
        "remove", "create", "start", "stop", "privately", "seriously", "mostly",
    ]
    private static let unitFamilyMap: [String: String] = [
        "ms": "time", "millisecond": "time", "milliseconds": "time",
        "s": "time", "sec": "time", "secs": "time", "second": "time", "seconds": "time",
        "min": "time", "mins": "time", "minute": "time", "minutes": "time",
        "hr": "time", "hrs": "time", "hour": "time", "hours": "time",
        "day": "time", "days": "time", "week": "time", "weeks": "time",
        "month": "time", "months": "time", "year": "time", "years": "time",
        "am": "meridiem", "pm": "meridiem", "a.m": "meridiem", "p.m": "meridiem",
        "b": "bytes", "byte": "bytes", "bytes": "bytes", "kb": "bytes", "mb": "bytes", "gb": "bytes", "tb": "bytes",
        "px": "css", "pixel": "css", "pixels": "css", "em": "css", "rem": "css", "pt": "css",
        "mm": "len", "cm": "len", "m": "len", "meter": "len", "meters": "len", "km": "len",
        "ft": "len", "foot": "len", "feet": "len", "mi": "len", "mile": "len", "miles": "len",
        "oz": "mass", "lb": "mass", "lbs": "mass", "pound": "mass", "pounds": "mass", "g": "mass", "kg": "mass",
        "dollar": "money", "dollars": "money", "buck": "money", "bucks": "money",
        "cent": "money", "cents": "money", "euro": "money", "euros": "money",
        "percent": "percent",
        "time": "count", "times": "count", "item": "count", "items": "count", "user": "count", "users": "count",
        "request": "count", "requests": "count", "retry": "count", "retries": "count",
        "thread": "count", "threads": "count", "worker": "count", "workers": "count",
        "token": "count", "tokens": "count", "line": "count", "lines": "count",
        "page": "count", "pages": "count", "step": "count", "steps": "count",
        "person": "count", "people": "count",
    ]
    private static let codeFileExts: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go", "rb", "java", "kt",
        "c", "h", "cpp", "hpp", "json", "jsonl", "yaml", "yml", "toml", "md", "mdx", "sh", "zsh",
        "bash", "css", "scss", "html", "sql", "env", "plist", "dmg", "txt", "csv", "xml", "vue",
        "svelte", "prisma", "graphql", "proto", "lock",
    ]

    // Two very similar consecutive gerunds in one verb slot, followed by an object.
    // Keep the second attempt. Never infer a repair from sound alone, a list or quoted tokens.
    private static let adjacentGerunds = regex(
        #"\b(?:of|by|for|about|without|before|after|from)[ \t]+([a-z]{3,12})ing[ \t]+([a-z]{3,12})ing(?=[ \t]+(?:me|us|you|them|him|her|it)\b)"#)

    private static func repairGerundRestarts(_ input: String) -> String {
        var text = input
        for match in adjacentGerunds.matches(in: input, range: input.fullRange).reversed() {
            guard let first = Range(match.range(at: 1), in: input),
                  let second = Range(match.range(at: 2), in: input) else { continue }
            let a = input[first], b = input[second]
            guard a == a.lowercased(), b == b.lowercased(), a.first == b.first, a != b,
                  a.count == b.count, zip(a, b).filter({ $0 != $1 }).count == 1,
                  let removal = Range(NSRange(location: match.range(at: 1).location,
                      length: match.range(at: 2).location - match.range(at: 1).location), in: text)
            else { continue }
            text.removeSubrange(removal)
        }
        return text
    }

    private static func selfCorrections(_ input: String) -> String {
        var text = repairGerundRestarts(notXRetraction(input))
        // Immediate single-word name/term correction: "Keel, I mean Klee, is..." -> "Klee is..."
        // Only fires when BOTH words are capitalized or phonetically/orthographically close,
        // and preserves `second`'s own capitalization unless at sentence start.
        for match in wordIMeanWord.matches(in: text, range: text.fullRange).reversed() {
            guard let fullRange = Range(match.range, in: text),
                let firstRange = Range(match.range(at: 1), in: text),
                let secondRange = Range(match.range(at: 2), in: text)
            else { continue }
            let first = String(text[firstRange])
            let second = String(text[secondRange])
            let nonCorrections: Set<String> = ["yeah", "yes", "no", "well", "okay", "ok", "so", "but", "and", "like", "actually", "honestly", "really", "seriously", "mostly", "privately"]
            if nonCorrections.contains(first.lowercased()) || nonCorrections.contains(second.lowercased()) { continue }
            let bothCapitalized = first.first?.isUppercase == true && second.first?.isUppercase == true
            let closeSpelling = Vocabulary.similarity(Array(first.lowercased().utf8), Array(second.lowercased().utf8)) >= 0.50
                || Vocabulary.soundKey(first) == Vocabulary.soundKey(second)
            guard bothCapitalized || closeSpelling else { continue }
            let atSentenceStart = fullRange.lowerBound == text.startIndex
                || text[..<fullRange.lowerBound].trimmingCharacters(in: .whitespaces).last.map { ".!?\n".contains($0) } == true
            let replacement = atSentenceStart ? capitalizedFirst(second) : second
            text.replaceSubrange(fullRange, with: replacement)
        }
        text = trailingCueSlotRepair(text)
        text = inlineCueSlotRepair(text)
        text = cuedSlotRepair(text)
        return text
    }

    /// Finds the start of the sentence containing `end`, ignoring dots inside filenames (`App.swift`),
    /// version numbers (`v0.1.5`), and decimals (`3.5`).
    private static func sentenceStart(before end: String.Index, in text: String, includeSemicolon: Bool = false) -> String.Index {
        guard end > text.startIndex else { return text.startIndex }
        var i = text.index(before: end)
        while true {
            let ch = text[i]
            if ch == "\n" || (includeSemicolon && ch == ";") {
                return text.index(after: i)
            }
            if ch == "." || ch == "!" || ch == "?" {
                let next = text.index(after: i)
                if next >= end || text[next].isWhitespace {
                    return next
                }
            }
            if i == text.startIndex { break }
            i = text.index(before: i)
        }
        return text.startIndex
    }

    private static func notXRetraction(_ input: String) -> String {
        var text = input
        var searchStart = text.startIndex
        var passes = 0
        while passes < 8, searchStart < text.endIndex {
            passes += 1
            let searchRange = NSRange(searchStart..<text.endIndex, in: text)
            guard let match = notXRetractionRegex.firstMatch(in: text, range: searchRange),
                let fullRange = Range(match.range, in: text),
                let retractedRange = Range(match.range(at: 1), in: text)
            else { break }

            let retractedPhrase = String(text[retractedRange]).trimmingCharacters(in: .whitespaces)
            let before = text[..<fullRange.lowerBound]
            let matchedLeadingChar = text[fullRange].first
            let crossesPeriod = matchedLeadingChar.map { ".!?".contains($0) } ?? false

            // Look back within the current clause (or immediately preceding sentence when separated by `.!?`),
            // capped to 90 chars and never crossing `, and `.
            let clauseStart: String.Index
            if crossesPeriod {
                var trimmedBefore = before
                while let last = trimmedBefore.last, last.isWhitespace || ".!?".contains(last) {
                    trimmedBefore.removeLast()
                }
                clauseStart = sentenceStart(before: trimmedBefore.endIndex, in: text, includeSemicolon: true)
            } else {
                clauseStart = sentenceStart(before: fullRange.lowerBound, in: text, includeSemicolon: true)
            }
            let maxLookbackStart = text.index(fullRange.lowerBound, offsetBy: -90, limitedBy: clauseStart) ?? clauseStart
            let windowStart = max(clauseStart, maxLookbackStart)
            let window = text[windowStart..<fullRange.lowerBound]
            if window.lowercased().contains(", and ") {
                searchStart = fullRange.upperBound
                continue
            }

            let escaped = NSRegularExpression.escapedPattern(for: retractedPhrase)
            let pattern = "(?<![A-Za-z0-9_])" + escaped + "(?![A-Za-z0-9_])"
            if let backRegex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                let backMatch = backRegex.matches(in: String(window), range: NSRange(location: 0, length: window.utf16.count)).last
            {
                let cutOffset = backMatch.range.location
                let cutIndex = text.utf16.index(windowStart, offsetBy: cutOffset)
                let prefixBeforeCut = text[windowStart..<cutIndex]
                let startCut: String.Index
                if prefixBeforeCut.lowercased().hasSuffix("not ") {
                    startCut = text.index(cutIndex, offsetBy: -4)
                } else {
                    startCut = cutIndex
                }
                let atSentenceStart = startCut == text.startIndex
                    || text[..<startCut].trimmingCharacters(in: .whitespaces).last.map { ".!?\n".contains($0) } == true
                let rest = String(text[fullRange.upperBound...])
                let fixedRest = atSentenceStart ? capitalizedFirst(rest) : rest
                let prefix = String(text[..<startCut])
                text = prefix + fixedRest
                searchStart = text.index(text.startIndex, offsetBy: prefix.count)
            } else {
                searchStart = fullRange.upperBound
            }
        }
        return text
    }

    private static func trailingCueSlotRepair(_ input: String) -> String {
        var text = input
        var passes = 0
        while passes < 6 {
            passes += 1
            var applied = false
            for match in trailingCueRegex.matches(in: text, range: text.fullRange) {
                guard let fullRange = Range(match.range, in: text),
                    let sepRange = Range(match.range(at: 1), in: text),
                    let repRange = Range(match.range(at: 2), in: text),
                    let termRange = Range(match.range(at: 3), in: text)
                else { continue }

                let sep = String(text[sepRange])
                let isCommaSep = sep.first == ","
                let s1Start = sentenceStart(before: sepRange.lowerBound, in: text)
                let leadingSpaces = text[s1Start..<sepRange.lowerBound].prefix(while: { $0 == " " })
                let s1ContentStart = text.index(s1Start, offsetBy: leadingSpaces.count)
                let s1Body = String(text[s1ContentStart..<sepRange.lowerBound])
                if isCommaSep, s1Body.lowercased().contains(", and ") || s1Body.lowercased().contains(", not ") { continue }

                let repBody = String(text[repRange]).trimmingCharacters(in: .whitespaces)
                let repToks = slotTokenMatches(in: repBody)
                guard (1...4).contains(repToks.count) else { continue }
                // "That's wrong. That's what I mean." corrects nothing.
                if iMeanCompletes(repBody) { continue }
                let s1Term = isCommaSep ? "" : String(sep.prefix(1))
                let repTerm = String(text[termRange])

                if let spliced = spliceSlotOrAnchor(
                    s1Body: s1Body, repBody: repBody, s1Term: s1Term, repTerm: repTerm,
                    allowFullSentence: false, isStrongCue: true, requireImmediateTail: false)
                {
                    text.replaceSubrange(s1ContentStart..<fullRange.upperBound, with: spliced)
                    applied = true
                    break
                }
            }
            if !applied { break }
        }
        return text
    }

    private static func inlineCueSlotRepair(_ input: String) -> String {
        var text = input
        var passes = 0
        while passes < 6 {
            passes += 1
            var applied = false
            for match in inlineCueRegex.matches(in: text, range: text.fullRange) {
                guard let fullRange = Range(match.range, in: text),
                    let repRange = Range(match.range(at: 1), in: text),
                    let closeCommaRange = Range(match.range(at: 2), in: text)
                else { continue }

                let s1Start = sentenceStart(before: fullRange.lowerBound, in: text)
                let leadingSpaces = text[s1Start..<fullRange.lowerBound].prefix(while: { $0 == " " })
                let s1ContentStart = text.index(s1Start, offsetBy: leadingSpaces.count)
                let s1Body = String(text[s1ContentStart..<fullRange.lowerBound])
                if s1Body.lowercased().contains(", and ") || s1Body.lowercased().contains(", not ") { continue }

                var repBody = String(text[repRange]).trimmingCharacters(in: .whitespaces)
                repBody = makeItLeadRegex.stringByReplacingMatches(in: repBody, range: repBody.fullRange, withTemplate: "")
                    .trimmingCharacters(in: .whitespaces)
                let repToks = slotTokenMatches(in: repBody)
                guard (1...4).contains(repToks.count) else { continue }

                if let spliced = spliceSlotOrAnchor(
                    s1Body: s1Body, repBody: repBody, s1Term: "", repTerm: "",
                    allowFullSentence: false, isStrongCue: false, requireImmediateTail: true)
                {
                    let afterClose = String(text[closeCommaRange.upperBound...])
                    let nextIsCue = startsWithCueRegex.firstMatch(in: afterClose, range: afterClose.fullRange) != nil
                    let joiner = nextIsCue ? String(text[closeCommaRange]) : " "
                    text.replaceSubrange(s1ContentStart..<fullRange.upperBound, with: spliced + joiner)
                    applied = true
                    break
                }
            }
            if !applied { break }
        }
        return text
    }

    /// Handles cued sentence, phrase, and slot self-corrections across all natural spoken repair cues:
    /// `I mean`, `I meant`, `sorry`, `actually`, `wait`, `no`, `no wait`, `wait no`, `actually no`,
    /// `my bad`, `or rather`, `never mind`, and slot-only `make it`.
    private static func cuedSlotRepair(_ input: String) -> String {
        var text = input
        var passes = 0
        while passes < 6 {
            passes += 1
            var applied = false
            for match in cuedCorrectionRegex.matches(in: text, range: text.fullRange) {
                guard let fullRange = Range(match.range, in: text),
                    let sepRange = Range(match.range(at: 1), in: text),
                    let cueRange = Range(match.range(at: 3), in: text) ?? Range(match.range(at: 4), in: text),
                    let afterCueRange = Range(match.range(at: 5), in: text),
                    let repRange = Range(match.range(at: 6), in: text)
                else { continue }

                let sep = String(text[sepRange])
                let isCommaSep = sep.first == ","
                let cueLower = String(text[cueRange]).lowercased()
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                let isStrong = strongCues.contains(cueLower)
                let isSlotOnly = slotOnlyCues.contains(cueLower)
                let afterCue = String(text[afterCueRange])

                // Locate the immediately preceding sentence S1 (ignoring dots inside filenames/versions/decimals).
                let s1Start = sentenceStart(before: sepRange.lowerBound, in: text)
                let leadingSpaces = text[s1Start..<sepRange.lowerBound].prefix(while: { $0 == " " })
                let s1ContentStart = text.index(s1Start, offsetBy: leadingSpaces.count)
                let s1Body = String(text[s1ContentStart..<sepRange.lowerBound])
                if isCommaSep, s1Body.lowercased().contains(", and ") || s1Body.lowercased().contains(", not ") { continue }

                let tok1 = slotTokenMatches(in: s1Body)
                let w1 = tok1.map { s1Body[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
                guard w1.count >= 2, w1.count <= 28 else { continue }

                // Optional 1-word stumble before "I mean" / "I meant" ("In I mean season two in Chainsaw Man?").
                if match.range(at: 2).location != NSNotFound, let stRange = Range(match.range(at: 2), in: text) {
                    let stumble = text[stRange].lowercased()
                    if !iMeanStumbleWords.contains(stumble) && !w1.contains(stumble) { continue }
                    if iMeanCompletes(stumble) { continue }
                }

                let rawRep = String(text[repRange]).trimmingCharacters(in: .whitespaces)
                // "We went to Paris. I mean to say hi." goes on; it takes nothing back.
                if cueLower == "i mean" || cueLower == "i meant", iMeanTakesObject(rawRep) { continue }
                let repTerm: String = rawRep.last.map({ ".!?".contains($0) ? String($0) : "" }) ?? ""
                var repBody = repTerm.isEmpty ? rawRep : String(rawRep.dropLast()).trimmingCharacters(in: .whitespaces)

                // Strip optional "make it " / "let's make it " lead-in after a correction cue ("Actually, make it 5.").
                let strippedMakeIt = makeItLeadRegex.stringByReplacingMatches(in: repBody, range: repBody.fullRange, withTemplate: "")
                    .trimmingCharacters(in: .whitespaces)
                let usedMakeItLead = strippedMakeIt.count < repBody.count && !strippedMakeIt.isEmpty
                if usedMakeItLead { repBody = strippedMakeIt }

                let tokR = slotTokenMatches(in: repBody)
                guard (1...14).contains(tokR.count) else { continue }

                // Never treat parenthetical ", I mean, <multi-word discourse>" as a full-sentence correction.
                if isCommaSep && afterCue.contains(",") && cueLower == "i mean" && tokR.count > 2 {
                    // Unless it says the same noun phrase again, more exactly, article and all:
                    // "The reaction, I mean, the re rendering of the reaction."
                    if let spliced = spliceRestatedNounPhrase(s1Body: s1Body, repBody: repBody, term: repTerm) {
                        text.replaceSubrange(s1ContentStart..<fullRange.upperBound, with: spliced)
                        applied = true
                        break
                    }
                    continue
                }
                // For moderate cues with a comma before & after (", sorry, ..."), disallow full-sentence replacement
                // when repBody itself contains commas ("It's fine, I mean, really, it's fine.").
                let allowFullSentence = !isSlotOnly && !usedMakeItLead && !(isCommaSep && repBody.contains(","))

                let s1Term: String = isCommaSep ? "" : String(sep.prefix(1))
                // Guard yes/no question answered with bare "No, ..." ("Did John go? No, Sarah went.").
                if s1Term == "?" && cueLower == "no" && tokR.count >= 2 && !isStrong {
                    // Only allow explicit anchor/multi-token slot repairs, not general full-sentence replacement.
                    if let spliced = spliceSlotOrAnchor(
                        s1Body: s1Body, repBody: repBody, s1Term: s1Term, repTerm: repTerm,
                        allowFullSentence: false, isStrongCue: false, requireImmediateTail: false)
                    {
                        text.replaceSubrange(s1ContentStart..<fullRange.upperBound, with: spliced)
                        applied = true
                        break
                    }
                    continue
                }

                if let spliced = spliceSlotOrAnchor(
                    s1Body: s1Body, repBody: repBody, s1Term: s1Term, repTerm: repTerm,
                    allowFullSentence: allowFullSentence, isStrongCue: isStrong, requireImmediateTail: false)
                {
                    text.replaceSubrange(s1ContentStart..<fullRange.upperBound, with: spliced)
                    applied = true
                    break
                }
            }
            if !applied { break }
        }
        return text
    }

    private static func slotTokenMatches(in s: String) -> [Range<String.Index>] {
        slotToken.matches(in: s, range: s.fullRange).compactMap { Range($0.range, in: s) }
    }

    /// Words that open a noun phrase. A correction that starts with the one its target started with
    /// replaces that one, so the splice never leaves two ("The the re rendering").
    private static let nounPhraseOpeners: Set<String> = [
        "the", "a", "an", "this", "that", "these", "those", "my", "your", "our", "his", "her", "their", "its",
    ]

    private static let restatementLinks: Set<String> = [
        "of", "for", "in", "on", "to", "from", "with", "about", "at", "by", "inside", "behind", "around", "under",
    ]

    /// "X, I mean, Y" where Y is X's noun phrase said again in full: the same opening article and the
    /// same closing noun, with the missing words between them. "The reaction, I mean, the re rendering
    /// of the reaction." becomes "The re rendering of the reaction." Discourse that merely starts with
    /// the same article ("I like the dog, I mean, the dog is loud.") does not end on that noun, and is
    /// left alone.
    private static func spliceRestatedNounPhrase(s1Body: String, repBody: String, term: String) -> String? {
        guard !repBody.contains(",") else { return nil }
        let tok1 = slotTokenMatches(in: s1Body)
        let tokR = slotTokenMatches(in: repBody)
        let w1 = tok1.map { s1Body[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
        let wR = tokR.map { repBody[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
        guard (3...8).contains(wR.count), let opener = wR.first, nounPhraseOpeners.contains(opener),
            let start = w1.lastIndex(of: opener)
        else { return nil }
        let phrase = Array(w1[start...])
        guard (2...4).contains(phrase.count), wR.count > phrase.count, let noun = phrase.last, noun == wR.last,
            noun.count >= 3, !iMeanStopWords.contains(noun),
            // Nothing follows the phrase in what was said first: it is what the cue corrects.
            s1Body[tok1[tok1.count - 1].upperBound...].allSatisfy({ $0.isWhitespace })
        else { return nil }
        // Where the whole phrase comes back at the end, it must hang off a preposition ("the re rendering
        // of the reaction"). After a verb it is the object of a new sentence ("the neighbor fed the dog").
        if wR.count > phrase.count + 1, Array(wR.suffix(phrase.count)) == phrase,
            !restatementLinks.contains(wR[wR.count - phrase.count - 1])
        {
            return nil
        }
        let before = String(s1Body[..<tok1[start].lowerBound])
        return before + (start == 0 ? capitalizedFirst(repBody) : repBody) + term
    }

    private static let duplicatedOpener = regex(
        #"\b(the|a|an|this|these|those|my|your|our|his|their|its)[ \t]+\1\b"#)

    /// Drops the second of two identical articles that a deletion pushed together. The neural cleanup
    /// passes delete words without rejoining what is left: "The reaction, I mean, the re rendering"
    /// loses "reaction, I mean," and comes back as "The the re rendering". Only a pair that was not
    /// already in `original` is collapsed, so nothing the speaker doubled on purpose is touched.
    static func collapseSpliceDuplicates(_ text: String, original: String) -> String {
        let matches = duplicatedOpener.matches(in: text, range: text.fullRange)
        guard !matches.isEmpty else { return text }
        var available: [String: Int] = [:]
        for match in duplicatedOpener.matches(in: original, range: original.fullRange) {
            guard let word = Range(match.range(at: 1), in: original) else { continue }
            available[original[word].lowercased(), default: 0] += 1
        }
        var output = text
        // Left to right decides which pairs were already there; the edits are then made right to left.
        var doomed: [Range<String.Index>] = []
        for match in matches {
            guard let whole = Range(match.range, in: text), let word = Range(match.range(at: 1), in: text)
            else { continue }
            let key = text[word].lowercased()
            if let left = available[key], left > 0 {
                available[key] = left - 1
                continue
            }
            doomed.append(word.upperBound..<whole.upperBound)
        }
        for range in doomed.reversed() { output.removeSubrange(range) }
        return output
    }

    private static func isNumericSlot(_ raw: String) -> Bool {
        let low = raw.lowercased()
        if raw.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," }) && raw.contains(where: \.isNumber) { return true }
        if numberWordSet.contains(low) || slotOrdinalWords.contains(low) { return true }
        // Ordinals like 1st, 2nd, 3rd, 4th
        if low.count >= 3, low.first?.isNumber == true,
            ["st", "nd", "rd", "th"].contains(where: { low.hasSuffix($0) }),
            low.dropLast(2).allSatisfy(\.isNumber)
        { return true }
        return false
    }

    private static func isClockTimeSlot(_ raw: String) -> Bool {
        let low = raw.lowercased()
        if low.contains(":"), let colon = low.firstIndex(of: ":") {
            let h = low[..<colon]
            let m = low[low.index(after: colon)...]
            return !h.isEmpty && h.allSatisfy(\.isNumber) && m.count >= 2 && m.prefix(2).allSatisfy(\.isNumber)
        }
        if low.hasSuffix("am") || low.hasSuffix("pm") {
            let num = low.dropLast(2)
            return !num.isEmpty && num.allSatisfy(\.isNumber)
        }
        return false
    }

    private static func isMoneySlot(_ raw: String) -> Bool {
        raw.hasPrefix("$") && raw.count >= 2 && raw.dropFirst().contains(where: \.isNumber)
    }

    private static func isPercentSlot(_ raw: String) -> Bool {
        raw.hasSuffix("%") && raw.count >= 2 && raw.dropLast().contains(where: \.isNumber)
    }

    private static func isVersionSlot(_ raw: String) -> Bool {
        let low = raw.lowercased()
        guard low.hasPrefix("v"), low.count >= 2, low.dropFirst().first?.isNumber == true else { return false }
        return low.dropFirst().allSatisfy { $0.isNumber || $0 == "." }
    }

    private static func isCodeFilenameSlot(_ raw: String) -> Bool {
        guard let dot = raw.lastIndex(of: "."), dot > raw.startIndex else { return false }
        let ext = String(raw[raw.index(after: dot)...]).lowercased()
        return codeFileExts.contains(ext)
    }

    private static func isSlashRouteSlot(_ raw: String) -> Bool {
        raw.hasPrefix("/") && raw.count >= 2
    }

    private static func attachedNumberUnitFamily(_ raw: String) -> String? {
        let low = raw.lowercased()
        guard low.first?.isNumber == true else { return nil }
        let unit = String(low.drop(while: { $0.isNumber || $0 == "." }))
        guard !unit.isEmpty else { return nil }
        return unitFamilyMap[unit]
    }

    private static func semanticGroup(of lower: String) -> String? {
        if weekdaySet.contains(lower) { return "weekday" }
        if monthSet.contains(lower) { return "month" }
        if colorSet.contains(lower) { return "color" }
        if directionSet.contains(lower) { return "direction" }
        if sizeSet.contains(lower) { return "size" }
        if envSet.contains(lower) { return "env" }
        if themeSet.contains(lower) { return "theme" }
        if httpMethodSet.contains(lower) { return "http" }
        if boolToggleSet.contains(lower) { return "bool" }
        if relativeTimeSet.contains(lower) { return "reltime" }
        return nil
    }

    private static func isProperEntity(_ raw: String, indexInSentence: Int, requireNonSentenceStart: Bool) -> Bool {
        guard let first = raw.first, first.isUppercase else { return false }
        let low = raw.lowercased().replacingOccurrences(of: "’", with: "'")
        if low == "i" || low.hasPrefix("i'") { return false }
        if nonProperWords.contains(low) || semanticGroup(of: low) != nil { return false }
        if requireNonSentenceStart && indexInSentence == 0 && Vocabulary.isEveryday(raw) { return false }
        return true
    }

    private static func isSameSingleTokenCategory(oldWord: String, oldIndex: Int, newWord: String) -> Bool {
        let oldLow = oldWord.lowercased().replacingOccurrences(of: "’", with: "'")
        let newLow = newWord.lowercased().replacingOccurrences(of: "’", with: "'")
        guard oldLow != newLow else { return false }
        if isNumericSlot(oldWord) && isNumericSlot(newWord) { return true }
        if isClockTimeSlot(oldWord) && isClockTimeSlot(newWord) { return true }
        if isMoneySlot(oldWord) && isMoneySlot(newWord) { return true }
        if isPercentSlot(oldWord) && isPercentSlot(newWord) { return true }
        if isVersionSlot(oldWord) && isVersionSlot(newWord) { return true }
        if isCodeFilenameSlot(oldWord) && isCodeFilenameSlot(newWord) { return true }
        if isSlashRouteSlot(oldWord) && isSlashRouteSlot(newWord) { return true }
        if let f1 = attachedNumberUnitFamily(oldWord), let f2 = attachedNumberUnitFamily(newWord), f1 == f2 { return true }
        if let g1 = semanticGroup(of: oldLow), let g2 = semanticGroup(of: newLow), g1 == g2 { return true }
        if isProperEntity(oldWord, indexInSentence: oldIndex, requireNonSentenceStart: true),
            isProperEntity(newWord, indexInSentence: 1, requireNonSentenceStart: false)
        { return true }
        return false
    }

    private static func isSameMultiTokenCategory(oldSlice: [String], newSlice: [String]) -> Bool {
        guard oldSlice.count == newSlice.count else { return false }
        let oLow = oldSlice.map { $0.lowercased() }
        let nLow = newSlice.map { $0.lowercased() }
        guard oLow != nLow else { return false }
        switch oldSlice.count {
        case 2:
            // [num, unit/meridiem] e.g. "3 PM" <-> "4 PM", "10 seconds" <-> "30 seconds", "5 GB" <-> "10 GB"
            if isNumericSlot(oldSlice[0]) && isNumericSlot(newSlice[0]) {
                if let f1 = unitFamilyMap[oLow[1]], let f2 = unitFamilyMap[nLow[1]], f1 == f2 { return true }
                if oLow[1] == nLow[1] && !iMeanStopWords.contains(oLow[1]) { return true }
            }
            // [month, day] e.g. "March 5" <-> "April 6"
            if monthSet.contains(oLow[0]) && monthSet.contains(nLow[0])
                && isNumericSlot(oldSlice[1]) && isNumericSlot(newSlice[1])
            { return true }
            // [weekday, relativeTime] e.g. "Tuesday morning" <-> "Wednesday afternoon"
            if weekdaySet.contains(oLow[0]) && weekdaySet.contains(nLow[0])
                && relativeTimeSet.contains(oLow[1]) && relativeTimeSet.contains(nLow[1])
            { return true }
            return false
        case 3:
            // [weekday, "at", time/num] e.g. "Tuesday at 3" <-> "Wednesday at 4"
            if weekdaySet.contains(oLow[0]) && weekdaySet.contains(nLow[0])
                && oLow[1] == "at" && nLow[1] == "at"
                && (isNumericSlot(oldSlice[2]) || isClockTimeSlot(oldSlice[2]))
                && (isNumericSlot(newSlice[2]) || isClockTimeSlot(newSlice[2]))
            { return true }
            return false
        case 4:
            // [weekday, "at", num, meridiem] e.g. "Tuesday at 3 PM" <-> "Wednesday at 4 PM"
            if weekdaySet.contains(oLow[0]) && weekdaySet.contains(nLow[0])
                && oLow[1] == "at" && nLow[1] == "at"
                && isNumericSlot(oldSlice[2]) && isNumericSlot(newSlice[2])
                && unitFamilyMap[oLow[3]] == "meridiem" && unitFamilyMap[nLow[3]] == "meridiem"
            { return true }
            return false
        default:
            return false
        }
    }

    private static func spliceSlotOrAnchor(
        s1Body: String,
        repBody: String,
        s1Term: String,
        repTerm: String,
        allowFullSentence: Bool,
        isStrongCue: Bool,
        requireImmediateTail: Bool
    ) -> String? {
        let tok1 = slotTokenMatches(in: s1Body)
        let tokR = slotTokenMatches(in: repBody)
        guard tok1.count >= 2, (1...14).contains(tokR.count) else { return nil }
        let raw1 = tok1.map { String(s1Body[$0]) }
        let rawR = tokR.map { String(repBody[$0]) }
        let w1 = raw1.map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }
        let wR = rawR.map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }

        // Never treat an explicit additive follow-up ("Wait, did we notarize v0.1.5 too?", "Actually, also check...") as a replacement.
        if let firstR = wR.first, ["also", "and", "but", "so", "plus", "then", "next"].contains(firstR) { return nil }
        if let lastR = wR.last, ["too", "instead", "either"].contains(lastR) { return nil }
        if wR.count >= 2 && wR.suffix(2) == ["as", "well"] { return nil }

        let finalTerm: String = (s1Term == "?" || s1Term == "!") ? s1Term : (!repTerm.isEmpty ? repTerm : s1Term)

        // Strategy 1: Full-sentence replacement (shared opening OR >=50% content overlap at similar/longer length).
        if allowFullSentence && !requireImmediateTail, wR.count >= 2, w1.count >= 2, w1 != wR {
            let sameOpening = (wR.count >= 3 && w1.count >= 3 && Array(wR.prefix(2)) == Array(w1.prefix(2)))
                || (w1.count == 2 && wR.count == 2 && wR[0] == w1[0])
            let c1 = Set(w1.filter { !iMeanStopWords.contains($0) })
            let cR = Set(wR.filter { !iMeanStopWords.contains($0) })
            let sharedContent = c1.intersection(cR).count
            let highOverlap = wR.count >= w1.count - 1 && c1.count >= 2
                && Double(sharedContent) / Double(c1.count) >= 0.5
                && (sharedContent >= 2 || (isStrongCue && c1.count == 2 && sharedContent >= 1))
            if sameOpening || highOverlap {
                return capitalizedFirst(repBody) + finalTerm
            }
        }

        // Strategy 2a: Shared left + right anchor splice inside S1
        // ("Is there [season three in Chainsaw Man]? In I mean [season two in Chainsaw Man]?").
        if !requireImmediateTail, wR.count >= 2 {
            var bestSpan: (Int, Int)?
            var bestScore = 0
            for i in 1..<w1.count where w1[i] == wR[0] {
                for k in stride(from: min(wR.count - 1, w1.count - i - 1), through: 1, by: -1) {
                    let suffixR = Array(wR.suffix(k))
                    for j in (i + k + 1)...w1.count {
                        if Array(w1[(j - k)..<j]) == suffixR,
                            abs((j - i) - wR.count) <= 2,
                            Array(w1[i..<j]) != wR
                        {
                            let score = k + 1
                            if score > bestScore {
                                bestScore = score
                                bestSpan = (i, j)
                            }
                            break
                        }
                    }
                }
            }
            if let (i, j) = bestSpan {
                let beforeAnchor = String(s1Body[..<tok1[i].lowerBound])
                let afterAnchor = String(s1Body[tok1[j - 1].upperBound...])
                return beforeAnchor + repBody + afterAnchor + finalTerm
            }
        }

        // Strategy 2b: Shared right anchor (k >= 2 words, e.g. "Let's meet on Tuesday at 5. I mean Wednesday at 5.").
        if wR.count >= 3 {
            let maxK = wR.count - 1
            for k in stride(from: maxK, through: 2, by: -1) {
                let suffixR = Array(wR.suffix(k))
                let leadLen = wR.count - k
                let minJ = requireImmediateTail ? w1.count : (k + leadLen)
                guard minJ <= w1.count else { continue }
                for j in stride(from: w1.count, through: minJ, by: -1) {
                    if Array(w1[(j - k)..<j]) == suffixR {
                        let startIdx = j - k - leadLen
                        if startIdx >= 0, Array(w1[startIdx..<j]) != wR {
                            let beforeAnchor = String(s1Body[..<tok1[startIdx].lowerBound])
                            let afterAnchor = String(s1Body[tok1[j - 1].upperBound...])
                            let repFixed = startIdx == 0 ? capitalizedFirst(repBody) : repBody
                            return beforeAnchor + repFixed + afterAnchor + finalTerm
                        }
                    }
                }
            }
        }

        // Strategy 2c: Shared left content-word anchor
        // ("Is there season three in Chainsaw Man? I mean season two.", "Check line 42. Sorry, line 52.",
        //  "We should use Redis. Actually, no, use SQLite.").
        if (2...4).contains(wR.count), wR[0].count >= 3, !iMeanStopWords.contains(wR[0]) {
            if requireImmediateTail {
                let startIdx = w1.count - wR.count
                if startIdx >= 0, w1[startIdx] == wR[0], Array(w1[startIdx..<w1.count]) != wR {
                    let beforeAnchor = String(s1Body[..<tok1[startIdx].lowerBound])
                    let repFixed = startIdx == 0 ? capitalizedFirst(repBody) : repBody
                    return beforeAnchor + repFixed + finalTerm
                }
            } else if let i = w1.indices.last(where: { $0 + wR.count <= w1.count && w1[$0] == wR[0] }),
                Array(w1[i..<(i + wR.count)]) != wR
            {
                let beforeAnchor = String(s1Body[..<tok1[i].lowerBound])
                let afterAnchor = String(s1Body[tok1[i + wR.count - 1].upperBound...])
                let repFixed = i == 0 ? capitalizedFirst(repBody) : repBody
                return beforeAnchor + repFixed + afterAnchor + finalTerm
            }
        }

        // Strategy 2d: Repeated trailing prepositional phrase after a strong cue
        // ("change the color indicators for users, I mean for speakers that I've configured."
        //  -> "change the color indicators for speakers that I've configured.").
        let repairPrepositions: Set<String> = [
            "for", "to", "in", "on", "at", "with", "from", "by", "about",
            "into", "over", "under", "through", "after", "before", "without",
        ]
        if isStrongCue, (2...10).contains(wR.count), w1.count >= 2, repairPrepositions.contains(wR[0]) {
            let searchLo = max(1, w1.count - 4)
            let searchHi = w1.count - 2
            if searchLo <= searchHi,
                let i = (searchLo...searchHi).last(where: { w1[$0] == wR[0] }),
                w1[i + 1] != wR[1]
            {
                let beforeAnchor = String(s1Body[..<tok1[i].lowerBound])
                return beforeAnchor + repBody + finalTerm
            }
        }

        // Strategy 3: Multi-token same-category pattern splice
        // ("3 PM" <-> "4 PM", "10 seconds" <-> "30 seconds", "5 GB" <-> "10 GB", "Tuesday at 3" <-> "Wednesday at 4").
        if (2...4).contains(wR.count), w1.count >= wR.count {
            let startCandidates: [Int] = requireImmediateTail
                ? [w1.count - wR.count]
                : Array(stride(from: w1.count - wR.count, through: 0, by: -1))
            for i in startCandidates {
                let oldSlice = Array(raw1[i..<(i + wR.count)])
                if isSameMultiTokenCategory(oldSlice: oldSlice, newSlice: rawR) {
                    let beforeSpan = String(s1Body[..<tok1[i].lowerBound])
                    let afterSpan = String(s1Body[tok1[i + wR.count - 1].upperBound...])
                    let repFixed = i == 0 ? capitalizedFirst(repBody) : repBody
                    return beforeSpan + repFixed + afterSpan + finalTerm
                }
            }
        }

        // Strategy 4: Single-token same-category slot splice
        // ("Meet me at 5. I mean 6.", "Send it to John. Sorry, Sarah.",
        //  "Let's meet on Tuesday in the conference room. I mean Wednesday.",
        //  "Update the button to blue, no, orange, in the settings header.").
        if wR.count == 1, let newTok = tokR.first {
            let newWord = String(repBody[newTok])
            let indicesToCheck: [Int] = requireImmediateTail
                ? [tok1.count - 1]
                : Array(stride(from: tok1.count - 1, through: 0, by: -1))
            for i in indicesToCheck {
                let oldWord = raw1[i]
                if isSameSingleTokenCategory(oldWord: oldWord, oldIndex: i, newWord: newWord) {
                    let beforeSlot = String(s1Body[..<tok1[i].lowerBound])
                    let afterSlot = String(s1Body[tok1[i].upperBound...])
                    // Match casing for lowercase domain slots when S1's slot was lowercase ("blue" -> "orange", not "Orange").
                    let replacement: String
                    if i == 0 {
                        replacement = capitalizedFirst(newWord)
                    } else if oldWord.first?.isLowercase == true && semanticGroup(of: newWord.lowercased()) != nil {
                        replacement = newWord.lowercased()
                    } else {
                        replacement = newWord
                    }
                    return beforeSlot + replacement + afterSlot + finalTerm
                }
            }
        }

        return nil
    }

    // MARK: - Spoken email addresses

    private static let emailTLDs = "com|org|net|io|ai|app|dev|co|me|how|edu|gov|in|uk|so|gg|xyz|sh|tech|email|ca|de|fr|au"
    private static let webmailDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com",
        "yahoo.com", "icloud.com", "me.com", "proton.me", "protonmail.com", "hey.com", "fastmail.com",
    ]
    private static let explicitEmailCueWords: Set<String> = [
        "email", "mail", "address", "cc", "bcc", "mailto", "contact",
    ]
    /// Never allow whitespace after a literal `.` in domains so two sentences
    /// ("Let's meet at five. So I can show you.", "We started at 9. In the morning...") can NEVER form an email!
    private static let spokenEmailRegex = regex(
        #"(?:^|(?<=[ \t(\["':,]))([A-Za-z0-9._+-]+(?:[ \t]+(?:(?:dot|underscore|dash|hyphen|plus)[ \t]+)?[A-Za-z0-9._+-]+){0,5})[ \t]+(at|@)[ \t]+([A-Za-z0-9-]+(?:(?:\.(?!\s)|[ \t]+\bdot\b[ \t]+)[A-Za-z0-9-]+)*(?:\.(?!\s)|[ \t]+\bdot\b[ \t]+)(?:"# + emailTLDs + #"))\b"#)
    /// What every spoken address has in it, looked for first because the pattern above is slow to fail.
    private static let emailAt = regex(#"[ \t](?:at|@)[ \t]"#)
    private static let emailBoundaryWords: Set<String> = [
        "my", "your", "his", "her", "their", "our", "the", "a", "an", "is", "was", "are", "be", "am", "i", "i'm", "we", "we're", "you", "you're", "they", "they're",
        "email", "address", "mail", "to", "from", "for", "of", "on", "in", "at", "with", "by",
        "send", "sent", "contact", "reach", "use", "using", "try", "check", "checking", "add", "cc", "bcc",
        "reply", "and", "or", "it", "it's", "that", "this", "here", "me", "him", "them", "like",
        "find", "see", "visit", "read", "hosted", "available", "live", "docs", "documentation",
        "shop", "buy", "order", "browse", "look", "looking", "meet", "meeting", "work", "works", "working",
        "team", "office", "headquarters", "people", "folks", "everyone", "someone", "anyone", "stay", "go", "going", "come", "coming",
    ]

    /// Assembles spoken email addresses:
    /// "Raj.fps 2000 at gmail.com." -> "raj.fps2000@gmail.com"
    /// "My email is john dot doe at company dot io." -> "My email is john.doe@company.io."
    /// Does NOT turn ordinary prose ("I am at apple.com", "shop at amazon.com", "team at Linear dot app") into an email.
    private static func spokenEmails(_ input: String) -> String {
        var text = input
        let mayHoldEmail = emailAt.firstMatch(in: input, range: input.fullRange) != nil
        for match in mayHoldEmail ? spokenEmailRegex.matches(in: text, range: text.fullRange).reversed() : [] {
            guard let fullRange = Range(match.range, in: text),
                let localRange = Range(match.range(at: 1), in: text),
                let atRange = Range(match.range(at: 2), in: text),
                let domainRange = Range(match.range(at: 3), in: text)
            else { continue }

            let rawLocal = String(text[localRange])
            let rawParts = rawLocal.split(separator: " ").map(String.init)
            var keepFrom = rawParts.count
            var idx = rawParts.count - 1
            while idx >= 0 {
                let tok = rawParts[idx]
                let lower = tok.lowercased()
                let isJoiner = ["dot", "underscore", "dash", "hyphen", "plus"].contains(lower)
                if isJoiner {
                    if idx > 0 && !emailBoundaryWords.contains(rawParts[idx - 1].lowercased()) {
                        keepFrom = idx
                        idx -= 1
                        continue
                    }
                    break
                }
                if emailBoundaryWords.contains(lower) { break }
                if keepFrom < rawParts.count {
                    let nextIsJoiner = ["dot", "underscore", "dash", "hyphen", "plus"].contains(rawParts[keepFrom].lowercased())
                    let nextIsDigits = rawParts[keepFrom].allSatisfy(\.isNumber)
                    let curHasSep = tok.contains(".") || tok.contains("_") || tok.contains("-")
                    guard nextIsJoiner || nextIsDigits || curHasSep else { break }
                }
                keepFrom = idx
                idx -= 1
            }
            guard keepFrom < rawParts.count else { continue }

            let prefixWords = rawParts[..<keepFrom].joined(separator: " ")
            let localParts = Array(rawParts[keepFrom...])
            var local = ""
            var i = 0
            while i < localParts.count {
                let part = localParts[i]
                let lower = part.lowercased()
                switch lower {
                case "dot": local += "."
                case "underscore": local += "_"
                case "dash", "hyphen": local += "-"
                case "plus": local += "+"
                default:
                    let cleaned = (i < localParts.count - 1 && part.hasSuffix(".")) ? String(part.dropLast()) : part
                    local += cleaned.lowercased()
                }
                i += 1
            }
            guard !local.isEmpty, local.first != ".", local.last != ".", !local.contains("..") else { continue }

            // Replace ONLY `.` or standalone word `dot` as domain label separators (never inside `dotfiles` or `godot`!).
            let domain = String(text[domainRange])
                .replacingOccurrences(of: #"\s*\.\s*|\s+\bdot\b\s+"#, with: ".", options: [.regularExpression, .caseInsensitive])
                .lowercased()
            guard !domain.hasPrefix("."), !domain.hasSuffix("."), !domain.contains("..") else { continue }

            // Require clear email evidence when "at" (not "@") is used so prose like
            // "I am at apple.com", "meet Sarah at google.com", "shop at amazon.com" is NEVER turned into an email.
            let isExplicitAt = text[atRange] == "@"
            let hasLocalStructure = localParts.count > 1 || local.contains(".") || local.contains("_")
                || local.contains("-") || local.contains("+") || local.contains(where: \.isNumber)
            let isWebmail = webmailDomains.contains(domain)
            let isStandalone = prefixWords.isEmpty && fullRange.lowerBound == text.startIndex
                && text[fullRange.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ".!?, \n")).isEmpty
            // Look back up to 5 words for an explicit email cue ("email", "mail", "address", "cc", "bcc", "send ... to").
            let contextBefore = (text[..<fullRange.lowerBound] + " " + prefixWords)
                .split(whereSeparator: { !$0.isLetter })
                .suffix(5)
                .map { $0.lowercased() }
            let hasExplicitCue = contextBefore.contains(where: { explicitEmailCueWords.contains($0) })
            let isSingleLetterSendTo = local.count == 1 && local.first?.isLetter == true
                && contextBefore.contains("to")
                && (contextBefore.contains("send") || contextBefore.contains("write") || contextBefore.contains("reply"))
            guard isExplicitAt || hasLocalStructure || isWebmail || isStandalone || hasExplicitCue || isSingleLetterSendTo else { continue }

            let email = "\(local)@\(domain)"
            let replacement = prefixWords.isEmpty ? email : "\(prefixWords) \(email)"
            text.replaceSubrange(fullRange, with: replacement)
        }
        // If the entire dictation is just a standalone email address ("raj.fps2000@gmail.com."), drop the trailing period.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("."),
            !trimmed.contains(" "),
            trimmed.contains("@"),
            trimmed.filter({ $0 == "@" }).count == 1
        {
            text = String(trimmed.dropLast())
        }
        return text
    }

    // MARK: - Canonical split tech brand names

    private static let brandPatterns: [(NSRegularExpression, String)] = [
        (regex(#"\bopen[ \t]+ai\b(?!\s+(?:conference|conferences|session|sessions|meeting|meetings|event|events|tab|tabs|window|windows|file|files|doc|docs|panel|panels|models?)\b)"#), "OpenAI"),
        (regex(#"\bopen[ \t]+router\b(?!\s+(?:config|settings|page|tab|port|ports|admin)\b)"#), "OpenRouter"),
        (regex(#"\bgit[ \t]+hub\b"#), "GitHub"),
        (regex(#"\bgit[ \t]+lab\b"#), "GitLab"),
        (regex(#"\bchat[ \t]+gpt\b"#), "ChatGPT"),
        (regex(#"\btype[ \t]+script\b"#), "TypeScript"),
        (regex(#"\bjava[ \t]+script\b"#), "JavaScript"),
        (regex(#"\byou[ \t]+tube\b"#), "YouTube"),
        (regex(#"\bwhats[ \t]+app\b"#), "WhatsApp"),
        (regex(#"(?<!\b(?:i|we|they|he|she|it|is|was|are|were|been|being|get|gets|got)[ \t])\blinked[ \t]+in\b(?![ \t]+(?:the|a|an|this|that|my|our|your|his|her|their|to|with|from|here|there)\b)"#), "LinkedIn"),
        (regex(#"\bmac[ \t]+os\b"#), "macOS"),
        (regex(#"(?<!\b(?:a|very|super|really|pretty|more|too)[ \t])\bfast[ \t]+api\b"#), "FastAPI"),
        (regex(#"\bcloud[ \t]+flare\b"#), "Cloudflare"),
        (regex(#"\bpost[ \t]+hog\b"#), "PostHog"),
        (regex(#"\blang[ \t]+chain\b"#), "LangChain"),
        (regex(#"\btan[ \t]+stack\b"#), "TanStack"),
        (regex(#"\bsupa[ \t]+base\b"#), "Supabase"),
        (regex(#"\bnext[ \t]+js\b"#), "Next.js"),
        (regex(#"\bnode[ \t]+js\b"#), "Node.js"),
    ]

    /// The first word of every pattern above: without one there is nothing to look for.
    private static let brandOpening = regex(
        #"\b(?:open|git|chat|type|java|you|whats|linked|mac|fast|cloud|post|lang|tan|supa|next|node)[ \t]"#)

    private static func canonicalBrands(_ input: String) -> String {
        guard brandOpening.firstMatch(in: input, range: input.fullRange) != nil else { return input }
        var text = input
        for (pattern, canonical) in brandPatterns {
            text = pattern.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: canonical)
        }
        return text
    }

    /// "the slash pricing page" -> "the /pricing page", "slash settings tab" -> "/settings tab",
    /// and spoken multi-segment file paths:
    /// "Test slash yap-helper test slash formatter test.swift" -> "Test/yap-helper test/formatter test.swift"
    /// "src slash components slash Button.tsx" -> "src/components/Button.tsx"
    private static let spokenSlash = regex(
        #"(?<!\b(?:to|will|would|should|can|could|must|we|they|you|i)[ \t])\bslash[ \t]+([A-Za-z][A-Za-z0-9_-]{1,24})(?=[ \t]+(?:page|route|endpoint|path|tab|screen|view|link|url|api|docs|settings|dashboard|landing)\b)"#)
    private static let spokenMultiSlash = regex(
        #"\b([A-Za-z0-9_.-]+(?:\s+[A-Za-z0-9_.-]+)?(?:\s+slash\s+[A-Za-z0-9_.-]+(?:\s+[A-Za-z0-9_.-]+)?){2,})\b"#)
    private static let spokenFileSlash = regex(
        #"\b([A-Za-z0-9_.-]+\s+slash\s+[A-Za-z0-9_.-]+(?:\s+[A-Za-z0-9_.-]+)?\.(?:swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|rb|java|kt|cpp|hpp|json|jsonl|yaml|yml|toml|md|mdx|sh|zsh|bash|css|scss|html|sql|plist|dmg|txt|csv|xml|vue|svelte|prisma|graphql|proto|lock))\b"#)
    private static let spokenDirSlash = regex(
        #"\b((?:src|app|apps|lib|bin|dist|docs|test|tests|scripts|native|sources|components|pages|api|config|utils|hooks|models|packages|web|server|client|public|assets|styles)\s+slash\s+[A-Za-z0-9_.-]+)\b"#)
    private static let slashWord = regex(#"\s+slash\s+"#)

    private static func slashPaths(_ input: String) -> String {
        guard input.range(of: "slash", options: .caseInsensitive) != nil else { return input }
        var text = input
        let proseSlashBlockers: Set<String> = [
            "we", "to", "they", "you", "i", "will", "should", "can", "could", "must", "and", "or",
            "the", "a", "an", "of", "for", "with", "costs", "prices", "budgets", "rates", "fees", "taxes", "jobs",
        ]
        // 1) Multi-segment spoken paths (2+ "slash" words) and directory/file paths.
        for pattern in [spokenMultiSlash, spokenFileSlash, spokenDirSlash] {
            for match in pattern.matches(in: text, range: text.fullRange).reversed() {
                guard let whole = Range(match.range(at: 1), in: text) else { continue }
                let span = String(text[whole])
                let segs = span.components(separatedBy: " slash ")
                // Reject prose ("cut costs and slash prices and slash budgets") where segments contain prose verbs/conjunctions.
                let hasProseBlocker = segs.contains { seg in
                    seg.split(separator: " ").contains { proseSlashBlockers.contains($0.lowercased()) }
                }
                if hasProseBlocker { continue }
                let collapsed = slashWord.stringByReplacingMatches(in: span, range: span.fullRange, withTemplate: "/")
                text.replaceSubrange(whole, with: collapsed)
            }
        }
        // 2) Single leading route: "the slash pricing page" -> "the /pricing page".
        for match in spokenSlash.matches(in: text, range: text.fullRange).reversed() {
            guard let whole = Range(match.range, in: text), let slug = Range(match.range(at: 1), in: text) else { continue }
            text.replaceSubrange(whole, with: "/" + text[slug].lowercased())
        }
        return text
    }

    /// "a external" -> "an external", "a opt-in" -> "an opt-in", and "an better" -> "a better"
    /// (e.g. after neural filler deletion turns "an actually better way" into "an better way").
    /// Skips words pronounced with /j/ or /w/ ("a user", "a USB"), silent-h words ("an hour", "an honest"),
    /// vowel-sound initialisms ("an HTML", "an LLM", "an SQL", "an M4"), and mid-sentence capital labels.
    private static let aBeforeVowel = regex(#"\b(a|A)[ \t]+([aeiouAEIOU][a-zA-Z-]{2,})\b"#, caseSensitive: true)
    private static let anBeforeConsonant = regex(#"\b(an|An)[ \t]+([bcdfghjklmnpqrstvwxyz][a-z-]{1,})\b"#, caseSensitive: true)
    private static let consonantSoundPrefixes = ["uni", "use", "usu", "uti", "uro", "eur", "one", "onc", "oui", "ubiq", "u-turn", "uturn"]
    private static let consonantSoundWords: Set<String> = ["ui", "ux", "url", "urls", "utc", "uuid", "usb", "uri", "udp", "uk"]
    private static let silentHPrefixes = ["hour", "honest", "honor", "honour", "heir", "herb", "homage", "hors"]
    private static let letterLabelBeforeA: Set<String> = [
        "vitamin", "grade", "plan", "type", "option", "part", "section", "group", "class", "level", "tier", "appendix", "model", "track",
    ]

    static func indefiniteArticles(_ input: String) -> String {
        var text = input
        for match in aBeforeVowel.matches(in: text, range: text.fullRange).reversed() {
            guard let aRange = Range(match.range(at: 1), in: text),
                let nextRange = Range(match.range(at: 2), in: text)
            else { continue }
            let isUpperA = text[aRange] == "A"
            let beforeTrimmed = text[..<aRange.lowerBound].trimmingCharacters(in: .whitespaces)
            // Capital "A" is only an indefinite article at sentence start ("A external..." -> "An external..."),
            // never mid-sentence labels like "Track A and Track B" or "Model A outperformed".
            if isUpperA && !beforeTrimmed.isEmpty && !beforeTrimmed.last.map({ ".!?\n".contains($0) })! {
                continue
            }
            let prevWord = text[..<aRange.lowerBound].split(whereSeparator: { !$0.isLetter }).last.map { $0.lowercased() } ?? ""
            if letterLabelBeforeA.contains(prevWord) { continue }
            let nextLower = text[nextRange].lowercased()
            if consonantSoundWords.contains(nextLower) || consonantSoundPrefixes.contains(where: { nextLower.hasPrefix($0) }) {
                continue
            }
            let replacement = isUpperA ? "An" : "an"
            text.replaceSubrange(aRange, with: replacement)
        }
        for match in anBeforeConsonant.matches(in: text, range: text.fullRange).reversed() {
            guard let anRange = Range(match.range(at: 1), in: text),
                let nextRange = Range(match.range(at: 2), in: text)
            else { continue }
            let nextWord = String(text[nextRange])
            // Only rewrite "an" -> "a" before lowercase everyday English words ("an better way" -> "a better way").
            // This naturally preserves vowel-sound brands ("an Xcode project", "an Nvidia GPU", "an Xbox"),
            // names ("An Nguyen"), and technical acronyms ("an ml model", "an rpc call", "an nginx server", "an sqlite db")
            // without any brittle hard-coded acronym list.
            if silentHPrefixes.contains(where: { nextWord.hasPrefix($0) }) { continue }
            guard Vocabulary.isEveryday(nextWord) else { continue }
            let replacement = text[anRange] == "An" ? "A" : "a"
            text.replaceSubrange(anRange, with: replacement)
        }
        return text
    }

    /// If a transcript mentions an uppercase acronym (3-6 letters, e.g. IMAI) and also a 1-edit
    /// near-miss uppercase acronym (e.g. IMI) that is not a common tech acronym, unify to the longer one.
    private static let acronymToken = regex(#"\b[A-Z]{3,6}\b"#, caseSensitive: true)
    private static let commonAcronyms: Set<String> = [
        "API", "APP", "ARN", "AWS", "CLI", "CPU", "CSS", "CSV", "DNS", "DOM", "ENV", "EOF", "FAQ", "FPS",
        "GCP", "GDP", "GDPR", "GIF", "GIT", "GPU", "GUI", "HTML", "HTTP", "HTTPS", "IDE", "IOS", "JPG", "JSON", "JWT",
        "K8S", "LLM", "LOG", "MAC", "MCP", "MD5", "MIME", "MVP", "NPM", "OTP", "PDF", "PHP", "PID", "PNG",
        "POC", "PR", "RAM", "REST", "RGB", "RSS", "SDK", "SEO", "SHA", "SLA", "SMS", "SQL", "SSH", "SSL",
        "SSO", "SVG", "TCP", "TLS", "TTL", "TXT", "UDP", "UI", "UID", "URI", "URL", "USB", "UTC", "UUID",
        "UX", "VIP", "VPN", "WAV", "XML", "YAML", "YML",
    ]

    private static func consistentAcronyms(_ input: String) -> String {
        let matches = acronymToken.matches(in: input, range: input.fullRange).compactMap { Range($0.range, in: input) }
        guard matches.count >= 2 else { return input }
        var seenOrder: [String] = []
        var counts: [String: Int] = [:]
        for r in matches {
            let tok = String(input[r])
            if counts[tok] == nil { seenOrder.append(tok) }
            counts[tok, default: 0] += 1
        }
        guard counts.count >= 2 else { return input }

        let lowerInput = input.lowercased()
        var remap: [String: String] = [:]
        for candidate in seenOrder where !commonAcronyms.contains(candidate) {
            for target in seenOrder where target != candidate && target.count > candidate.count && target.count <= candidate.count + 1 {
                // Never merge two acronyms explicitly contrasted ("X and Y", "X or Y", "X vs Y").
                let cL = candidate.lowercased(), tL = target.lowercased()
                if lowerInput.contains("\(cL) and \(tL)") || lowerInput.contains("\(tL) and \(cL)")
                    || lowerInput.contains("\(cL) or \(tL)") || lowerInput.contains("\(tL) or \(cL)")
                    || lowerInput.contains("\(cL) vs \(tL)") || lowerInput.contains("\(tL) vs \(cL)")
                {
                    continue
                }
                if isOneEditAway(candidate, target) && candidate.first == target.first {
                    remap[candidate] = target
                    break
                }
            }
        }
        guard !remap.isEmpty else { return input }
        var text = input
        for r in matches.reversed() {
            let tok = String(text[r])
            if let target = remap[tok] {
                text.replaceSubrange(r, with: target)
            }
        }
        return text
    }

    private static func isOneEditAway(_ shorter: String, _ longer: String) -> Bool {
        let a = Array(shorter), b = Array(longer)
        guard b.count == a.count + 1 else { return false }
        var i = 0, j = 0, diffs = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                i += 1; j += 1
            } else {
                diffs += 1
                if diffs > 1 { return false }
                j += 1
            }
        }
        return true
    }

    // MARK: - Numbers

    private static let digitWords = [
        "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9,
    ]
    private static let teenWords = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tensWords = [
        "twenty": 2, "thirty": 3, "forty": 4, "fifty": 5, "sixty": 6, "seventy": 7, "eighty": 8, "ninety": 9,
    ]
    private static let numberWord = regex(
        #"\b(?:zero|oh|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)\b"#)

    /// Numbers read out in pieces become digits: "seven two seven" → 727, "four oh four" → 404,
    /// "one twenty eight k" → 128k, "twenty twenty six" → 2026. Parakeet already writes ordinary
    /// numbers as digits; a single number word ("one of them") is left alone.
    private static func spokenNumbers(_ input: String) -> String {
        let matches = numberWord.matches(in: input, range: input.fullRange).compactMap { Range($0.range, in: input) }
        guard matches.count >= 2 else { return input }

        // Group number words separated only by a single space or hyphen.
        var runs: [[Range<String.Index>]] = []
        for range in matches {
            if let last = runs.last?.last, input[last.upperBound..<range.lowerBound] == " "
                || input[last.upperBound..<range.lowerBound] == "-"
            {
                runs[runs.count - 1].append(range)
            } else {
                runs.append([range])
            }
        }

        var text = input
        for run in runs.reversed() {
            var words = run.map { input[$0].lowercased() }
            var ranges = run
            // A leading "oh" is an interjection, not a zero.
            while words.first == "oh" {
                words.removeFirst()
                ranges.removeFirst()
            }
            guard let digits = digitString(words), let first = ranges.first, let last = ranges.last else { continue }
            var end = last.upperBound
            var replacement = digits
            // "one twenty eight k" → 128k
            if text[end...].hasPrefix(" k"), text[text.index(end, offsetBy: 2)...].first.map({ !$0.isLetter }) ?? true {
                replacement += "k"
                end = text.index(end, offsetBy: 2)
            }
            text.replaceSubrange(first.lowerBound..<end, with: replacement)
        }
        return text
    }

    /// Reads number words as a sequence of digit groups. Needs at least two groups, so a lone
    /// "seven" or "twenty eight" stays as written.
    private static func digitString(_ words: [String]) -> String? {
        var groups: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            if let digit = digitWords[word] {
                groups.append(String(digit))
            } else if let teen = teenWords[word] {
                groups.append(String(teen))
            } else if let tens = tensWords[word] {
                if index + 1 < words.count, let unit = digitWords[words[index + 1]], unit > 0, words[index + 1] != "oh" {
                    groups.append("\(tens)\(unit)")
                    index += 1
                } else {
                    groups.append("\(tens)0")
                }
            } else {
                return nil
            }
            index += 1
        }
        return groups.count >= 2 ? groups.joined() : nil
    }

    /// Spoken issue/PR/ticket numbers:
    /// - "Finish hashtag 1, 2, 5, 4, 9, round org picker." -> "Finish #12549 round org picker."
    /// - "Check hash 42 and pound 1 0 8." -> "Check #42 and #108."
    /// - "Fix issue 1, 2, 5, 4, 9, today." -> "Fix issue 12549 today."
    private static let hashDigitRun = regex(
        #"\b(?:hashtag|hash|pound)\s+((?:[0-9]{1,4}(?:,\s*|\s+))+[0-9]{1,4}|[0-9]{1,7})\b(,(?=\s+[A-Za-z]))?"#)
    private static let prefixedDigitRun = regex(
        #"(?<=\b(?:issue|pr|ticket|bug|number|no\.?)\s)#?((?:[0-9](?:,\s*|\s+)){2,6}[0-9])\b(,(?=\s+[A-Za-z]))?"#)

    private static func spokenHashNumbers(_ input: String) -> String {
        var text = input
        for match in hashDigitRun.matches(in: text, range: text.fullRange).reversed() {
            guard let fullRange = Range(match.range, in: text),
                let digitsRange = Range(match.range(at: 1), in: text)
            else { continue }
            let rawDigits = String(text[digitsRange])
            let hadInternalCommas = rawDigits.contains(",")
            let joined = rawDigits.filter(\.isNumber)
            guard !joined.isEmpty else { continue }
            // Keep an intentional clause comma ("Check hashtag 42, then merge"),
            // but drop Parakeet's list-style trailing comma after spelled-out digits ("hashtag 1, 2, 5, 4, 9, round").
            let trailingComma = match.range(at: 2).location != NSNotFound
            let replacement = "#" + joined + (trailingComma && !hadInternalCommas ? "," : "")
            text.replaceSubrange(fullRange, with: replacement)
        }
        for match in prefixedDigitRun.matches(in: text, range: text.fullRange).reversed() {
            guard let fullRange = Range(match.range, in: text),
                let digitsRange = Range(match.range(at: 1), in: text)
            else { continue }
            let rawDigits = String(text[digitsRange])
            let hadInternalCommas = rawDigits.contains(",")
            let hadHash = text[fullRange].first == "#"
            let joined = rawDigits.filter(\.isNumber)
            guard joined.count >= 3 else { continue }
            let trailingComma = match.range(at: 2).location != NSNotFound
            let replacement = (hadHash ? "#" : "") + joined + (trailingComma && !hadInternalCommas ? "," : "")
            text.replaceSubrange(fullRange, with: replacement)
        }
        return text
    }

    private static let cardinal =
        #"(?:(?:a|one|two|three|four|five|six|seven|eight|nine)\s+hundred(?:\s+(?:and\s+)?(?:(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[ -](?:one|two|three|four|five|six|seven|eight|nine))?|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|one|two|three|four|five|six|seven|eight|nine))?"#
        + #"|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[ -](?:one|two|three|four|five|six|seven|eight|nine))?"#
        + #"|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|hundred)"#
    private static let units =
        #"(?:seconds?|minutes?|mins?|hours?|days?|weeks?|months?|years?|ms|kb|mb|gb|tb|px|percent|dollars?|bucks)"#
    /// A number of ten or more before a unit: "thirty-five minutes", "sixty four MB", "five hundred dollars".
    private static let measured = regex(#"\b("# + cardinal + #")([ -])("# + units + #")\b"#)

    /// Measurements are written in digits: "thirty-five minutes" → "35 minutes", "twenty
    /// dollars" → "$20", "five hundred dollars" → "$500", "hundred percent" → "100%".
    private static func quantities(_ input: String) -> String {
        var text = input
        for match in measured.matches(in: input, range: input.fullRange).reversed() {
            guard let whole = Range(match.range, in: text), let number = Range(match.range(at: 1), in: text),
                let unit = Range(match.range(at: 3), in: text), let value = cardinalValue(String(text[number]))
            else { continue }
            switch text[unit].lowercased() {
            case "percent": text.replaceSubrange(whole, with: "\(value)%")
            case "dollar", "dollars", "bucks": text.replaceSubrange(whole, with: "$\(value)")
            default: text.replaceSubrange(number, with: String(value))
            }
        }
        return text
    }

    private static func cardinalValue(_ words: String) -> Int? {
        let parts = words.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "-" })
            .map(String.init)
            .filter { $0 != "and" }
        guard !parts.isEmpty else { return nil }
        if let hIdx = parts.firstIndex(of: "hundred") {
            let mult: Int
            if hIdx == 0 {
                mult = 1
            } else if hIdx == 1 {
                if parts[0] == "a" { mult = 1 }
                else if let d = digitWords[parts[0]], d > 0 { mult = d }
                else { return nil }
            } else {
                return nil
            }
            var total = mult * 100
            let tail = Array(parts[(hIdx + 1)...])
            if !tail.isEmpty {
                guard let tailVal = smallCardinal(tail) else { return nil }
                total += tailVal
            }
            return total
        }
        return smallCardinal(parts)
    }

    private static func smallCardinal(_ parts: [String]) -> Int? {
        if parts.count == 2, let tens = tensWords[parts[0]], let unit = digitWords[parts[1]], unit > 0 {
            return tens * 10 + unit
        }
        guard parts.count == 1 else { return nil }
        return teenWords[parts[0]] ?? tensWords[parts[0]].map { $0 * 10 } ?? digitWords[parts[0]]
    }

    // MARK: - Lists

    private static let numberWords = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    ]
    private static let ordinalWords = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8,
        "ninth": 9, "tenth": 10,
    ]

    /// Clause-initial list markers as Parakeet writes them: "1. Milk", "Number two, eggs",
    /// "and three: bread", "One milk, two eggs", "First, we refactor", "Secondly, ...".
    /// A bare number word counts only when it is not a quantity ("one of", "two days").
    private static let listMarker = regex(
        #"(?:^|(?<=[.!?:;,] )|(?<=\n))(?:(?:and|then|or) )?"#
            + #"(?:(\d{1,2})[.)](?=\s)"#
            + #"|number (\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten)\b[,.:]?"#
            + #"|(one|two|three|four|five|six|seven|eight|nine|ten)(?:[,.:]|\b(?!\s+"# + quantityWords + #"\b))(?=\s)"#
            + #"|(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)(?:ly)?\b,?)\s*"#)
    private static let quantityWords =
        #"(?:of|or|and|to|more|less|hundred|thousand|million|billion|times|percent|point|half"#
        + #"|seconds?|minutes?|hours?|days?|weeks?|months?|years?)"#
    private static let itemTail = regex(#"[\s,;:.]*(?:\b(?:and|or|then)\b)?[\s,;:.]*$"#)
    private static let sentenceEnd = regex(#"[.!?](?=\s|$)|\n\n"#)

    private struct Marker {
        let range: Range<String.Index>
        let value: Int
        let ordinal: Bool
    }

    /// Turns a spoken enumeration of two or more items into a numbered list.
    private static func list(_ text: String) -> String {
        let markers: [Marker] = listMarker.matches(in: text, range: text.fullRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            for group in 1...4 {
                guard let captured = Range(match.range(at: group), in: text) else { continue }
                let word = text[captured].lowercased()
                let value = Int(word) ?? numberWords[word] ?? ordinalWords[word]
                return value.map { Marker(range: range, value: $0, ordinal: group == 4) }
            }
            return nil
        }

        // The first run that counts 1, 2, 3… with the same kind of marker.
        var run: [Marker] = []
        for marker in markers {
            if marker.value == 1 {
                if run.count >= 2 { break }
                run = [marker]
            } else if let last = run.last, marker.value == last.value + 1, marker.ordinal == last.ordinal {
                run.append(marker)
            }
        }
        guard run.count >= 2 else { return text }

        var items: [String] = []
        for (index, marker) in run.enumerated() {
            let end = index + 1 < run.count ? run[index + 1].range.lowerBound : text.endIndex
            items.append(String(text[marker.range.upperBound..<end]))
        }
        // The last item runs to the end of its sentence; anything after is a new paragraph.
        var rest = ""
        if let last = items.last, let stop = sentenceEnd.firstMatch(in: last, range: last.fullRange),
            let stopRange = Range(stop.range, in: last)
        {
            rest = String(last[stopRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            items[items.count - 1] = String(last[..<stopRange.upperBound])
        }
        items = items.map { item in
            let trimmed = itemTail.stringByReplacingMatches(in: item, range: item.fullRange, withTemplate: "")
            return capitalizedFirst(trimmed.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !items.contains(where: \.isEmpty) else { return text }

        var intro = String(text[..<run[0].range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = intro.last, ",;:.".contains(last) { intro.removeLast() }

        var lines = intro.isEmpty ? [] : [intro + ":"]
        lines += items.enumerated().map { "\($0.offset + 1). \($0.element)" }
        return lines.joined(separator: "\n") + (rest.isEmpty ? "" : "\n\n" + rest)
    }

    // MARK: - Lists said naturally

    /// "Intro: a, b, c" within one sentence. Parakeet writes the colon when the speaker pauses
    /// before a list, which is what makes this safe to act on.
    private static let seriesSentence = regex(
        #"(?:^|(?<=[.!?] )|(?<=\n))([^\n:.!?]{2,200}): ([^\n.!?]+)([.!?]?)(?= |\n|$)"#)
    /// "three things", "2 options": the number of items the speaker announced.
    private static let announcedCount = regex(
        #"\b(\d{1,2}|two|three|four|five|six|seven|eight|nine|ten)\s+[a-z]+"#)
    private static let finalConjunction = regex(#"^(?:and|or) "#)
    /// Items that open like a clause mean the "list" is really a run-on sentence.
    private static let clauseStart = regex(
        #"^(?:then|so|but|because|which|that|we|i|you|they|he|she|it|this|there)\b"#)

    /// "I need three things from the store: milk, eggs and a loaf of bread." →
    /// "I need three things from the store:\n- Milk\n- Eggs\n- A loaf of bread".
    /// Needs three or more short items, or exactly as many as the intro announced.
    private static func spokenSeries(_ input: String) -> String {
        var text = input
        for match in seriesSentence.matches(in: input, range: input.fullRange).reversed() {
            guard let whole = Range(match.range, in: text), let introRange = Range(match.range(at: 1), in: text),
                let seriesRange = Range(match.range(at: 2), in: text)
            else { continue }
            let intro = String(text[introRange])
            guard let items = seriesItems(String(text[seriesRange]), announced: announcedItemCount(in: intro))
            else { continue }

            let bullets = items.map { "- " + capitalizedFirst($0) }.joined(separator: "\n")
            let after = text[whole.upperBound...].trimmingCharacters(in: .whitespaces)
            let replacement = intro + ":\n" + bullets + (after.isEmpty || after.hasPrefix("\n") ? "" : "\n\n")
            text.replaceSubrange(whole.lowerBound..<text.endIndex, with: replacement + after)
        }
        return text
    }

    private static func announcedItemCount(in intro: String) -> Int? {
        guard let match = announcedCount.firstMatch(in: intro, range: intro.fullRange),
            let range = Range(match.range(at: 1), in: intro)
        else { return nil }
        let word = intro[range].lowercased()
        return Int(word) ?? numberWords[word]
    }

    private static func seriesItems(_ series: String, announced: Int?) -> [String]? {
        var parts = series.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last else { return nil }
        // "…, and bread": the Oxford comma already separated the last item.
        parts[parts.count - 1] = finalConjunction.stringByReplacingMatches(
            in: last, range: last.fullRange, withTemplate: "")

        // "eggs and a loaf of bread" may be two items or one ("salt and pepper").
        var split = parts
        let tail = parts[parts.count - 1]
        if let range = tail.range(of: " and ", options: .backwards) ?? tail.range(of: " or ", options: .backwards) {
            split.removeLast()
            split += [String(tail[..<range.lowerBound]), String(tail[range.upperBound...])]
        }

        let candidates = split.count == parts.count ? [parts] : [split, parts]
        let chosen: [String]?
        if let announced {
            chosen = candidates.first { $0.count == announced && announced >= 2 }
        } else {
            chosen = candidates.first { $0.count >= 3 }
        }
        // An announced count is strong evidence, so it allows longer items.
        let maxWords = announced == nil ? 6 : 8
        guard let items = chosen,
            items.allSatisfy({ item in
                !item.isEmpty && item.split(separator: " ").count <= maxWords
                    && clauseStart.firstMatch(in: item, range: item.fullRange) == nil
            })
        else { return nil }
        return items
    }

    // MARK: - Tidy

    private static let tidyRules: [(NSRegularExpression, String)] = [
        (regex(#"[ \t]+"#), " "),
        (regex(#" *\n *"#), "\n"),
        (regex(#"\n{3,}"#), "\n\n"),
        (regex(#"(?m)^(?:[,;:]+|\.(?![A-Za-z0-9_./])) *"#), ""),
    ]
    /// Run after `closingUpPunctuation`, on the marks it brought together.
    private static let tidyMarks: [(NSRegularExpression, String)] = [
        (regex(#",(?: *,)+"#), ","),
        (regex(#"[,;:]([.!?])"#), "$1"),
        // The period of "3 p.m., then" and "etc., and" belongs to the word.
        (regex(#"([.!?]),(?<!\b(?:a\.m|p\.m|etc|e\.g|i\.e|vs|inc|ltd|corp|jr|sr|u\.s|u\.k)\.,)"#), "$1"),
        (regex(#"(?<! )\?{2,}"#), "?"),
        (regex(#"!{2,}"#), "!"),
    ]

    /// Sentence starts that the edits above may have left lowercase (skips emails/filenames like `raj.fps2000@gmail.com` or `package.json`).
    private static let sentenceStart = regex(
        #"(?:^|[.!?](?<!\s[.?!][.?!])(?<!\b(?:e\.g|i\.e|vs|approx)\.) +|\n)(\p{Ll}+)(?=[\s,;!?'’]|:(?=\s|$)|\.(?![A-Za-z0-9_])|$)"#,
        caseSensitive: true)

    private static let companyNouns: Set<String> = [
        "account", "app", "company", "dashboard", "domain", "email", "folder", "headquarters",
        "office", "organization", "project", "team", "website", "workspace",
    ]

    /// Cleans up the spacing and punctuation the edits left behind. `capitalize: false` is an
    /// iPhone's Auto-Capitalization switch turned off.
    static func tidy(_ input: String, capitalize: Bool = true) -> String {
        var text = input
        for (pattern, template) in tidyRules {
            text = pattern.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: template)
        }
        text = closingUpPunctuation(text)
        for (pattern, template) in tidyMarks {
            text = pattern.stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: template)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard capitalize else { return indefiniteArticles(text) }
        for match in sentenceStart.matches(in: text, range: text.fullRange).reversed() {
            guard let word = Range(match.range(at: 1), in: text) else { continue }
            // A company suffix inside a noun phrase does not start another sentence.
            if companyNouns.contains(String(text[word])) {
                let left = text[..<word.lowerBound].suffix(6)
                if left.hasSuffix(" Inc. ") || left.hasSuffix(" Ltd. ") { continue }
            }
            // "git push origin main" is typed as it is.
            if opensCommand(text[word.lowerBound...]) { continue }
            text.replaceSubrange(word, with: capitalizedFirst(String(text[word])))
        }
        return indefiniteArticles(text)
    }

    // MARK: - Spoken code names & Markdown inline code

    private static let spokenDotfiles = regex(
        #"\bdot\s+(env\s+(?:local|example|prod|production|dev|development|test)|env(?:\.(?:local|example|prod|production|dev|development|test))?|gitignore|gitattributes|gitmodules|git|zshrc|bashrc|profile|npmrc|nvmrc|eslintrc(?:\.(?:json|js|cjs))?|prettierrc(?:\.(?:json|js))?|dockerignore|editorconfig|vscode|cursor|github|config|claude|DS_Store)\b"#)

    private static let spokenFileExtension = regex(
        #"\b([A-Za-z][A-Za-z0-9_-]{1,32})\s+dot\s+(swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|rb|java|kt|cpp|hpp|json|jsonl|yaml|yml|toml|md|mdx|sh|zsh|bash|css|scss|html|sql|plist|dmg|mlmodelc|mlpackage|gguf|wav|txt|csv|xml|vue|svelte|prisma|graphql|proto|lock)\b"#)

    /// Turns spoken dotfiles ("dot env", "dot gitignore", "dot env local") and filenames
    /// ("Transcriber dot swift", "package dot json") into real code filenames.
    private static func spokenCodeNames(_ input: String) -> String {
        var text = input
        for match in spokenDotfiles.matches(in: text, range: text.fullRange).reversed() {
            guard let whole = Range(match.range, in: text),
                let nameRange = Range(match.range(at: 1), in: text)
            else { continue }
            let rawName = String(text[nameRange])
            let normalizedName = rawName.replacingOccurrences(of: #"\s+"#, with: ".", options: .regularExpression)
            let cased = normalizedName.lowercased() == "ds_store" ? "DS_Store" : normalizedName.lowercased()
            text.replaceSubrange(whole, with: "." + cased)
        }
        for match in spokenFileExtension.matches(in: text, range: text.fullRange).reversed() {
            guard let whole = Range(match.range, in: text),
                let stemRange = Range(match.range(at: 1), in: text),
                let extRange = Range(match.range(at: 2), in: text)
            else { continue }
            let stem = String(text[stemRange])
            let ext = String(text[extRange]).lowercased()
            // Avoid collapsing ordinary English phrases like "a dot py" or "the dot json".
            guard !["a", "an", "the", "to", "in", "on", "of", "or", "is", "my", "this", "that"].contains(stem.lowercased())
            else { continue }
            text.replaceSubrange(whole, with: "\(stem).\(ext)")
        }
        return text
    }

    private static let codeFileRegex = regex(
        #"^[A-Za-z0-9_~./-]+\.(?:swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|rb|java|kt|c|h|cpp|hpp|cs|php|json|jsonl|yaml|yml|toml|md|mdx|sh|zsh|bash|css|scss|html|sql|env|local|lock|plist|dmg|pkg|mlmodelc|mlpackage|pt|gguf|wav|txt|csv|xml|vue|svelte|astro|prisma|graphql|proto|tf|gradle|xcodeproj|pbxproj)$"#)
    private static let dotfileRegex = regex(
        #"^\.(?:env(?:\.[A-Za-z0-9_-]+)?|git(?:ignore|attributes|modules)?|zshrc|bashrc|zprofile|profile|npmrc|nvmrc|eslintrc(?:\.[A-Za-z0-9_-]+)?|prettierrc(?:\.[A-Za-z0-9_-]+)?|dockerignore|editorconfig|vscode|cursor|github|config|claude|DS_Store|swift|ts|tsx|js|jsx|py|json|md|yml|yaml|toml|sh)$"#)
    private static let specialCodeFiles: Set<String> = [
        "Dockerfile", "Makefile", "Procfile", "Gemfile", "Podfile", "Cartfile", "Brewfile", "Package.swift",
    ]
    private static let snakeCaseRegex = regex(#"^[a-z][a-z0-9]*(?:_[a-z0-9]+)+$"#, caseSensitive: true)
    private static let screamingConstRegex = regex(#"^[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+$"#, caseSensitive: true)
    private static let lowerCamelCaseRegex = regex(#"^[a-z]{2,}[A-Z][A-Za-z0-9]*$"#, caseSensitive: true)
    private static let memberAccessRegex = regex(#"^[A-Za-z_][A-Za-z0-9_]*\.[a-z_][A-Za-z0-9_]*(?:\(\))?$"#, caseSensitive: true)
    private static let funcCallRegex = regex(#"^[A-Za-z_][A-Za-z0-9_]*\(\)$"#, caseSensitive: true)
    private static let slashRouteRegex = regex(#"^(?:~/[A-Za-z0-9_./-]+|/[a-z][a-z0-9_-]*(?:/[A-Za-z0-9_.:-]+)*)$"#, caseSensitive: true)
    private static let cliFlagRegex = regex(#"^--[a-z][a-z0-9-]{1,}$"#, caseSensitive: true)

    /// Brand/product names with lowercase-start camelCase that must stay plain text, never backticked.
    private static let camelCaseBrands: Set<String> = [
        "iphone", "ipad", "imac", "icloud", "imessage", "ipod", "itunes",
        "macos", "ios", "watchos", "tvos", "visionos", "ipados",
        "ebay", "xai", "trpc", "grpc", "phash", "npm", "pnpm", "vite",
    ]
    /// Common web TLDs so domain names (`fal.ai`, `linear.app`, `bot.dev`, `raj.how`) are never mistaken for `Type.member`.
    private static let domainTLDs: Set<String> = [
        "com", "org", "net", "io", "ai", "app", "dev", "co", "me", "how", "so", "gg", "sh", "xyz", "edu", "gov", "uk", "in",
    ]

    /// Wraps unambiguous code tokens (file names, dotfiles, `snake_case`, `camelCase`, `ALL_CAPS_VARS`,
    /// `Type.method`, `/routes`, `--flags`, and backticked tokens from screen context) in Markdown backticks.
    /// Designed for developer & Markdown-native apps (T3 Code, Cursor, VS Code, Terminal, Slack, Linear, etc.).
    static func formatInlineCode(_ input: String, screenCodeTokens: Set<String> = []) -> String {
        guard !input.isEmpty else { return input }
        // Process per line so paragraph breaks stay untouched.
        return input
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { formatInlineCodeLine(String($0), screenCodeTokens: screenCodeTokens) }
            .joined(separator: "\n")
    }

    private static func formatInlineCodeLine(_ line: String, screenCodeTokens: Set<String>) -> String {
        guard !line.isEmpty else { return line }
        // Never touch content already inside backticks: split on existing `...` spans.
        let segments = splitPreservingBackticks(line)
        var out = ""
        for (text, isCode) in segments {
            if isCode {
                out += text
                continue
            }
            var segment = text
            // 1) Wrap multi-word screen-backticked commands/phrases first (e.g., `yap logs`, `npm run build`).
            let multiWordScreen = screenCodeTokens.filter { $0.contains(" ") }.sorted { $0.count > $1.count }
            for phrase in multiWordScreen {
                let pattern = #"(?<![`\w])"# + NSRegularExpression.escapedPattern(for: phrase) + #"(?![`\w])"#
                if let rx = try? NSRegularExpression(pattern: pattern, options: []) {
                    segment = rx.stringByReplacingMatches(in: segment, range: segment.fullRange, withTemplate: "`$0`")
                }
            }
            // Re-split so newly wrapped phrases aren't double-wrapped during single-token pass.
            for (sub, alreadyCode) in splitPreservingBackticks(segment) {
                if alreadyCode {
                    out += sub
                } else {
                    out += wrapSingleCodeTokens(sub, screenCodeTokens: screenCodeTokens)
                }
            }
        }
        return out
    }

    private static func splitPreservingBackticks(_ line: String) -> [(String, Bool)] {
        var result: [(String, Bool)] = []
        var cur = ""
        var inCode = false
        for ch in line {
            if ch == "`" {
                if inCode {
                    cur.append(ch)
                    result.append((cur, true))
                    cur = ""
                    inCode = false
                } else {
                    if !cur.isEmpty { result.append((cur, false)) }
                    cur = "`"
                    inCode = true
                }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty {
            // Unclosed backtick stays as-is.
            result.append((cur, false))
        }
        return result
    }

    private static func wrapSingleCodeTokens(_ text: String, screenCodeTokens: Set<String>) -> String {
        // Split while preserving exact whitespace separators.
        let parts = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == " " || $0 == "\t" })
        // Rebuild preserving exact spacing.
        var result = ""
        var idx = text.startIndex
        for (position, rawPart) in parts.enumerated() {
            let token = String(rawPart)
            if !token.isEmpty {
                // "Raj.fps 2000 at gmail.com": the words before a spoken address are its local part.
                result += isEmailLocalPart(parts, at: position)
                    ? token : wrapTokenIfCode(token, screenCodeTokens: screenCodeTokens)
                idx = text.index(idx, offsetBy: token.count)
            }
            if idx < text.endIndex {
                result.append(text[idx])
                idx = text.index(after: idx)
            }
        }
        return result
    }

    private static let emailDomainRegex = regex(#"^[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:"# + emailTLDs + #")$"#)

    /// Whether the token at `index` is followed by the rest of an email address: "at gmail.com",
    /// "at gmail dot com", "@gmail.com" or "@ gmail.com", optionally after digits that belong to the
    /// same local part ("Raj.fps 2000 at gmail.com"). Such a token is a name, however code-like it looks
    /// (`Raj.fps`, `user_name`), and is never wrapped in backticks. A real file name before "at" a site
    /// that hosts no mailboxes ("config.json at docs.yap.dev") is still a file.
    private static func isEmailLocalPart(_ parts: [Substring], at index: Int) -> Bool {
        var following: [String] = []
        var cursor = index + 1
        while cursor < parts.count, following.count < 5 {
            if !parts[cursor].isEmpty { following.append(parts[cursor].lowercased()) }
            cursor += 1
        }
        // A sentence end after this token means the address, if any, belongs to the next sentence.
        if let last = parts[index].last, "!?;".contains(last) { return false }
        var next = 0
        let hasDigits = next < following.count && following[next].allSatisfy(\.isNumber)
        if hasDigits { next += 1 }
        guard next < following.count else { return false }

        let bare: (String) -> String = { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:()[]\"'")) }
        func domain(from start: Int) -> String? {
            guard start < following.count else { return nil }
            let written = bare(following[start])
            if emailDomainRegex.firstMatch(in: written, range: written.fullRange) != nil { return written }
            // "gmail dot com"
            guard start + 2 < following.count, following[start + 1] == "dot" else { return nil }
            let spoken = written + "." + bare(following[start + 2])
            return emailDomainRegex.firstMatch(in: spoken, range: spoken.fullRange) != nil ? spoken : nil
        }

        let word = following[next]
        if word == "@" { return domain(from: next + 1) != nil }
        if word.hasPrefix("@"), word.count > 1 {
            following[next] = String(word.dropFirst())
            return domain(from: next) != nil
        }
        guard word == "at", let host = domain(from: next + 1) else { return false }
        if hasDigits || webmailDomains.contains(host) { return true }
        let core = bare(String(parts[index]))
        let isFileName = specialCodeFiles.contains(core)
            || dotfileRegex.firstMatch(in: core, range: core.fullRange) != nil
            || codeFileRegex.firstMatch(in: core, range: core.fullRange) != nil
        return !isFileName
    }

    private static func wrapTokenIfCode(_ token: String, screenCodeTokens: Set<String>) -> String {
        // Peel outer delimiters like quotes/parens/trailing punctuation so they stay outside backticks.
        var lead = ""
        var core = token
        var trail = ""
        while let first = core.first, "(\"'[".contains(first) {
            lead.append(first)
            core.removeFirst()
        }
        while let last = core.last, ".,!?;:)\"']".contains(last) {
            // Keep `()` at the end of a function call like `clean()` inside the backticks!
            if last == ")" && core.hasSuffix("()") { break }
            trail = String(last) + trail
            core.removeLast()
        }
        guard !core.isEmpty, !core.contains("`") else { return token }
        // Never wrap URLs (`https://...`) or email addresses (`r@raj.how`).
        if core.contains("://") || core.contains("@") { return token }

        if isInlineCodeToken(core, screenCodeTokens: screenCodeTokens) {
            return "\(lead)`\(core)`\(trail)"
        }
        return token
    }

    /// Known code receivers/modules so `Formatter.format` or `console.log` get backticked
    /// without falsely backticking email prefixes (`Raj.fps`) or missing spaces after a period.
    private static let codeMemberReceivers: Set<String> = [
        "formatter", "dictation", "vocabulary", "disfluencycleaner", "screencontext", "editlearner",
        "transcriber", "recorder", "inserter", "config", "history", "string", "array", "dictionary",
        "set", "url", "date", "data", "filemanager", "nsworkspace", "userdefaults", "dispatchqueue",
        "task", "json", "math", "object", "promise", "react", "console", "process", "window",
        "document", "self", "this", "super", "os", "sys", "fs", "path", "np", "torch", "nn", "ct",
        "pd", "plt", "re", "http", "https", "req", "res", "ctx", "db", "api", "env",
    ]
    private static let multiDotCodeRegex = regex(#"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*){2,}(?:\(\))?$"#, caseSensitive: true)

    /// Brand/framework names ending in `.js` that are prose brands, not code files to backtick.
    private static let jsFrameworkBrands: Set<String> = [
        "next.js", "node.js", "vue.js", "nuxt.js", "react.js", "three.js", "express.js", "nest.js", "bun.js", "deno.js",
    ]

    private static func isInlineCodeToken(_ core: String, screenCodeTokens: Set<String>) -> Bool {
        if jsFrameworkBrands.contains(core.lowercased()) { return false }
        if specialCodeFiles.contains(core) { return true }
        if screenCodeTokens.contains(core) { return true }
        let range = core.fullRange
        if dotfileRegex.firstMatch(in: core, range: range) != nil { return true }
        if codeFileRegex.firstMatch(in: core, range: range) != nil { return true }
        if snakeCaseRegex.firstMatch(in: core, range: range) != nil { return true }
        if screamingConstRegex.firstMatch(in: core, range: range) != nil { return true }
        if lowerCamelCaseRegex.firstMatch(in: core, range: range) != nil,
            !camelCaseBrands.contains(core.lowercased())
        {
            return true
        }
        if funcCallRegex.firstMatch(in: core, range: range) != nil { return true }
        if multiDotCodeRegex.firstMatch(in: core, range: range) != nil {
            let parts = core.split(separator: ".")
            // Reject abbreviations with single-letter segments ("U.S.A.", "e.g.", "i.e.").
            if parts.allSatisfy({ $0.count >= 2 }), let last = parts.last, !domainTLDs.contains(last.lowercased()) {
                return true
            }
        }
        if memberAccessRegex.firstMatch(in: core, range: range) != nil {
            let parts = core.split(separator: ".")
            if parts.count == 2, !domainTLDs.contains(parts[1].lowercased()) {
                let lhs = String(parts[0])
                let rhs = String(parts[1])
                let hasCall = rhs.hasSuffix("()")
                let hasCodeCase = lhs.contains("_") || rhs.contains("_")
                    || (lhs.first?.isLowercase == true && lhs.dropFirst().contains(where: \.isUppercase))
                    || (rhs.first?.isLowercase == true && rhs.dropFirst().contains(where: \.isUppercase))
                if hasCall || hasCodeCase || codeMemberReceivers.contains(lhs.lowercased()) {
                    return true
                }
            }
        }
        if slashRouteRegex.firstMatch(in: core, range: range) != nil { return true }
        if cliFlagRegex.firstMatch(in: core, range: range) != nil { return true }
        return false
    }

    // MARK: - Context-aware mid-sentence insertion formatting

    struct InsertionPlan: Equatable, Sendable {
        /// Contextualized text with casing & trailing punctuation fitted to the surrounding
        /// sentence (no synthetic leading/trailing glue spaces — used for History & EditObserver).
        let text: String
        /// Exact payload to paste into the focused field (includes any required leading/trailing
        /// glue space and omits redundant spaces before existing whitespace or punctuation).
        let pasteText: String
    }

    /// Fits dictated `input` into the surrounding `context` at the caret (or active selection) so
    /// mid-sentence insertions don't add standalone capitalization, unwanted periods, or broken
    /// spacing. Returns unchanged standalone formatting when `context` is `nil` or empty.
    static func fitIntoContext(
        _ input: String,
        context: InsertionContext?,
        screen: ScreenVocabulary? = nil,
        trailingSpace: Bool = true,
        pressReturn: Bool = false
    ) -> InsertionPlan {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return InsertionPlan(text: "", pasteText: "")
        }
        guard let context, !context.isEmpty else {
            let paste = (trailingSpace && !pressReturn) ? text + " " : text
            return InsertionPlan(text: text, pasteText: paste)
        }

        let beforeLine = String(context.before.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
        let beforeTrimmed = beforeLine.trimmingCharacters(in: .whitespaces)
        let afterLine = String(context.after.split(separator: "\n", omittingEmptySubsequences: false).first ?? "")
        let afterTrimmed = afterLine.trimmingCharacters(in: .whitespaces)

        let isMidSentenceBefore = isMidSentence(beforeTrimmed: beforeTrimmed)
        let continuesSentenceAfter = continuesSentence(afterTrimmed: afterTrimmed, isMidSentenceBefore: isMidSentenceBefore)
        let isMultilineOrList = text.contains("\n") || text.hasPrefix("- ") || text.hasPrefix("1. ")

        // 1) Leading capitalization: when inserting mid-sentence, lowercase sentence-initial cap
        //    unless the first word is "I", an acronym/camelCase/code token, a screen-context term,
        //    or a proper noun.
        if isMidSentenceBefore, !isMultilineOrList, let firstChar = text.first, firstChar.isUppercase {
            let firstWord = leadingWordToken(in: text)
            if !firstWord.isEmpty, !shouldKeepLeadingCapital(firstWord, in: text, screen: screen) {
                text = firstChar.lowercased() + text.dropFirst()
            }
        }

        // 2) Trailing punctuation: strip auto-added trailing period (or duplicate punctuation) when
        //    inserting into an existing sentence or right before existing punctuation.
        if !isMultilineOrList {
            text = adjustTrailingPunctuationForContext(
                text,
                afterTrimmed: afterTrimmed,
                isMidSentenceBefore: isMidSentenceBefore,
                continuesSentenceAfter: continuesSentenceAfter,
                beforeLine: beforeLine
            )
        }

        // 3) Smart boundary spacing (leading + trailing glue).
        let leadingGlue: String = {
            guard let lastBefore = context.before.last else { return "" }
            if lastBefore.isWhitespace { return "" }
            if "([{\"“'‘/\\-–—@#$~`".contains(lastBefore) { return "" }
            if let firstIns = text.first, firstIns.isWhitespace || ".,;:!?)]}”’'\"".contains(firstIns) {
                return ""
            }
            return " "
        }()

        let trailingGlue: String = {
            guard !pressReturn else { return "" }
            if let firstAfter = context.after.first {
                if firstAfter.isWhitespace { return "" }
                if ".,;:!?)]}”’'\"-–—/".contains(firstAfter) { return "" }
                if let lastIns = text.last, lastIns.isWhitespace || "([{\"“'‘/\\-–—".contains(lastIns) {
                    return ""
                }
                return " "
            }
            return trailingSpace ? " " : ""
        }()

        return InsertionPlan(text: text, pasteText: leadingGlue + text + trailingGlue)
    }

    private static let nonTerminalAbbreviations: Set<String> = [
        "e.g.", "i.e.", "vs.", "etc.", "approx.", "fig.", "no.", "nos.", "vol.", "pp.", "al.",
    ]

    private static let protectedTrailingAbbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "mr.", "mrs.", "ms.", "dr.", "prof.", "jr.", "sr.",
        "st.", "a.m.", "p.m.", "u.s.", "u.k.", "inc.", "ltd.", "corp.", "approx.",
    ]

    private static let bulletPrefixRegex = regex(#"^(?:[-*•>]|#+|\d+[.)]|\[[ xX]\]|—)$"#)
    private static let labelColonPrefixRegex = regex(#"^[A-Za-z][A-Za-z0-9_-]{0,16}:$"#)

    private static func isMidSentence(beforeTrimmed: String) -> Bool {
        if beforeTrimmed.isEmpty { return false }
        if bulletPrefixRegex.firstMatch(in: beforeTrimmed, range: beforeTrimmed.fullRange) != nil {
            return false
        }
        // Single-word label prefixes ("Note:", "TODO:", "Subject:") start a new thought/sentence.
        if labelColonPrefixRegex.firstMatch(in: beforeTrimmed, range: beforeTrimmed.fullRange) != nil {
            return false
        }
        // Direct quote openings after sentence start, comma, or colon ("He said, \"|") keep capital.
        if let last = beforeTrimmed.last, last == "\"" || last == "“" {
            let prior = beforeTrimmed.dropLast().trimmingCharacters(in: .whitespaces)
            if prior.isEmpty { return false }
            if let pLast = prior.last, ",:.!?".contains(pLast) { return false }
        }

        // Peel trailing closing quotes/parens to inspect the actual terminator before the cursor.
        var core = beforeTrimmed[...]
        while let last = core.last, ")]}\"”'’".contains(last) {
            core = core.dropLast()
        }
        guard let lastCore = core.last else { return false }
        if lastCore == "!" || lastCore == "?" { return false }
        if lastCore == "." {
            if core.hasSuffix("...") { return true }
            let lastWord = core.split(whereSeparator: { $0.isWhitespace }).last.map { String($0).lowercased() } ?? ""
            if nonTerminalAbbreviations.contains(lastWord) { return true }
            return false
        }
        return true
    }

    private static func continuesSentence(afterTrimmed: String, isMidSentenceBefore: Bool) -> Bool {
        guard let first = afterTrimmed.first else { return false }
        if ",;:.!?)]}\"”'’-–—/".contains(first) { return true }
        if first.isLowercase || first.isNumber { return true }
        // If `before` did not end a sentence and `after` has more words on the same line
        // (even a capitalized proper noun like "Friday" or "Sarah"), we are inside that sentence.
        if isMidSentenceBefore { return true }
        return false
    }

    private static func currentSentenceStartsLowercase(in beforeLine: String) -> Bool {
        // Find the start of the active sentence on the current line (after the last `. `, `! `, `? `).
        var start = beforeLine.startIndex
        var i = beforeLine.startIndex
        while i < beforeLine.endIndex {
            let ch = beforeLine[i]
            if ch == "." || ch == "!" || ch == "?" {
                let next = beforeLine.index(after: i)
                if next < beforeLine.endIndex && beforeLine[next].isWhitespace {
                    start = next
                }
            }
            i = beforeLine.index(after: i)
        }
        let slice = beforeLine[start...].drop(while: { $0.isWhitespace || "([{\"“'‘-*•>#".contains($0) })
        guard let firstLetter = slice.first(where: \.isLetter) else { return false }
        return firstLetter.isLowercase
    }

    private static func adjustTrailingPunctuationForContext(
        _ input: String,
        afterTrimmed: String,
        isMidSentenceBefore: Bool,
        continuesSentenceAfter: Bool,
        beforeLine: String
    ) -> String {
        var text = input
        guard let last = text.last else { return text }

        let endsWithProtectedDot: Bool = {
            guard last == "." else { return false }
            if text.hasSuffix("...") { return true }
            let lastToken = text.split(whereSeparator: { $0.isWhitespace }).last.map { String($0).lowercased() } ?? ""
            return protectedTrailingAbbreviations.contains(lastToken)
        }()

        // 1) Right before existing punctuation on the same line: prevent duplicates ("..", ".,", "??", ",,").
        if let firstAfter = afterTrimmed.first, ".!?,;:".contains(firstAfter) {
            if last == "." && !endsWithProtectedDot {
                text.removeLast()
                return text.trimmingCharacters(in: .whitespaces)
            }
            if last == firstAfter {
                text.removeLast()
                return text.trimmingCharacters(in: .whitespaces)
            }
            if last == "," && ".!?;:".contains(firstAfter) {
                text.removeLast()
                return text.trimmingCharacters(in: .whitespaces)
            }
        }

        // 2) Inserting before more words/closers of the same sentence: drop auto-added trailing period.
        if continuesSentenceAfter {
            if last == "." && !endsWithProtectedDot {
                text.removeLast()
                return text.trimmingCharacters(in: .whitespaces)
            }
            return text
        }

        // 3) Appending to the end of a casual lowercase sentence (e.g. "can you check |"):
        //    drop a single-clause auto-added trailing period while preserving explicit ? or !.
        if isMidSentenceBefore && afterTrimmed.isEmpty && last == "." && !endsWithProtectedDot
            && currentSentenceStartsLowercase(in: beforeLine)
        {
            let body = text.dropLast()
            let hasInternalSentenceBreak = body.contains(". ") || body.contains("! ") || body.contains("? ")
            if !hasInternalSentenceBreak {
                text.removeLast()
                return text.trimmingCharacters(in: .whitespaces)
            }
        }
        return text
    }

    private static func leadingWordToken(in text: String) -> String {
        var token = ""
        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" || ch == "-" || ch == "_" || ch == "." || ch == "`" {
                token.append(ch)
            } else {
                break
            }
        }
        while let last = token.last, ".,;:!?".contains(last) {
            token.removeLast()
        }
        return token
    }

    private static let alwaysCapitalizedFirstWords: Set<String> = [
        "i", "i'm", "i've", "i'll", "i'd", "i’m", "i’ve", "i’ll", "i’d",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
        "christmas", "thanksgiving", "easter", "diwali", "hanukkah", "ramadan",
        "english", "spanish", "french", "german", "hindi", "hinglish", "japanese", "chinese", "korean", "portuguese", "italian", "arabic",
        "american", "british", "indian", "european", "asian",
        "apple", "google", "microsoft", "amazon", "meta", "nvidia", "anthropic", "claude", "gemini", "slack", "zoom", "discord",
        "notion", "linear", "figma", "stripe", "vercel", "docker", "kubernetes", "linux", "windows", "chrome", "safari", "firefox",
        "swift", "python", "rust", "java", "react", "cursor", "xcode", "finder", "airpods", "mac", "macbook", "spotlight", "siri", "yap",
        "cloudflare", "supabase", "postgres", "postgresql", "redis", "sqlite", "github", "gitlab", "openai", "chatgpt",
    ]

    /// High-frequency English words that should NEVER be kept capitalized mid-sentence even if
    /// `NLTagger` guesses an organization/name tag on a short fragment.
    private static let commonLowercaseMidSentenceWords: Set<String> = [
        "the", "a", "an", "this", "that", "these", "those", "it", "its", "it's", "we", "we're", "we'll", "we've",
        "you", "you're", "you'll", "you've", "they", "they're", "they'll", "he", "he's", "she", "she's",
        "there", "there's", "here", "here's", "what", "what's", "when", "where", "why", "how", "who", "which",
        "if", "because", "since", "although", "though", "while", "whereas", "unless", "until",
        "and", "but", "or", "so", "yet", "nor", "also", "actually", "basically", "honestly", "just", "only",
        "maybe", "perhaps", "probably", "definitely", "certainly", "please", "thanks", "thank", "sorry",
        "let", "let's", "make", "run", "running", "check", "checking", "fix", "fixing", "add", "adding",
        "update", "updating", "remove", "removing", "delete", "change", "changing", "move", "moving",
        "send", "sending", "call", "calling", "ship", "shipping", "deploy", "deploying", "use", "using",
        "try", "trying", "keep", "keeping", "take", "taking", "give", "giving", "get", "getting",
        "set", "setting", "put", "putting", "need", "needing", "want", "wanting", "think", "thinking",
        "know", "like", "going", "looking", "working", "testing", "building", "writing", "reading",
        "yes", "no", "not", "never", "always", "still", "even", "all", "some", "any", "each", "every",
        "more", "most", "much", "many", "very", "really", "pretty", "too", "quite", "rather",
        "now", "then", "today", "tomorrow", "yesterday", "tonight", "before", "after", "during",
        "about", "with", "without", "from", "into", "onto", "over", "under", "between", "through",
        "for", "to", "in", "on", "at", "by", "of", "as", "out", "up", "down", "off", "back", "again",
        "him", "her", "his", "their", "our", "my", "your", "them", "us", "me",
        "new", "old", "good", "great", "better", "best", "bad", "worse", "first", "last", "next", "same", "other",
        "should", "would", "could", "can", "will", "might", "must", "have", "has", "had", "do", "does", "did", "is", "are", "was", "were", "be", "been", "being",
    ]

    private static func shouldKeepLeadingCapital(
        _ word: String,
        in fullText: String,
        screen: ScreenVocabulary?
    ) -> Bool {
        if word.hasPrefix("`") { return true }
        // Acronyms & mixed-case identifiers/brands (API, SQL, URL, GitHub, SwiftUI, OpenAI, iPhone).
        if word.dropFirst().contains(where: \.isUppercase) { return true }
        // Single uppercase letter (e.g. "I", "A" — keep "I", lowercase "A" when followed by a word!).
        if word == "I" { return true }
        if word == "A" { return false }

        let lower = word.lowercased()
        if alwaysCapitalizedFirstWords.contains(lower) { return true }

        // Check screen vocabulary for explicitly capitalized terms/names/identifiers visible on screen.
        if let screen {
            let allTerms = screen.alwaysTerms + screen.identifiers + screen.terms
            for term in allTerms {
                let firstTermWord = term.split(separator: " ").first.map(String.init) ?? term
                if firstTermWord.caseInsensitiveCompare(word) == .orderedSame,
                    firstTermWord.first?.isUppercase == true
                {
                    return true
                }
            }
        }

        if commonLowercaseMidSentenceWords.contains(lower) { return false }

        // Contextual NER via local NaturalLanguage.NLTagger: frame the phrase mid-sentence
        // ("We met " + fullText) with English language hint so sentence-initial bias is removed,
        // preserving true person / place / organization names (e.g. "Sarah", "Raj", "London").
        let prefix = "We met "
        let probe = prefix + fullText
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = probe
        tagger.setLanguage(.english, range: probe.startIndex..<probe.endIndex)
        let startIdx = probe.index(probe.startIndex, offsetBy: prefix.count)
        let (tag, _) = tagger.tag(at: startIdx, unit: .word, scheme: .nameType)
        if tag == .personalName || tag == .placeName || tag == .organizationName {
            return true
        }
        return false
    }

    // MARK: - Helpers

    private static func capitalizedFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst()
    }

    private static func regex(_ pattern: String, caseSensitive: Bool = false) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
    }
}

extension String {
    fileprivate var fullRange: NSRange { NSRange(startIndex..., in: self) }
}
