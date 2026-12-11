import Foundation
import NaturalLanguage

/// Chooses words worth listening for (names, products, identifiers) from text on screen, and
/// spots transcripts that might contain a misheard one.
enum Vocabulary {
    /// FluidAudio tightens its matching above 100 terms; stay under it.
    static let maxTerms = 100

    /// Everyday English, from the word embedding that ships with macOS (57,000 words, including
    /// inflections such as "running" or "commits"). Loading takes a moment, so warm it early.
    private static let english = NLEmbedding.wordEmbedding(for: .english)

    static func warmUp() {
        _ = english?.contains("warm")
    }

    private static let token = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9]*(?:[.+#-][A-Za-z0-9]+)*"#)
    private static let noise: Set<String> = ["http", "https", "www", "com", "org", "net", "html", "localhost"]

    /// Lightweight built-in app & macOS/Apple bias terms always included alongside user/screen
    /// vocabulary so ASR reliably recognizes Yap and everyday Apple product names instead of
    /// mishearing them (e.g. "Yap" → "Bob", "MacBook" → "Magbook" / "SmackBook").
    static let builtInTerms: [String] = [
        "Yap", "MacBook", "macOS", "iPhone", "iPad", "AirPods",
        "iCloud", "Xcode", "FaceTime", "iMessage", "TestFlight",
    ]

    /// Additional built-in bias terms included when dictating into developer, coding, or terminal apps
    /// so frequent CLI/dev terms (e.g. `"sudo"` vs `"pseudo"`, `"GitHub"`) recognize accurately.
    static let builtInDeveloperTerms: [String] = ["sudo", "GitHub"]

    /// Returns the built-in vocabulary bias terms active for the frontmost app bundle identifier.
    static func builtInTerms(forBundleIdentifier bundleIdentifier: String?) -> [String] {
        if DictationStyle.forApp(bundleIdentifier: bundleIdentifier) == .technical {
            return builtInTerms + builtInDeveloperTerms
        }
        return builtInTerms
    }

    /// Enrolled voiceprint names (e.g. `Bishal`, `Hitesh`) as dictation bias terms: each name
    /// token that is a real name (`MeetingVocabularyContext.isEligibleSpeakerName`), deduped
    /// case-insensitively, keeping the enrolled casing. Placeholders (`Speaker 3`, `You`) never bias.
    static func speakerNameTerms(from names: [String]) -> [String] {
        var out: [String] = []
        for name in names where MeetingVocabularyContext.isEligibleSpeakerName(name) {
            for token in name.split(whereSeparator: \.isWhitespace).map(String.init)
            where MeetingVocabularyContext.isEligibleSpeakerName(token)
                && token.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" })
                && !out.contains(where: { $0.caseInsensitiveCompare(token) == .orderedSame })
            {
                out.append(token)
            }
        }
        return out
    }

    /// `always` plus any `speakerNames` it doesn't already contain (user vocabulary keeps priority).
    static func appendingSpeakerNames(_ speakerNames: [String], to always: [String]) -> [String] {
        var result = always
        for name in speakerNames
        where !result.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            result.append(name)
        }
        return result
    }

    /// Terms from the given text, most frequent first, after any the user always wants.
    /// Priority under `maxTerms`:
    /// 1. `always` (user vocabulary, learned terms, enrolled speaker names)
    /// 2. `builtInTerms(forBundleIdentifier:)` (slots reserved ahead of screen/personal terms)
    /// 3. Active screen terms (`texts`, never starved by `personal`)
    /// 4. `personal` (macOS LocalDictionary, Text Replacements, recurring history terms) filling only remaining slots.
    static func terms(
        in texts: [String],
        always: [String] = [],
        personal: [String] = [],
        includeBuiltIn: Bool = true,
        bundleIdentifier: String? = nil
    ) -> [String] {
        var counts: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        for text in texts {
            for match in token.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let word = String(text[range])
                guard isTerm(word) else { continue }
                if firstSeen[word] == nil { firstSeen[word] = firstSeen.count }
                counts[word, default: 0] += 1
            }
        }
        let ranked = counts.keys.sorted { (counts[$0]!, -firstSeen[$0]!) > (counts[$1]!, -firstSeen[$1]!) }
        let trailingBuiltIn = includeBuiltIn ? builtInTerms(forBundleIdentifier: bundleIdentifier) : []

        var result: [String] = []
        for term in always
        where !result.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) && result.count < maxTerms {
            result.append(term)
        }
        let reservedForBuiltIn = trailingBuiltIn.filter { builtIn in
            !result.contains(where: { $0.caseInsensitiveCompare(builtIn) == .orderedSame })
        }.count
        let rankedCap = max(0, maxTerms - reservedForBuiltIn)
        for term in ranked
        where !result.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) && result.count < rankedCap {
            result.append(term)
        }
        for term in trailingBuiltIn
        where !result.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) && result.count < maxTerms {
            result.append(term)
        }
        for term in personal
        where !result.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) && result.count < maxTerms {
            result.append(term)
        }
        return result
    }

    private static let emailRegex = try! NSRegularExpression(pattern: #"\S+@\S+"#)

    /// Extracts tokens passing `isTerm` from `text` after stripping URLs and email addresses.
    static func extractTerms(in text: String) -> [String] {
        let noURLs = urlRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        let cleaned = emailRegex.stringByReplacingMatches(
            in: noURLs, range: NSRange(noURLs.startIndex..., in: noURLs), withTemplate: " ")
        var out: [String] = []
        for match in token.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            guard let range = Range(match.range, in: cleaned) else { continue }
            let word = String(cleaned[range])
            if isTerm(word) { out.append(word) }
        }
        return out
    }

    /// Whether a word from the screen is unusual enough to be worth listening for.
    static func isTerm(_ word: String) -> Bool {
        guard (3...30).contains(word.count), !noise.contains(word.lowercased()) else { return false }
        // Mostly letters: skips hashes, versions and IDs.
        let letters = word.filter(\.isLetter).count
        guard letters * 10 >= word.count * 7 else { return false }

        let lower = word.lowercased()
        let everyday = english?.contains(lower) == true
        // "TypeScript", "iPhone", "tRPC": casing that no ordinary word has.
        let innerCapital = word.dropFirst().contains(where: \.isUppercase) && word.contains(where: \.isLowercase)
        if innerCapital { return true }
        // Acronyms such as ANE or JSON, but not shouted ordinary words.
        if word.allSatisfy({ $0.isUppercase || $0.isNumber }) { return word.count <= 6 && !everyday }
        return !everyday
    }

    // MARK: - Identifiers

    /// Ticket and issue keys such as RE-727, ENG-4521 or PR42.
    private static let identifier = try! NSRegularExpression(pattern: #"\b[A-Za-z]{2,10}[-_]?[0-9]{1,7}\b"#)
    /// File paths on screen (`yap/native/Tests/yap-helper-tests/FormatterTests.swift`, `src/app.tsx`)
    /// and standalone code filenames (`FormatterTests.swift`, `package.json`).
    private static let screenFilePath = try! NSRegularExpression(
        pattern: #"(?:~/)?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.[A-Za-z0-9]{1,10}\b"#)
    private static let screenCodeFilename = try! NSRegularExpression(
        pattern: #"\b[A-Za-z][A-Za-z0-9_-]*\.(?:swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|rb|java|kt|cpp|hpp|c|h|m|mm|php|lua|zig|nix|json|jsonl|yaml|yml|toml|md|mdx|sh|zsh|bash|css|scss|html|sql|env|plist|dmg|txt|csv|xml|vue|svelte|prisma|graphql|proto|lock|bin|mlmodelc|mlpackage|wav|mp3|m4a|png|jpg|jpeg|svg|pdf|log|p8|p12|dylib|zip|tar|gz)\b"#)
    /// Spoken path candidate in transcript (segments separated by `/`, allowing spaces inside ASR-split segments).
    private static let spokenPathSpan = try! NSRegularExpression(
        pattern: #"\b[A-Za-z0-9_.-]+(?:\s+[A-Za-z0-9_.-]+)?(?:/[A-Za-z0-9_.-]+(?:\s+[A-Za-z0-9_.-]+)?)+(?:\.[A-Za-z0-9]{1,10})?\b"#)
    /// Standalone filename candidate with optional preceding word split by ASR (`formatter test.swift`).
    private static let spokenFileSpan = try! NSRegularExpression(
        pattern: #"\b(?:[A-Za-z][A-Za-z0-9_-]*\s+)?[A-Za-z][A-Za-z0-9_-]*\.(?:swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|rb|java|kt|cpp|hpp|c|h|m|mm|php|lua|zig|nix|json|jsonl|yaml|yml|toml|md|mdx|sh|zsh|bash|css|scss|html|sql|env|plist|dmg|txt|csv|xml|vue|svelte|prisma|graphql|proto|lock|bin|mlmodelc|mlpackage|wav|mp3|m4a|png|jpg|jpeg|svg|pdf|log|p8|p12|dylib|zip|tar|gz)\b"#)
    /// Spoken "dot" filename candidate (`core ml data dot bin`, `package dot json`, `app dot swift`).
    private static let spokenDotRegex = try! NSRegularExpression(pattern: #"\bdot\b"#, options: .caseInsensitive)

    /// Extracts file paths, all of their trailing sub-paths, and standalone code filenames visible on screen.
    /// Strips `http(s)://` URLs first so web URLs never leak fake local file paths (`doc/install.md`).
    private static let urlRegex = try! NSRegularExpression(pattern: #"https?://\S+"#, options: .caseInsensitive)

    static func filePaths(in texts: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        func add(_ path: String) {
            guard seen.insert(path).inserted else { return }
            result.append(path)
        }
        for rawText in texts {
            let text = urlRegex.stringByReplacingMatches(
                in: rawText, range: NSRange(rawText.startIndex..., in: rawText), withTemplate: " ")
            let full = NSRange(text.startIndex..., in: text)
            for match in screenFilePath.matches(in: text, range: full) {
                guard let range = Range(match.range, in: text) else { continue }
                let path = String(text[range])
                add(path)
                let parts = path.split(separator: "/").map(String.init)
                if parts.count >= 2 {
                    for start in 1..<parts.count {
                        add(parts[start...].joined(separator: "/"))
                    }
                }
            }
            for match in screenCodeFilename.matches(in: text, range: full) {
                guard let range = Range(match.range, in: text) else { continue }
                add(String(text[range]))
            }
        }
        // Longest paths first so fuller matches win over shorter basenames.
        return result.sorted { $0.count > $1.count }
    }

    /// Prose words that commonly precede a file path or filename ("Open X", "Fix bug in X", "Add to X")
    /// and must NEVER be swallowed into a filename/path replacement.
    private static let pathLeadBlockers: Set<String> = [
        "in", "to", "of", "on", "at", "by", "as", "or", "if", "for", "from", "with", "into", "over",
        "the", "a", "an", "my", "our", "your", "this", "that", "these", "those", "and", "but",
        "open", "edit", "read", "run", "fix", "see", "view", "check", "update", "delete", "remove",
        "add", "create", "change", "modify", "inspect", "review", "test", "build", "compile", "inside", "file",
    ]

    /// Snaps spoken file paths (`Test/yap-helper test/formatter test.swift`) and split filenames
    /// (`formatter test.swift`) to exact file paths/names visible on screen (`Tests/yap-helper-tests/FormatterTests.swift`).
    /// Never swallows an action/preposition word before an exact filename (`Open DisfluencyCleaner.swift`,
    /// `Fix the bug in Transcriber.swift`), and never overwrites an already-valid single-token path (`src/Router.ts`)
    /// with a different path (`src/Routes.ts`).
    static func snapPaths(_ text: String, to paths: [String]) -> String {
        guard !paths.isEmpty else { return text }
        struct PathTarget {
            let raw: String
            let lower: String
            let segments: [String]
            let norm: [UInt8]
            let lastNorm: [UInt8]
            let ext: String
        }
        let targets: [PathTarget] = paths.map { p in
            let segs = p.split(separator: "/").map(String.init)
            let last = segs.last ?? p
            let ext = last.split(separator: ".").last.map { $0.lowercased() } ?? ""
            return PathTarget(
                raw: p,
                lower: p.lowercased(),
                segments: segs,
                norm: normalized(p),
                lastNorm: normalized(last),
                ext: ext
            )
        }
        let slashTargets = targets.filter { $0.segments.count >= 2 }
        let fileTargets = targets.filter { $0.segments.count == 1 }
        var scratch = DistanceScratch()
        var out = text

        // 1) Snap multi-segment slash paths first.
        if !slashTargets.isEmpty {
            let matches = spokenPathSpan.matches(in: out, range: NSRange(out.startIndex..., in: out))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: out) else { continue }
                let fullSurface = String(out[fullRange])
                // Trim a leading prose verb/preposition ("Open Test/..." -> keep "Open ", match "Test/...").
                var range = fullRange
                var surface = fullSurface
                if let firstSlash = surface.firstIndex(of: "/"),
                    let firstSpace = surface[..<firstSlash].firstIndex(of: " ")
                {
                    let lead = String(surface[..<firstSpace])
                    if pathLeadBlockers.contains(lead.lowercased()) {
                        let afterSpace = surface.index(after: firstSpace)
                        let trimOffset = surface.distance(from: surface.startIndex, to: afterSpace)
                        range = out.index(fullRange.lowerBound, offsetBy: trimOffset)..<fullRange.upperBound
                        surface = String(out[range])
                    }
                }
                // Trim a trailing prose word after an extension ("src/Button.tsx for" -> keep " for").
                if let lastDot = surface.lastIndex(of: "."),
                    let spaceAfterDot = surface[lastDot...].firstIndex(of: " ")
                {
                    let keepLen = surface.distance(from: surface.startIndex, to: spaceAfterDot)
                    range = range.lowerBound..<out.index(range.lowerBound, offsetBy: keepLen)
                    surface = String(out[range])
                }

                let segs = surface.split(separator: "/").map(String.init)
                guard segs.count >= 2 else { continue }
                let surfaceLower = surface.lowercased()
                let hasSpaces = surface.contains(" ")

                // Exact case-insensitive match always snaps cleanly; never fuzzy-overwrite a spaceless path
                // like `src/Router.ts` with a different path `src/Routes.ts`!
                if let exact = slashTargets.first(where: { $0.lower == surfaceLower }) {
                    if surface != exact.raw { out.replaceSubrange(range, with: exact.raw) }
                    continue
                }
                guard hasSpaces else { continue }

                let last = segs.last ?? ""
                let hasExt = last.contains(".")
                let ext = hasExt ? (last.split(separator: ".").last.map { $0.lowercased() } ?? "") : ""
                let surfaceNorm = normalized(surface)
                let lastNorm = normalized(last)

                var bestTarget: PathTarget?
                var bestScore: Double = 0.78
                for target in slashTargets where target.segments.count == segs.count {
                    if hasExt && target.ext != ext { continue }
                    let score = similarity(surfaceNorm, target.norm, scratch: &scratch)
                    guard score >= bestScore else { continue }
                    let lastScore = similarity(lastNorm, target.lastNorm, scratch: &scratch)
                    guard lastScore >= 0.72 else { continue }
                    bestScore = score
                    bestTarget = target
                }
                if let best = bestTarget, surface != best.raw {
                    out.replaceSubrange(range, with: best.raw)
                }
            }
        }

        // 2) Snap standalone split filenames ("formatter test.swift" -> "FormatterTests.swift").
        if !fileTargets.isEmpty {
            let matches = spokenFileSpan.matches(in: out, range: NSRange(out.startIndex..., in: out))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: out) else { continue }
                if fullRange.lowerBound > out.startIndex, out[out.index(before: fullRange.lowerBound)] == "/" { continue }
                let fullSurface = String(out[fullRange])
                let parts = fullSurface.split(separator: " ").map(String.init)
                let fileOnly = parts.last ?? fullSurface
                let fileRange: Range<String.Index>
                if parts.count == 2 {
                    let offset = fullSurface.count - fileOnly.count
                    fileRange = out.index(fullRange.lowerBound, offsetBy: offset)..<fullRange.upperBound
                } else {
                    fileRange = fullRange
                }

                // Check exact case-insensitive match on the filename token alone FIRST (never swallow "Open ", "in ", "my ").
                if let exact = fileTargets.first(where: { $0.lower == fileOnly.lowercased() }) {
                    if fileOnly != exact.raw { out.replaceSubrange(fileRange, with: exact.raw) }
                    continue
                }

                // Only try 2-word fuzzy snap ("formatter test.swift" -> "FormatterTests.swift") when:
                // (a) the leading word is NOT a prose preposition/verb/determiner, AND
                // (b) the 2-word span beats the 1-word filename by >= 0.15 similarity!
                guard parts.count == 2, !pathLeadBlockers.contains(parts[0].lowercased()) else { continue }
                let ext = fileOnly.split(separator: ".").last.map { $0.lowercased() } ?? ""
                let fullNorm = normalized(fullSurface)
                let fileNorm = normalized(fileOnly)

                var bestTarget: PathTarget?
                var bestScore: Double = 0.80
                for target in fileTargets where target.ext == ext {
                    let fullScore = similarity(fullNorm, target.norm, scratch: &scratch)
                    let aloneScore = similarity(fileNorm, target.norm, scratch: &scratch)
                    if fullScore >= bestScore && fullScore >= aloneScore + 0.15 {
                        bestScore = fullScore
                        bestTarget = target
                    }
                }
                if let best = bestTarget, fullSurface != best.raw {
                    out.replaceSubrange(fullRange, with: best.raw)
                }
            }

            // 3) Snap spoken "<stem words> dot <ext>" to standalone filenames visible on screen
            //    (e.g. "core ml data dot bin" / "core ML data dot bit" -> "coremldata.bin").
            if spokenDotRegex.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)) != nil {
                let wordMatches = spokenWord.matches(in: out, range: NSRange(out.startIndex..., in: out))
                struct WordTok {
                    let text: String
                    let lower: String
                    let range: Range<String.Index>
                }
                let toks: [WordTok] = wordMatches.compactMap { m in
                    guard let r = Range(m.range, in: out) else { return nil }
                    let s = String(out[r])
                    return WordTok(text: s, lower: s.lowercased(), range: r)
                }
                struct FileStemTarget {
                    let raw: String
                    let stemNorm: [UInt8]
                    let ext: String
                    let extBytes: [UInt8]
                }
                let stemTargets: [FileStemTarget] = fileTargets.compactMap { t in
                    guard let dotIdx = t.raw.lastIndex(of: ".") else { return nil }
                    let stem = String(t.raw[..<dotIdx])
                    let stemNorm = normalized(stem)
                    guard stemNorm.count >= 3, !t.ext.isEmpty else { return nil }
                    return FileStemTarget(raw: t.raw, stemNorm: stemNorm, ext: t.ext, extBytes: Array(t.ext.utf8))
                }
                var replacements: [(range: Range<String.Index>, text: String)] = []
                var idx = 1
                while idx < toks.count - 1 {
                    guard toks[idx].lower == "dot" else { idx += 1; continue }
                    let extTok = toks[idx + 1]
                    // Must be separated from "dot" by simple spaces (no punctuation/newline break).
                    let betweenDotAndExt = out[toks[idx].range.upperBound..<extTok.range.lowerBound]
                    guard betweenDotAndExt.allSatisfy({ $0 == " " }) else { idx += 1; continue }
                    let extBytes = Array(extTok.lower.utf8)

                    var best: (startIdx: Int, target: FileStemTarget, score: Double)?
                    let maxBack = min(4, idx)
                    for count in 1...maxBack {
                        let startIdx = idx - count
                        // Reject spans crossing sentence punctuation or leading with prose verbs/prepositions.
                        if pathLeadBlockers.contains(toks[startIdx].lower) { continue }
                        let spanBetween = out[toks[startIdx].range.lowerBound..<toks[idx].range.lowerBound]
                        if spanBetween.contains(where: { ",.!?;:\n/".contains($0) }) { break }

                        let stemJoined = toks[startIdx..<idx].map(\.lower).joined()
                        let stemNorm = normalized(stemJoined)
                        guard stemNorm.count >= 3 else { continue }

                        for target in stemTargets {
                            let exactExt = extTok.lower == target.ext
                            let closeExt = !exactExt && target.extBytes.count >= 3
                                && abs(extBytes.count - target.extBytes.count) <= 1
                                && similarity(extBytes, target.extBytes, scratch: &scratch) >= 0.65
                            guard exactExt || closeExt else { continue }
                            let stemScore = similarity(stemNorm, target.stemNorm, scratch: &scratch)
                            let threshold = exactExt ? 0.85 : 0.92
                            guard stemScore >= threshold else { continue }
                            let totalScore = stemScore + (exactExt ? 0.05 : 0)
                            if best == nil || totalScore > best!.score {
                                best = (startIdx, target, totalScore)
                            }
                        }
                    }
                    if let hit = best {
                        let span = toks[hit.startIdx].range.lowerBound..<extTok.range.upperBound
                        replacements.append((span, hit.target.raw))
                        idx += 2
                    } else {
                        idx += 1
                    }
                }
                for rep in replacements.reversed() {
                    out.replaceSubrange(rep.range, with: rep.text)
                }
            }
        }

        return out
    }
    /// Inline code spans already backticked on screen (`yap logs`, `DisfluencyCleaner`, `edit_logits`).
    private static let screenBacktick = try! NSRegularExpression(pattern: #"`([^`\n]{2,48})`"#)

    /// Extracts short code tokens/commands that literally appeared inside backticks on screen
    /// so we can preserve their inline code formatting when dictated back in a developer app.
    static func codeTokens(in texts: [String]) -> Set<String> {
        var found: Set<String> = []
        for text in texts {
            for match in screenBacktick.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let token = text[range].trimmingCharacters(in: .whitespaces)
                guard token.count >= 3, token.count <= 40, token.split(separator: " ").count <= 4 else { continue }
                // Skip ANY single ordinary English word (including capitalized UI labels like "Save", "Settings").
                if !token.contains(" "), isEveryday(token) { continue }
                found.insert(token)
            }
        }
        return found
    }
    /// Runs of letters or digits: "Re", "727".
    private static let alphanumeric = try! NSRegularExpression(pattern: #"[A-Za-z0-9]+"#)
    /// The same, with contractions and possessives kept whole: "don't", "it's", "Priya's". Split
    /// at the apostrophe, "don't" becomes the two non-words "don" and "t".
    private static let spokenWord = try! NSRegularExpression(pattern: #"[A-Za-z0-9]+(?:['’][A-Za-z]+)*"#)

    /// Identifiers on screen, most frequent first. Spoken as "re seven two seven", they are
    /// matched by their letters and digits rather than by sound.
    static func identifiers(in texts: [String]) -> [String] {
        var counts: [String: Int] = [:]
        for text in texts {
            for match in identifier.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                counts[String(text[range]), default: 0] += 1
            }
        }
        return counts.keys.sorted { counts[$0]! > counts[$1]! }.prefix(200).map { $0 }
    }

    /// Replaces words whose letters and digits exactly match a screen term but are written
    /// differently: "Re 727" → RE-727, "Fluid Audio" → FluidAudio. Also repairs single-word
    /// non-everyday phonetic/coarticulation mishearings of vocabulary terms ("Magbook" / "SmackBook"
    /// → "MacBook") while never mutating everyday English words, emails, URLs, or code paths.
    /// Needs no audio check, so it costs nothing.
    static func snap(_ text: String, to terms: [String], always: Set<String> = []) -> String {
        struct FuzzyTarget {
            let term: String
            let norm: [UInt8]
            let sound: [UInt8]
            let phonetic: [UInt8]
        }
        var targets: [[UInt8]: String] = [:]
        var fuzzyTargets: [FuzzyTarget] = []
        for term in terms {
            let key = normalized(term)
            if key.count >= 3, targets[key] == nil {
                targets[key] = term
                if key.count >= 5,
                   !term.contains(" "), !term.contains("/"), !term.contains("."), !term.contains("_"),
                   !term.contains(where: \.isNumber),
                   isTerm(term)
                {
                    let sound = soundKey(term)
                    if sound.count >= 3 {
                        fuzzyTargets.append(FuzzyTarget(
                            term: term, norm: key, sound: sound, phonetic: phoneticNormalized(term)))
                    }
                }
            }
        }
        guard !targets.isEmpty else { return text }
        let alwaysKeys = Set(always.map(normalized))

        let tokens = alphanumeric.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text)
        }
        var output = ""
        var cursor = text.startIndex
        var index = 0
        var scratch = DistanceScratch()
        while index < tokens.count {
            var matched = false
            // Prefer the longest span: "Re 727" over "Re".
            for length in stride(from: min(3, tokens.count - index), through: 1, by: -1) {
                let span = tokens[index..<(index + length)]
                // Only words separated by spaces or hyphens belong together.
                let range = span.first!.lowerBound..<span.last!.upperBound
                // Never mutate email addresses or URLs (`re727@example.com`).
                if isInsideEmailOrURL(range, in: text) { continue }
                let surface = String(text[range])
                guard length == 1 || surface.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" })
                else { continue }
                let normKey = normalized(surface)
                if let term = targets[normKey] {
                    guard surface != term else { continue }
                    let isIdentifier = term.contains(where: \.isNumber)
                    let isUserAlways = alwaysKeys.contains(normKey)
                    guard isIdentifier || length > 1 || (surface.lowercased() != term.lowercased() && surface.count != term.count)
                    else { continue }
                    if length > 1 && !isIdentifier && !isUserAlways {
                        // Never collapse spoken prose into lowercase-initial camelCase code variables
                        // ("org threads" -> "orgThreads") or 3+ hump UI component names ("Org Chat input" -> "OrgChatInput").
                        let isCamelCaseCode = term.first?.isLowercase == true && term.dropFirst().contains(where: \.isUppercase)
                        if isCamelCaseCode { continue }
                        let upperCount = term.filter(\.isUppercase).count
                        if length >= 3 && upperCount >= 3 { continue }
                        // Never merge everyday English words into a single-capitalized screen compound ("type check" -> "Typecheck"),
                        // while explicit user-vocabulary brands ("data dog" -> "Datadog", "cloud flare" -> "Cloudflare") still snap.
                        if upperCount == 1 && term.first?.isUppercase == true && span.allSatisfy({ isEveryday(String(text[$0])) }) { continue }
                    }
                    // "ACME server" is not the "acmeserver" in a URL: the capitals were heard.
                    guard !losesAcronym(span.map { text[$0] }, in: term) else { continue }
                    output += text[cursor..<range.lowerBound] + term
                    cursor = range.upperBound
                    index += length
                    matched = true
                    break
                } else if length == 1, !fuzzyTargets.isEmpty,
                          normKey.count >= 5,
                          !surface.contains(where: \.isNumber),
                          !isEveryday(surface),
                          !(surface.allSatisfy { $0.isUppercase || $0.isNumber }),
                          !isAdjacentToCodeSeparator(range, in: text),
                          !isPartOfEverydayContraction(range, in: text)
                {
                    let surfaceSound = soundKey(surface)
                    guard surfaceSound.count >= 3 else { continue }
                    let surfacePhon = phoneticNormalized(surface)
                    let hasLeadingS = normKey.first == UInt8(ascii: "s") && surfaceSound.first == UInt8(ascii: "S")
                    let droppedSound = hasLeadingS ? Array(surfaceSound.dropFirst()) : []
                    let droppedPhon = hasLeadingS ? Array(surfacePhon.dropFirst()) : []

                    var bestTerm: String?
                    var bestScore: Double = 0
                    for cand in fuzzyTargets {
                        if surfaceSound == cand.sound, normKey.first == cand.norm.first {
                            let rawSim = similarity(normKey, cand.norm, scratch: &scratch)
                            let phonSim = similarity(surfacePhon, cand.phonetic, scratch: &scratch)
                            let score = max(rawSim, phonSim)
                            if score >= 0.78 && score > bestScore {
                                bestScore = score
                                bestTerm = cand.term
                            }
                        } else if hasLeadingS,
                                  normKey.count >= 6,
                                  cand.norm.first != UInt8(ascii: "s"),
                                  normKey[1] == cand.norm[0],
                                  droppedSound == cand.sound
                        {
                            // Classic coarticulation from a preceding 's' ("this MacBook" -> "the SmackBook"):
                            // extra leading 's' on a non-everyday coinage whose remainder matches phonetically.
                            let rawSim = similarity(normKey, cand.norm, scratch: &scratch)
                            if rawSim >= 0.75 {
                                let droppedPhonSim = similarity(droppedPhon, cand.phonetic, scratch: &scratch)
                                if droppedPhonSim >= 0.85 && droppedPhonSim > bestScore {
                                    bestScore = droppedPhonSim
                                    bestTerm = cand.term
                                }
                            }
                        }
                    }
                    if let term = bestTerm, surface != term {
                        output += text[cursor..<range.lowerBound] + term
                        cursor = range.upperBound
                        index += 1
                        matched = true
                        break
                    }
                }
            }
            if !matched { index += 1 }
        }
        return output + text[cursor...]
    }

    /// True if `range` touches a path/code separator (`/`, `_`, `-`, or a code dot between alphanumerics).
    private static func isAdjacentToCodeSeparator(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let prevIdx = text.index(before: range.lowerBound)
            let prev = text[prevIdx]
            if prev == "/" || prev == "_" || prev == "-" { return true }
            if prev == ".", prevIdx > text.startIndex {
                let beforeDot = text[text.index(before: prevIdx)]
                if beforeDot.isLetter || beforeDot.isNumber { return true }
            }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if next == "/" || next == "_" || next == "-" { return true }
            if next == "." {
                let afterDot = text.index(after: range.upperBound)
                if afterDot < text.endIndex, text[afterDot].isLetter || text[afterDot].isNumber { return true }
            }
        }
        return false
    }

    /// True if `range` is the stem of an everyday English contraction (`"couldn't"`, `"wouldn't"`).
    private static func isPartOfEverydayContraction(_ range: Range<String.Index>, in text: String) -> Bool {
        guard range.upperBound < text.endIndex else { return false }
        let next = text[range.upperBound]
        guard next == "'" || next == "’" else { return false }
        var end = text.index(after: range.upperBound)
        while end < text.endIndex && text[end].isLetter {
            end = text.index(after: end)
        }
        guard end > text.index(after: range.upperBound) else { return false }
        return isEveryday(String(text[range.lowerBound..<end]))
    }

    /// Within-utterance entity consistency: if a recording already contains a canonical proper noun
    /// or domain term (e.g., "Mayank", "Codex", "Gemini", "OpenRouter"), unify phonetic/spelling
    /// near-misses elsewhere in the *same* recording ("my Yank" -> "Mayank", "codecs" -> "Codex",
    /// "Gemni" -> "Gemini", "open router" -> "OpenRouter"). Zero screen-noise risk because every
    /// target term was literally recognized in this same take.
    static func unifyWithinNote(_ text: String) -> String {
        let tokens = alphanumeric.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text)
        }
        guard tokens.count >= 4 else { return text }

        // Collect canonical proper nouns / unusual terms already recognized in this utterance,
        // along with occurrence counts so higher-frequency / real-spelling forms win over typos
        // (e.g. "Gemini" wins over "Gemni"; "Mayank" wins over "Mayan").
        let nonEntityCaps: Set<String> = [
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "january", "february", "march", "april", "june", "july", "august", "september",
            "october", "november", "december", "english", "indian", "american",
        ]
        var counts: [String: Int] = [:]
        var canonicalByLower: [String: String] = [:]
        var firstPos: [String: Int] = [:]
        for (idx, range) in tokens.enumerated() {
            let word = String(text[range])
            guard word.count >= 4 else { continue }
            // Never harvest a filename stem (`Updater` in `Updater.swift`) as a prose entity target;
            // otherwise everyday verbs like "Update" get rewritten to "Updater".
            if range.upperBound < text.endIndex, text[range.upperBound] == ".",
                idx + 1 < tokens.count,
                tokens[idx + 1].lowerBound == text.index(after: range.upperBound)
            {
                continue
            }
            let lower = word.lowercased()
            let midSentenceCap: Bool
            if idx > 0, word.first?.isUppercase == true, !word.allSatisfy(\.isUppercase), !nonEntityCaps.contains(lower) {
                let gap = text[tokens[idx - 1].upperBound..<range.lowerBound]
                midSentenceCap = !gap.contains(where: { ".!?\n:".contains($0) })
            } else {
                midSentenceCap = false
            }
            guard isTerm(word) || midSentenceCap else { continue }
            counts[lower, default: 0] += 1
            if canonicalByLower[lower] == nil {
                canonicalByLower[lower] = word
                firstPos[lower] = idx
            }
        }
        guard !canonicalByLower.isEmpty else { return text }

        // Precompute sound keys, normalized letter keys & ranking score for canonical terms.
        struct Target {
            let term: String
            let lower: String
            let norm: [UInt8]
            let sound: [UInt8]
            let count: Int
            let knownWord: Bool
            let firstIndex: Int

            func outranks(_ other: Target) -> Bool {
                if count != other.count { return count > other.count }
                if knownWord != other.knownWord { return knownWord }
                if norm.count != other.norm.count { return norm.count > other.norm.count }
                return firstIndex < other.firstIndex
            }
        }
        let targetByLower: [String: Target] = Dictionary(uniqueKeysWithValues: canonicalByLower.compactMap { lower, term in
            let norm = normalized(term)
            let sound = soundKey(term)
            guard norm.count >= 4, sound.count >= 3 else { return nil }
            let t = Target(
                term: term,
                lower: lower,
                norm: norm,
                sound: sound,
                count: counts[lower] ?? 1,
                knownWord: isEveryday(term),
                firstIndex: firstPos[lower] ?? 0
            )
            return (lower, t)
        })
        let targets = Array(targetByLower.values.sorted { $0.outranks($1) }.prefix(64))
        guard !targets.isEmpty else { return text }

        // Bucket targets by first normalized character so lookup is O(1) instead of O(N^2) on long notes.
        var byFirst: [UInt8: [Target]] = [:]
        for t in targets {
            if let first = t.norm.first { byFirst[first, default: []].append(t) }
        }
        let lowerFull = text.lowercased()

        var output = ""
        var cursor = text.startIndex
        var index = 0
        var scratch = DistanceScratch()

        while index < tokens.count {
            var replaced = false
            // Check 2-word spans first ("my Yank" -> "Mayank", "open router" -> "OpenRouter"),
            // then 1-word non-dictionary typos ("Gemni" -> "Gemini", "Mayan's" -> "Mayank's").
            for length in stride(from: min(2, tokens.count - index), through: 1, by: -1) {
                let spanRange = tokens[index].lowerBound..<tokens[index + length - 1].upperBound
                // Never mutate tokens inside an email address or URL (`bryan@example.com`).
                if isInsideEmailOrURL(spanRange, in: text) { continue }
                let surface = String(text[spanRange])
                guard length == 1 || surface.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }) else { continue }
                let surfaceLower = surface.lowercased()
                let surfaceNorm = normalized(surface)
                guard surfaceNorm.count >= 4, let firstByte = surfaceNorm.first, let bucket = byFirst[firstByte] else { continue }

                // CRITICAL safety rule: NEVER replace a single everyday English word ("apply" -> "Apple",
                // "strip" -> "Stripe", "rest" -> "Rust", "cloud" -> "Claude", "nation" -> "Notion", "codecs" -> "Codex").
                let surfaceEveryday = length == 1 && isEveryday(surface)
                let surfaceIsCap = surface.first?.isUppercase == true
                if length == 1 && surfaceEveryday && !surfaceIsCap { continue }

                let selfTarget = length == 1 ? targetByLower[surfaceLower] : nil
                let joinedSurface = length == 1 ? surface : String(surface.filter { $0.isLetter || $0.isNumber })
                let spanSound = soundKey(joinedSurface)
                guard spanSound.count >= 2 else { continue }

                for target in bucket {
                    if surfaceLower == target.lower { continue }
                    if let own = selfTarget, !target.outranks(own) { continue }

                    // Never merge two coordinated/contrasted names ("Brian and Bryan", "Christina and Christine").
                    if length == 1 && surfaceIsCap {
                        if lowerFull.contains("\(surfaceLower) and \(target.lower)")
                            || lowerFull.contains("\(target.lower) and \(surfaceLower)")
                            || lowerFull.contains("\(surfaceLower) or \(target.lower)")
                            || lowerFull.contains("\(target.lower) or \(surfaceLower)")
                        {
                            continue
                        }
                        // Two distinct known names ("Johnathan" & "Jonathan", "Christina" & "Christine", "Stephen" & "Stephan"):
                        // never overwrite a real everyday/dictionary word unless `surface` is mid-sentence (not just
                        // sentence-initial capitalization like "Update ...") and is a strict prefix typo of an
                        // unusual (non-dictionary) target ("Mayan" -> "Mayank")!
                        if surfaceEveryday {
                            let isSentenceStart = index == 0
                                || text[tokens[index - 1].upperBound..<spanRange.lowerBound].contains(where: { ".!?\n:".contains($0) })
                            let isPrefixTypo = !isSentenceStart && !target.knownWord
                                && target.norm.count == surfaceNorm.count + 1
                                && target.norm.starts(with: surfaceNorm)
                            guard isPrefixTypo else { continue }
                        }
                    }

                    // 1) Exact letters split into 2 words ("open router" -> "OpenRouter").
                    if length == 2 && surfaceNorm == target.norm {
                        output += text[cursor..<spanRange.lowerBound] + target.term
                        cursor = spanRange.upperBound
                        index += length
                        replaced = true
                        break
                    }

                    // 2) Exact same sound key + close letters ("my Yank" -> "Mayank", "Gemni" -> "Gemini").
                    if spanSound.count >= 3 && spanSound == target.sound {
                        let minSim = length == 2 ? 0.72 : 0.75
                        let sim = similarity(surfaceNorm, target.norm, scratch: &scratch)
                        if sim >= minSim {
                            if length == 2 {
                                let parts = surface.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                                if parts.contains(where: { similarity(normalized(String($0)), target.norm, scratch: &scratch) >= 0.8 }) {
                                    continue
                                }
                            }
                            output += text[cursor..<spanRange.lowerBound] + target.term
                            cursor = spanRange.upperBound
                            index += length
                            replaced = true
                            break
                        }
                    }

                    // 3) Single-character drop/typo on a non-dictionary proper-noun near-miss ("Mayan" -> "Mayank").
                    if length == 1 && target.norm.count >= 5 && !target.knownWord && abs(surfaceNorm.count - target.norm.count) <= 1 {
                        let sim = similarity(surfaceNorm, target.norm, scratch: &scratch)
                        if sim >= 0.82 {
                            output += text[cursor..<spanRange.lowerBound] + target.term
                            cursor = spanRange.upperBound
                            index += length
                            replaced = true
                            break
                        }
                    }
                }
                if replaced { break }
            }
            if !replaced { index += 1 }
        }
        return output + text[cursor...]
    }

    /// True if `range` lies inside an email address (`foo@bar.com`) or URL (`https://...`),
    /// which must never be mutated by entity/identifier snapping.
    static func isInsideEmailOrURL(_ range: Range<String.Index>, in text: String) -> Bool {
        var start = range.lowerBound
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isWhitespace { break }
            start = prev
        }
        var end = range.upperBound
        while end < text.endIndex && !text[end].isWhitespace {
            end = text.index(after: end)
        }
        let chunk = text[start..<end]
        return chunk.contains("@") || chunk.contains("://")
    }

    /// Whether writing these words as `term` would put a word heard in capitals into lowercase.
    private static func losesAcronym(_ words: [Substring], in term: String) -> Bool {
        words.contains { word in
            word.count >= 2 && word.allSatisfy { $0.isUppercase || $0.isNumber } && word.contains(where: \.isLetter)
                && !term.contains(word)
        }
    }

    // MARK: - Sound-alike phrases

    /// Phrases on screen keyed by how they sound, plus surrounding-context trigrams `(left, _, right)`
    /// so short misheard words inside an on-screen phrase ("Round or picker" with "Round org picker" on screen)
    /// snap accurately without risking false positives elsewhere. Built while the user talks.
    struct PhraseIndex: Sendable {
        fileprivate struct Candidate: Sendable {
            var phrase: String
            var lower: String
            var count: Int
            var priority: Int
        }
        fileprivate static let maxCandidatesPerKey = 6
        fileprivate var byKey: [[UInt8]: [Candidate]] = [:]
        /// Keyed by `"leftLower\0rightLower"` -> middle-word counts seen on screen.
        fileprivate var trigrams: [String: [String: (word: String, count: Int)]] = [:]
        var isEmpty: Bool { byKey.isEmpty && trigrams.isEmpty }
        var count: Int { byKey.count }

        /// Whether this exact phrase (case-insensitive) is on screen.
        func contains(phrase: String) -> Bool {
            guard !byKey.isEmpty else { return false }
            let key = Vocabulary.joinedSoundKey(Vocabulary.words(in: phrase).map(Vocabulary.soundKey)[...])
            guard let entries = byKey[key] else { return false }
            let target = phrase.lowercased()
            return entries.contains { $0.lower == target }
        }
    }

    /// Higher score for phrases containing non-everyday terms, acronyms ("UI"), or proper-noun
    /// capitalization ("UI Mocks") so ordinary phrases ("a mix") never shadow them on a shared key.
    private static func phrasePriority(_ words: ArraySlice<String>) -> Int {
        var score = 0
        if words.contains(where: { !isEveryday($0) }) { score += 4 }
        if words.contains(where: { word in
            word.count >= 2 && word.allSatisfy({ $0.isUppercase || $0.isNumber }) && word.contains(where: \.isLetter)
        }) {
            score += 3
        }
        if words.contains(where: { $0.contains(where: \.isUppercase) }) { score += 1 }
        return score
    }

    private static let clause = try! NSRegularExpression(pattern: #"[^.!?;:()\[\]{}"`|/\\\n•·]+"#)
    private static let trigramStopWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "is", "it", "on", "or", "and", "for", "be", "do", "go", "so",
        "no", "my", "we", "he", "me", "at", "by", "as", "if", "up", "us", "you", "are", "was", "not", "but",
        "can", "had", "has", "her", "him", "his", "how", "its", "our", "out", "she", "too", "use", "who",
        "all", "any", "this", "that", "with", "from", "they", "have", "been", "will", "just",
    ]
    private static let trigramAntonyms: Set<String> = [
        "on|off", "in|out", "up|down", "add|remove", "true|false", "yes|no", "and|or",
        "enable|disable", "open|close", "start|stop", "old|new", "min|max", "left|right",
        "light|dark", "first|second", "before|after", "push|pull", "read|write", "get|set",
    ]

    /// Every run of one to three words on screen, within a clause, by sound key + context trigrams.
    static func phraseIndex(from texts: [String], limit: Int = 30_000) -> PhraseIndex {
        var index = PhraseIndex()
        for text in texts {
            for match in clause.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let words = spokenWord.matches(in: text, range: NSRange(range, in: text)).compactMap {
                    Range($0.range, in: text).map { String(text[$0]) }
                }
                let keys = words.map(soundKey)
                for start in words.indices {
                    for length in 1...3 where start + length <= words.count {
                        let key = joinedSoundKey(keys[start..<(start + length)])
                        guard key.count >= 4 else { continue }
                        let span = words[start..<(start + length)]
                        let phrase = span.joined(separator: " ")
                        let lower = phrase.lowercased()
                        let priority = phrasePriority(span)
                        if var bucket = index.byKey[key] {
                            if let existingIndex = bucket.firstIndex(where: { $0.lower == lower }) {
                                bucket[existingIndex].count += 1
                                if priority > bucket[existingIndex].priority {
                                    bucket[existingIndex].phrase = phrase
                                    bucket[existingIndex].priority = priority
                                }
                            } else if bucket.count < PhraseIndex.maxCandidatesPerKey {
                                bucket.append(PhraseIndex.Candidate(phrase: phrase, lower: lower, count: 1, priority: priority))
                            } else if let worstIndex = bucket.indices.min(by: { lhs, rhs in
                                let a = bucket[lhs], b = bucket[rhs]
                                return a.priority != b.priority ? a.priority < b.priority : a.count < b.count
                            }), priority > bucket[worstIndex].priority {
                                bucket[worstIndex] = PhraseIndex.Candidate(phrase: phrase, lower: lower, count: 1, priority: priority)
                            }
                            index.byKey[key] = bucket
                        } else if index.byKey.count < limit {
                            index.byKey[key] = [PhraseIndex.Candidate(phrase: phrase, lower: lower, count: 1, priority: priority)]
                        }
                    }
                    if start + 2 < words.count, index.trigrams.count < limit {
                        let left = words[start].lowercased()
                        let mid = words[start + 1]
                        let right = words[start + 2].lowercased()
                        let hasContentFlank = (left.count >= 3 && !trigramStopWords.contains(left))
                            || (right.count >= 3 && !trigramStopWords.contains(right))
                        if hasContentFlank, mid.count >= 2, !mid.contains(where: \.isNumber) {
                            let triKey = left + "\0" + right
                            let midLow = mid.lowercased()
                            var bucket = index.trigrams[triKey] ?? [:]
                            if let cur = bucket[midLow] {
                                bucket[midLow] = (cur.word, cur.count + 1)
                            } else {
                                bucket[midLow] = (mid, 1)
                            }
                            index.trigrams[triKey] = bucket
                        }
                    }
                }
            }
        }
        return index
    }

    /// Swaps transcript phrases for on-screen phrases that sound the same but are spelled
    /// differently: with "yap logs" on screen, "Yeah, plugs" becomes "yap logs", and "Versal"
    /// becomes Vercel. A matching sound is only a hint, since the sound key drops vowels and
    /// many phrases share one; `plausibleSwapScore` decides. Costs nothing.
    static func soundAlike(_ text: String, phrases: PhraseIndex) -> String {
        guard !phrases.isEmpty else { return text }
        let tokens = spokenWord.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text)
        }
        let keys = tokens.map { soundKey(String(text[$0])) }
        var output = ""
        var cursor = text.startIndex
        var index = 0
        while index < tokens.count {
            var matched = false
            for length in stride(from: min(3, tokens.count - index), through: 1, by: -1) {
                let range = tokens[index].lowerBound..<tokens[index + length - 1].upperBound
                // Never slice across the middle of a hyphenated compound ("and re-release" -> "Andrew-release").
                if range.lowerBound > text.startIndex, text[text.index(before: range.lowerBound)] == "-" { continue }
                if range.upperBound < text.endIndex, text[range.upperBound] == "-" { continue }
                let surface = text[range]
                // Words may be split by a comma Parakeet added ("Yeah, plugs"), not by a sentence end.
                guard !surface.contains(where: { ".!?;:".contains($0) }) else { continue }
                let key = joinedSoundKey(keys[index..<(index + length)])
                guard key.count >= 4, let entries = phrases.byKey[key] else { continue }
                let surfaceString = String(surface)
                let surfaceNorm = normalized(surfaceString)
                // Same letters as any candidate on screen: nothing to fix here, or a spacing fix that `snap` handles.
                if entries.contains(where: { normalized($0.phrase) == surfaceNorm }) { continue }
                var best: (candidate: PhraseIndex.Candidate, score: Double, rank: Double)?
                for candidate in entries {
                    guard let score = plausibleSwapScore(surfaceString, candidate.phrase) else { continue }
                    let rank = score + Double(candidate.priority) * 0.015
                    if let current = best {
                        let better = rank != current.rank
                            ? rank > current.rank
                            : (candidate.priority != current.candidate.priority
                                ? candidate.priority > current.candidate.priority
                                : (candidate.count != current.candidate.count
                                    ? candidate.count > current.candidate.count
                                    : score > current.score))
                        if better { best = (candidate, score, rank) }
                    } else {
                        best = (candidate, score, rank)
                    }
                }
                guard let phrase = best?.candidate.phrase else { continue }
                // Replace only the words that differ, keeping the speaker's own words (and
                // their capitalisation) around them: "open div" → "open diff", not "Open diff".
                var screenWords = phrase.split(separator: " ").map(String.init)
                var first = index
                var last = index + length - 1
                while first < last, screenWords.count > 1,
                    text[tokens[first]].lowercased() == screenWords.first!.lowercased()
                {
                    screenWords.removeFirst()
                    first += 1
                }
                while last > first, screenWords.count > 1,
                    text[tokens[last]].lowercased() == screenWords.last!.lowercased()
                {
                    screenWords.removeLast()
                    last -= 1
                }
                output += text[cursor..<tokens[first].lowerBound] + screenWords.joined(separator: " ")
                cursor = tokens[last].upperBound
                index += length
                matched = true
                break
            }
            if !matched { index += 1 }
        }
        let soundMatched = output + text[cursor...]
        return snapContextualTrigrams(soundMatched, phrases: phrases)
    }

    /// Fixes a single misheard word when BOTH its left and right neighbors match an exact
    /// 3-word phrase on screen ("Round or picker" -> "Round org picker" with "Round org picker" on screen).
    private static func snapContextualTrigrams(_ text: String, phrases: PhraseIndex) -> String {
        guard !phrases.trigrams.isEmpty else { return text }
        let tokens = spokenWord.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text)
        }
        guard tokens.count >= 3 else { return text }

        var edits: [(Range<String.Index>, String)] = []
        var scratch = DistanceScratch()

        for i in 1..<(tokens.count - 1) {
            let span = tokens[i - 1].lowerBound..<tokens[i + 1].upperBound
            if text[span].contains(where: { ".!?;:\n".contains($0) }) { continue }
            let left = text[tokens[i - 1]].lowercased()
            let heard = String(text[tokens[i]])
            let right = text[tokens[i + 1]].lowercased()
            guard !heard.contains(where: \.isNumber) else { continue }

            let triKey = left + "\0" + right
            guard let candidates = phrases.trigrams[triKey] else { continue }
            let heardLow = heard.lowercased()
            if candidates[heardLow] != nil { continue }

            let heardNorm = normalized(heard)
            let heardSound = soundKey(heard)
            guard !heardNorm.isEmpty else { continue }

            var best: (word: String, count: Int, sim: Double)?
            for (candLow, entry) in candidates {
                if trigramAntonyms.contains("\(heardLow)|\(candLow)") || trigramAntonyms.contains("\(candLow)|\(heardLow)") {
                    continue
                }
                let candNorm = normalized(entry.word)
                guard !candNorm.isEmpty else { continue }
                let sim = similarity(heardNorm, candNorm, scratch: &scratch)
                let sameStart = heardNorm.first == candNorm.first
                let oneCharEdit = sameStart && abs(heardNorm.count - candNorm.count) <= 1 && max(heardNorm.count, candNorm.count) >= 3
                    && sim >= Double(max(heardNorm.count, candNorm.count) - 1) / Double(max(heardNorm.count, candNorm.count)) - 0.001
                let strongMatch = sim >= 0.65 && (sameStart || (!heardSound.isEmpty && heardSound == soundKey(entry.word)))
                guard oneCharEdit || strongMatch else { continue }
                if let current = best {
                    if entry.count > current.count || (entry.count == current.count && sim > current.sim) {
                        best = (entry.word, entry.count, sim)
                    }
                } else {
                    best = (entry.word, entry.count, sim)
                }
            }

            if let match = best {
                let keepScreenCase = match.word.allSatisfy(\.isUppercase)
                    || match.word.dropFirst().contains(where: \.isUppercase)
                let replacement: String
                if keepScreenCase {
                    replacement = match.word
                } else if heard.first?.isUppercase == true {
                    replacement = match.word.prefix(1).uppercased() + match.word.dropFirst().lowercased()
                } else {
                    replacement = match.word.lowercased()
                }
                edits.append((tokens[i], replacement))
            }
        }

        guard !edits.isEmpty else { return text }
        var out = text
        for (range, replacement) in edits.reversed() {
            out.replaceSubrange(range, with: replacement)
        }
        return out
    }

    /// Whether the words that differ could be one phrase misheard as the other, returning the
    /// match closeness when plausible and `nil` otherwise. A shared sound key is weak evidence:
    /// "I don't" and IDENTITY, "enable the" and ENABLED, "access to" and Exit all share one. So
    /// the letters must be close as well, and ordinary words are only traded for other ordinary
    /// words as a run of the same length ("Yeah, plugs" → "yap logs"), never one for one
    /// ("the locks" → "the logs") and never by merging or splitting them. Words may merge into a
    /// name only when the letters nearly match (using phonetic spelling normalization for
    /// non-everyday ASR coinages like "UIMAX" vs "UI Mocks").
    private static func plausibleSwapScore(_ heard: String, _ phrase: String) -> Double? {
        var heardWords = words(in: heard)
        var screenWords = words(in: phrase)
        while let first = heardWords.first, first.lowercased() == screenWords.first?.lowercased() {
            heardWords.removeFirst()
            screenWords.removeFirst()
        }
        while let last = heardWords.last, last.lowercased() == screenWords.last?.lowercased() {
            heardWords.removeLast()
            screenWords.removeLast()
        }
        guard !heardWords.isEmpty, !screenWords.isEmpty,
            !screenWords.contains(where: { $0.contains(where: \.isNumber) })
        else { return nil }
        // Never swap spoken prose into a lowercase-initial camelCase code variable ("subconscious thread" -> "subconsciousThreadId").
        if screenWords.contains(where: { $0.first?.isLowercase == true && $0.dropFirst().contains(where: \.isUppercase) }) {
            return nil
        }

        let heardJoined = heardWords.joined()
        let screenJoined = screenWords.joined()
        let screenKey = normalized(screenJoined)
        // "a message" is not iMessage: one of the words is nearly the term already, and the
        // other is only its neighbour.
        if heardWords.count > 1, screenWords.count == 1,
            heardWords.contains(where: { similarity(normalized($0), screenKey) >= 0.8 })
        {
            return nil
        }
        let rawCloseness = similarity(normalized(heardJoined), screenKey)
        let heardOrdinary = heardWords.allSatisfy(isEveryday)
        let screenOrdinary = screenWords.allSatisfy(isEveryday)
        // Never turn an everyday single English word ("start", "links", "stream", "is", "in") into a
        // proper noun or screen term ("Stuart", "Linux", "Seedream", "iOS") without CTC acoustic verification.
        if heardWords.count == 1 && heardOrdinary {
            return nil
        }
        // Only apply phonetic spelling normalization when the model heard a non-everyday coinage
        // ("UIMAX" vs "UI Mocks"); everyday English words keep strict orthographic guards.
        let closeness = heardOrdinary
            ? rawCloseness
            : max(rawCloseness, similarity(phoneticNormalized(heardJoined), phoneticNormalized(screenJoined)))
        if heardOrdinary && screenOrdinary {
            guard heardWords.count > 1 && heardWords.count == screenWords.count && closeness >= 0.6 else { return nil }
            let pairMatch = zip(heardWords, screenWords).allSatisfy {
                similarity(normalized($0), normalized($1)) >= 0.45
            }
            return pairMatch ? closeness : nil
        }
        // A name or product on screen for ordinary words, or a real word for one the model made
        // up. Folding several words into fewer, or the reverse, needs much closer letters:
        // "clawd does not" is not "Claude Sonnet", "and re" is not "Andrew".
        if heardWords.count != screenWords.count {
            let fusionStopWords: Set<String> = [
                "and", "or", "but", "the", "a", "an", "to", "of", "in", "on", "for", "with", "from",
                "is", "are", "was", "were", "be", "by", "at", "as", "if", "so", "no", "not", "it",
                "my", "we", "he", "me", "you", "they", "this", "that",
            ]
            if heardWords.count > screenWords.count,
                heardWords.contains(where: { fusionStopWords.contains($0.lowercased()) })
            {
                return nil
            }
            if heardOrdinary {
                return (!heard.contains(",") && !heard.contains("-") && closeness >= 0.85) ? closeness : nil
            }
            return closeness >= 0.7 ? closeness : nil
        }
        if heardWords.count >= 2 {
            // Require every differing word pair to have minimal orthographic resemblance so
            // "battery, it" never becomes "better auth" ("it" vs "auth" = 0.25).
            guard zip(heardWords, screenWords).allSatisfy({
                similarity(normalized($0), normalized($1)) >= 0.45
            }) else { return nil }
        }
        return closeness >= (heardOrdinary ? 0.65 : 0.5) ? closeness : nil
    }

    /// Lightweight phonetic spelling normalizer so consonant equivalents (`x`/`cks` → `ks`,
    /// `ck` → `k`, `ph` → `f`, `qu` → `kw`, hard `c` → `k`, collapsed repeated letters) score
    /// closely in Levenshtein similarity ("uimax" → "uimaks" vs "uimocks" → "uimoks" = 0.833).
    static func phoneticNormalized(_ text: String) -> [UInt8] {
        let letters = normalized(text)
        var out: [UInt8] = []
        out.reserveCapacity(letters.count + 2)
        func push(_ byte: UInt8) {
            if out.last != byte { out.append(byte) }
        }
        var index = 0
        while index < letters.count {
            let b = letters[index]
            let next = index + 1 < letters.count ? letters[index + 1] : 0
            switch b {
            case UInt8(ascii: "x"):
                push(UInt8(ascii: "k"))
                push(UInt8(ascii: "s"))
                index += 1
            case UInt8(ascii: "c"):
                if next == UInt8(ascii: "k") {
                    push(UInt8(ascii: "k"))
                    index += 2
                } else if next == UInt8(ascii: "h") {
                    push(UInt8(ascii: "c"))
                    push(UInt8(ascii: "h"))
                    index += 2
                } else if next == UInt8(ascii: "e") || next == UInt8(ascii: "i") || next == UInt8(ascii: "y") {
                    push(UInt8(ascii: "c"))
                    index += 1
                } else {
                    push(UInt8(ascii: "k"))
                    index += 1
                }
            case UInt8(ascii: "p") where next == UInt8(ascii: "h"):
                push(UInt8(ascii: "f"))
                index += 2
            case UInt8(ascii: "q") where next == UInt8(ascii: "u"):
                push(UInt8(ascii: "k"))
                push(UInt8(ascii: "w"))
                index += 2
            default:
                push(b)
                index += 1
            }
        }
        return out
    }

    fileprivate static func words(in text: String) -> [String] {
        spokenWord.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    /// A rough sound key: the consonant skeleton, with voiced and unvoiced pairs merged and
    /// vowels dropped, so "Yeah, plugs" and "yap logs" are both YPLKS.
    static func soundKey(_ word: String) -> [UInt8] {
        let letters = Array(word.lowercased().utf8.filter { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) })
        var key: [UInt8] = []
        func push(_ character: Character) {
            let byte = character.asciiValue!
            if key.last != byte { key.append(byte) }
        }
        var index = 0
        while index < letters.count {
            let letter = Character(UnicodeScalar(letters[index]))
            let next = index + 1 < letters.count ? Character(UnicodeScalar(letters[index + 1])) : nil
            let soft = next.map { "eiy".contains($0) } ?? false
            var consumed = 1
            switch letter {
            case "0"..."9": push(letter)
            case "a", "e", "i", "o", "u": if index == 0 { push("A") }
            case "y": if index == 0 { push("Y") }
            case "w": if index == 0 { push("W") }
            case "h": if index == 0 { push("H") }
            case "c":
                if next == "h" { push("X"); consumed = 2 } else if next == "k" { push("K"); consumed = 2 }
                else { push(soft ? "S" : "K") }
            case "s": if next == "h" { push("X"); consumed = 2 } else { push("S") }
            case "t": if next == "h" { push("T"); consumed = 2 } else { push("T") }
            case "p": if next == "h" { push("F"); consumed = 2 } else { push("P") }
            case "g": if next == "h" { consumed = 2 } else { push(soft ? "J" : "K") }
            case "b": push("P")
            case "d": push("T")
            case "j": push("J")
            case "k", "q": push("K")
            case "v", "f": push("F")
            case "z": push("S")
            case "x": push("K"); push("S")
            case "l", "m", "n", "r": push(Character(letter.uppercased()))
            default: break
            }
            index += consumed
        }
        return key
    }

    fileprivate static func joinedSoundKey(_ keys: ArraySlice<[UInt8]>) -> [UInt8] {
        var joined: [UInt8] = []
        for key in keys {
            for byte in key where joined.last != byte { joined.append(byte) }
        }
        return joined
    }

    // MARK: - Near misses

    /// Whether a word is ordinary English. Contractions count when the word they shorten does
    /// ("don't", "it's", "we'll"); the word list has none of them. A name's possessive does not.
    static func isEveryday(_ word: String) -> Bool {
        let lower = word.lowercased().replacingOccurrences(of: "’", with: "'")
        if let apostrophe = lower.firstIndex(of: "'") {
            let stem = String(lower[..<apostrophe])
            let ending = String(lower[lower.index(after: apostrophe)...])
            guard contractionEndings.contains(ending) else { return false }
            if ending == "t" { return negations.contains(stem) || (stem.hasSuffix("n") && isEveryday(String(stem.dropLast()))) }
            return isEveryday(stem)
        }
        let letters = lower.filter { $0.isLetter }
        return !letters.isEmpty && english?.contains(letters) == true
    }

    private static let contractionEndings: Set<String> = ["t", "s", "re", "ll", "ve", "d", "m"]
    /// "can't", "won't", "shan't", "ain't": the part before "'t" is not the word plus "n".
    private static let negations: Set<String> = ["can", "won", "shan", "ain"]

    /// Transcript words that look like a mishearing of a vocabulary term (see `looksLikeMishearing`), plus
    /// learned terms whose exact Class A alias was heard (`aliases`: heard lowercased → term) and learned
    /// Class B terms whose everyday trigger word was heard (`classBTriggers`: heard lowercased → terms), so
    /// the audio check runs for "broad" even though "prod" is an everyday word.
    static func nearMisses(
        in text: String, terms: [String], aliases: [String: String] = [:], classBTriggers: [String: [String]] = [:]
    ) -> [String] {
        // Whole words, so that "don't" is not read as the non-words "don" and "t".
        let words = Array(self.words(in: text).prefix(300))
        var learned: [String] = []
        if !aliases.isEmpty || !classBTriggers.isEmpty {
            let lowered = words.map { $0.lowercased() }
            for (index, word) in lowered.enumerated() {
                let pair = index + 1 < lowered.count ? word + " " + lowered[index + 1] : nil
                for key in [word, pair].compactMap({ $0 }) {
                    if let term = aliases[key], !learned.contains(term) { learned.append(term) }
                    for term in classBTriggers[key] ?? [] where !learned.contains(term) { learned.append(term) }
                }
            }
        }
        let fuzzy = nearMisses(words: words, terms: terms)
        return learned + fuzzy.filter { !learned.contains($0) }
    }

    private static func nearMisses(words: [String], terms: [String]) -> [String] {
        let targets: [(term: String, key: [UInt8], letters: [Int], words: Int)] = terms.compactMap { term in
            let key = normalized(term)
            guard key.count >= 4 else { return nil }
            return (term, key, letterCounts(key), max(1, term.split(separator: " ").count))
        }
        guard !words.isEmpty, !targets.isEmpty else { return [] }

        // Every run of one to four words, with its letters run together.
        let wordKeys = words.map(normalized)
        let wordEveryday = words.map(isEveryday)
        var spans: [Span] = []
        for start in words.indices {
            for length in 1...4 where start + length <= words.count {
                let range = start..<(start + length)
                let key = Array(wordKeys[range].joined())
                spans.append(
                    Span(
                        key: key, letters: letterCounts(key), wordKeys: Array(wordKeys[range]),
                        everyday: length == 1 && wordEveryday[start],
                        text: words[range].joined(separator: " ")))
            }
        }

        var found: [String] = []
        var scratch = DistanceScratch()
        for target in targets {
            for span in spans where span.wordKeys.count <= target.words + 2 {
                // Exact letters written differently ("RE727", "Fluid Audio") are fixed by `snap`
                // for free; no need to wait for the audio check.
                if span.key == target.key { continue }
                let longest = max(span.key.count, target.key.count)
                guard couldBeSimilar(span.letters, target.letters, longest: longest) else { continue }
                if matches(span, term: target.term, termKey: target.key, scratch: &scratch) {
                    found.append(target.term)
                    break
                }
            }
        }
        return found
    }

    private struct Span {
        let key: [UInt8]
        let letters: [Int]
        let wordKeys: [[UInt8]]
        let everyday: Bool
        let text: String
    }

    /// Whether `heard` is plausibly `term` misheard. The more ordinary the heard words, the
    /// closer they must be:
    /// - the same letters spaced or joined differently: "Fluid Audio" for FluidAudio;
    /// - an unusual word, loosely: "superbase" for Supabase, "Shaden" for shadcn;
    /// - several words run together, closely: "change lock" for changelog, "super base" for Supabase;
    /// - a single everyday word, only if nearly identical, so "refactor" never becomes React,
    ///   or if it sounds exactly like a name on screen: "cloud" for Claude.
    /// Case-only differences never count.
    static func looksLikeMishearing(_ heard: String, of term: String) -> Bool {
        var scratch = DistanceScratch()
        return looksLikeMishearing(heard, of: term, scratch: &scratch)
    }

    static func looksLikeMishearing(_ heard: String, of term: String, scratch: inout DistanceScratch) -> Bool {
        let wordKeys = heard.split(separator: " ").map { normalized(String($0)) }
        let key = Array(wordKeys.joined())
        let span = Span(
            key: key, letters: letterCounts(key), wordKeys: wordKeys,
            everyday: wordKeys.count == 1 && isEveryday(heard), text: heard)
        return matches(span, term: term, termKey: normalized(term), scratch: &scratch)
    }

    private static func matches(_ span: Span, term: String, termKey: [UInt8], scratch: inout DistanceScratch) -> Bool {
        guard termKey.count >= 4, !span.key.isEmpty else { return false }
        if span.key == termKey { return span.text.lowercased() != term.lowercased() }

        let score = similarity(span.key, termKey, scratch: &scratch)
        if span.wordKeys.count > 1 {
            guard score >= 0.75 else { return false }
            // The term with a neighbouring word ("a React", "the Supabase") is not a mishearing.
            return !span.wordKeys.contains { similarity($0, termKey, scratch: &scratch) >= 0.8 }
        }
        if span.everyday {
            // The model heard a real word. "message" with iMessage on screen, or "thread" with
            // Threads, is that word and not a mishearing of the longer one.
            guard !span.key.starts(with: termKey), !termKey.starts(with: span.key),
                !span.key.reversed().starts(with: termKey.reversed()), !termKey.reversed().starts(with: span.key.reversed())
            else { return false }
            if score >= 0.85 { return true }
            // A real word that sounds just like a name on screen: "cloud" with Claude there.
            // The letters cannot settle it, so the audio check does. A name of two consonants
            // shares its sound with too many words ("call", "cool", "kale") to wait on the audio for.
            let sound = soundKey(term)
            return score >= 0.5 && sound.count >= 3 && !isEveryday(term) && soundKey(span.text) == sound
        }
        // A word the model made up: close letters, or looser letters with the same sound and
        // the same start ("Versal" for Vercel, "Lina" for Leena, "Yersh" for yash, but "Tanya" is not Danna).
        if score >= 0.7 { return true }
        if score >= 0.6 && span.key.first == termKey.first {
            let spanSound = soundKey(span.text)
            let termSound = soundKey(term)
            if spanSound == termSound { return true }
            if nonRhoticSoundKey(spanSound) == nonRhoticSoundKey(termSound) { return true }
        }
        return false
    }

    /// Drops non-initial `R` from a sound key so intrusive r-colored vowels in non-English
    /// mishearings ("Yersh" vs "yash") still match their target name.
    private static func nonRhoticSoundKey(_ key: [UInt8]) -> [UInt8] {
        guard key.count > 1 else { return key }
        let r = UInt8(ascii: "R")
        var out: [UInt8] = [key[0]]
        for byte in key.dropFirst() where byte != r && out.last != byte {
            out.append(byte)
        }
        return out
    }

    /// Whether to accept the audio check's suggestion to replace `heard` with `term`. A learned Class A alias
    /// ("Ania" for Anya) is accepted exactly. Terms in `blocked` (learned Class B terms such as "prod" or
    /// "Claude" that are not otherwise on screen) are never accepted here: those are applied only by
    /// `LearnedRules` when the context supports them.
    static func acceptsReplacement(
        of heard: String, with term: String, aliases: [String: String] = [:], blocked: Set<String> = []
    ) -> Bool {
        let heardKey = heard.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if let aliased = aliases[heardKey], aliased.lowercased() == term.lowercased() { return true }
        if blocked.contains(term.lowercased()) { return false }
        return looksLikeMishearing(heard, of: term)
    }

    /// Applies accepted replacements to the transcript, keeping its punctuation.
    static func apply(
        _ replacements: [(heard: String, term: String)], to text: String, aliases: [String: String] = [:],
        blocked: Set<String> = []
    ) -> (text: String, count: Int) {
        var text = text
        var count = 0
        for (heard, term) in replacements
        where acceptsReplacement(of: heard, with: term, aliases: aliases, blocked: blocked) {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: heard) + "\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                let range = Range(match.range, in: text)
            else { continue }
            // A misheard "Anushaa's" is Anusha's, not Anusha.
            let heardEnding = possessiveEnding(of: heard)
            text.replaceSubrange(range, with: possessiveEnding(of: term).isEmpty ? term + heardEnding : term)
            count += 1
        }
        return (text, count)
    }

    private static func possessiveEnding(of word: String) -> String {
        for ending in ["'s", "’s"] where word.lowercased().hasSuffix(ending) { return String(word.suffix(2)) }
        return ""
    }

    /// How often each letter and digit appears.
    private static func letterCounts(_ key: [UInt8]) -> [Int] {
        var counts = [Int](repeating: 0, count: 36)
        for byte in key { counts[byte >= 97 ? Int(byte) - 97 : Int(byte) - 48 + 26] += 1 }
        return counts
    }

    /// Half the difference in letter counts never exceeds the edit distance, so this rules out
    /// most pairs without running the full comparison.
    private static func couldBeSimilar(_ a: [Int], _ b: [Int], longest: Int) -> Bool {
        var difference = 0
        for index in 0..<36 { difference += abs(a[index] - b[index]) }
        return Double(difference) / 2 <= 0.4 * Double(longest)
    }

    /// Reused buffers, so comparing hundreds of words does not allocate for each pair.
    struct DistanceScratch {
        var previous: [Int] = []
        var current: [Int] = []
    }

    private static func normalized(_ text: String) -> [UInt8] {
        Array(text.lowercased().utf8.filter { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) })
    }

    /// 1 minus the edit distance over the longer length.
    static func similarity(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var scratch = DistanceScratch()
        return similarity(a, b, scratch: &scratch)
    }

    static func similarity(_ a: [UInt8], _ b: [UInt8], scratch: inout DistanceScratch) -> Double {
        let longest = max(a.count, b.count)
        guard longest > 0 else { return 1 }
        // Too different in length to reach the threshold; skip the full comparison.
        if Double(abs(a.count - b.count)) / Double(longest) > 0.4 { return 0 }
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if scratch.previous.count < b.count + 1 {
            scratch.previous = [Int](repeating: 0, count: b.count + 1)
            scratch.current = [Int](repeating: 0, count: b.count + 1)
        }
        for j in 0...b.count { scratch.previous[j] = j }
        for i in 1...a.count {
            scratch.current[0] = i
            for j in 1...b.count {
                let substitution = scratch.previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                scratch.current[j] = min(substitution, scratch.previous[j] + 1, scratch.current[j - 1] + 1)
            }
            swap(&scratch.previous, &scratch.current)
        }
        return 1 - Double(scratch.previous[b.count]) / Double(longest)
    }
}
