import Foundation
import NaturalLanguage

/// One correction the user made to text Yap pasted (e.g. "Ania" → "Anya", "super base" → "Supabase",
/// "broad" → "prod"), already filtered and classified. `LearnedStore` decides when it becomes a rule.
///
/// Privacy & safety:
/// - Only the single field that received Yap's paste is inspected (see `EditObserver`).
/// - Literal words are only logged in debug mode.
/// - Meaning changes ("five" → "six"), antonyms, inflections, whole-sentence rewrites, sentence-start
///   capitalisation and stop-word swaps are never learned.
struct LearnedCorrection: Equatable, Sendable {
    /// What Yap typed (the misheard word or words).
    let wrong: String
    /// What the user changed it to.
    let right: String
    let kind: LearnedKind
    /// Up to two lowercased content words just before / after the fix, nearest first.
    var before: [String] = []
    var after: [String] = []

    /// Class A (spelling/term): safe to apply everywhere after one sighting.
    var isUnusualTerm: Bool { kind.isClassA }
}

/// A learned rule Yap applied to a pasted dictation, so an edit back to `heard` counts as a revert.
struct AppliedLearnedRule: Equatable, Sendable {
    let id: String
    let heard: String
    let intended: String
}

/// A context-only (Class B) `heard` word that Yap pasted without changing, so leaving it untouched
/// counts as negative evidence (`kept`).
struct ObservedLearnedWord: Equatable, Sendable {
    let id: String
    let heard: String
}

/// What one finished edit-watch produced.
struct EditOutcome: Equatable, Sendable {
    var corrections: [LearnedCorrection] = []
    /// IDs of applied rules the user edited back to what was heard.
    var reverts: [String] = []
    /// IDs of Class B entries whose `heard` word was pasted and left alone.
    var keeps: [String] = []
    var hunkCount = 0
    /// Corrections dropped because the misheard word only appeared after local AI polish.
    var skippedPolish = 0

    var isEmpty: Bool { corrections.isEmpty && reverts.isEmpty && keeps.isEmpty }
}

enum EditDiff {
    static let stopWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "is", "it", "on", "or", "and", "for", "be", "do", "go", "so",
        "no", "my", "we", "he", "me", "at", "by", "as", "if", "up", "us", "you", "are", "was", "not", "but",
        "can", "had", "has", "her", "him", "his", "how", "its", "our", "out", "she", "too", "use", "who",
        "all", "any", "one", "two", "this", "that", "with", "from", "they", "have", "been", "will", "just",
        "like", "what", "when", "your", "were", "then", "than", "into", "also", "more", "some", "them",
        "here", "there", "where", "which", "would", "could", "should", "about", "their", "these", "those",
        "i", "am", "i'm", "it's", "let's", "please",
    ]

    // MARK: - Normalisation & tokens

    /// Normalises what Accessibility reports so it matches what Yap pasted: Chromium/Electron
    /// non-breaking spaces, zero-width characters, inline attachment chips (`U+FFFC`), curly quotes,
    /// Windows newlines, and the doubled newlines rich editors produce between paragraph nodes.
    static func normalizeForMatching(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var lastWasNewline = false
        for scalar in text.unicodeScalars {
            let mapped: String
            switch scalar {
            case "\u{00A0}", "\u{202F}", "\u{2007}", "\u{2009}", "\u{FFFC}": mapped = " "
            case "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}": mapped = ""
            case "\u{2018}", "\u{2019}", "\u{02BC}": mapped = "'"
            case "\u{201C}", "\u{201D}": mapped = "\""
            case "\r", "\u{2028}", "\u{2029}": mapped = "\n"
            default: mapped = String(scalar)
            }
            if mapped == "\n" {
                if lastWasNewline { continue }
                lastWasNewline = true
            } else if !mapped.isEmpty {
                lastWasNewline = false
            }
            out += mapped
        }
        return out
    }

    struct Token: Equatable {
        let text: String
        /// Lowercased, with a trailing possessive removed, for matching.
        let key: String
        let range: Range<String.Index>
    }

    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}]+(?:['’.+#-][\p{L}\p{N}]+)*"#)

    /// Words with their ranges. Keeps apostrophes and intra-word hyphens/dots/pluses ("fal.ai", "C++", "don't").
    static func tokens(in text: String) -> [Token] {
        tokenPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let word = String(text[range])
            return Token(text: word, key: matchKey(word), range: range)
        }
    }

    static func matchKey(_ word: String) -> String {
        var lower = word.lowercased()
        for ending in ["'s", "’s"] where lower.hasSuffix(ending) && lower.count > 2 {
            lower.removeLast(2)
            break
        }
        return lower
    }

    private static func words(_ text: String) -> [String] {
        tokens(in: text).map(\.text)
    }

    // MARK: - Locating the pasted span

    /// Token anchors around the pasted text: up to four words before it and after it. Whitespace-only
    /// context (such as Yap's own trailing space) produces empty anchors.
    struct Anchors: Equatable, Sendable {
        var prefixTail: [String]
        var suffixHead: [String]
        /// Character offset where the paste started, used to pick between repeated anchors.
        var startOffset: Int?

        static let empty = Anchors(prefixTail: [], suffixHead: [], startOffset: nil)
    }

    static let anchorTokenCount = 4

    static func anchors(prefix: String, suffix: String) -> Anchors {
        let prefixTokens = tokens(in: normalizeForMatching(prefix))
        let suffixTokens = tokens(in: normalizeForMatching(suffix))
        return Anchors(
            prefixTail: prefixTokens.suffix(anchorTokenCount).map(\.key),
            suffixHead: suffixTokens.prefix(anchorTokenCount).map(\.key),
            startOffset: normalizeForMatching(prefix).count)
    }

    /// Where Yap's paste landed in a field, found right after pasting.
    struct Baseline: Equatable, Sendable {
        /// The pasted text as the field shows it.
        let span: String
        let anchors: Anchors
    }

    /// Finds `pasted` in `field`. When it appears more than once, the occurrence ending nearest the caret
    /// wins; when it does not appear verbatim (rich editors restyle `backticks`, swap characters), an
    /// in-order token window covering at least 65% of the pasted words is used instead.
    static func baseline(pasted: String, in field: String, caret: Int? = nil) -> Baseline? {
        let field = normalizeForMatching(field)
        var target = normalizeForMatching(pasted).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        var ranges = occurrences(of: target, in: field)
        if ranges.isEmpty, target.contains("`") {
            let plain = target.replacingOccurrences(of: "`", with: "")
            let plainRanges = occurrences(of: plain, in: field)
            if !plainRanges.isEmpty {
                target = plain
                ranges = plainRanges
            }
        }
        let chosen: Range<String.Index>
        if ranges.isEmpty {
            guard let window = overlapWindow(pastedKeys: tokens(in: target).map(\.key), in: field, hint: caret)
            else { return nil }
            chosen = window
        } else if ranges.count > 1, let caret {
            chosen = ranges.min { a, b in
                abs(field.distance(from: field.startIndex, to: a.upperBound) - caret)
                    < abs(field.distance(from: field.startIndex, to: b.upperBound) - caret)
            }!
        } else {
            chosen = ranges.last!
        }
        var anchors = anchors(prefix: String(field[..<chosen.lowerBound]), suffix: String(field[chosen.upperBound...]))
        anchors.startOffset = field.distance(from: field.startIndex, to: chosen.lowerBound)
        return Baseline(span: String(field[chosen]), anchors: anchors)
    }

    private static func occurrences(of target: String, in text: String) -> [Range<String.Index>] {
        guard !target.isEmpty else { return [] }
        var found: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex, let range = text.range(of: target, range: searchStart..<text.endIndex) {
            found.append(range)
            searchStart = range.upperBound
        }
        return found
    }

    /// Convenience for callers holding the raw text around the paste.
    static func extractEditedSpan(pasted: String, prefix: String, suffix: String, from fieldAfter: String) -> String? {
        extractEditedSpan(pasted: pasted, anchors: anchors(prefix: prefix, suffix: suffix), from: fieldAfter)
    }

    /// Extracts the current (possibly edited) version of the pasted text from the field using token anchors.
    /// Returns nil when the field is empty or the paste can no longer be found.
    static func extractEditedSpan(pasted: String, anchors: Anchors, from fieldAfter: String, caret: Int? = nil) -> String? {
        let field = normalizeForMatching(fieldAfter)
        guard !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let toks = tokens(in: field)
        let pastedKeys = tokens(in: normalizeForMatching(pasted)).map(\.key)
        let hint = anchors.startOffset ?? caret

        if anchors.prefixTail.isEmpty && anchors.suffixHead.isEmpty {
            return field.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var startChar = field.startIndex
        var startToken = 0
        if !anchors.prefixTail.isEmpty {
            var tail = anchors.prefixTail
            var matches = sequenceMatches(tail, in: toks, from: 0)
            if matches.isEmpty, tail.count > 2 {
                tail = Array(tail.suffix(2))
                matches = sequenceMatches(tail, in: toks, from: 0)
            }
            guard !matches.isEmpty else {
                return fallbackSpan(pastedKeys: pastedKeys, field: field, hint: hint)
            }
            let pick: Int
            if matches.count > 1, let hint {
                pick = matches.min { a, b in
                    abs(field.distance(from: field.startIndex, to: toks[a + tail.count - 1].range.upperBound) - hint)
                        < abs(field.distance(from: field.startIndex, to: toks[b + tail.count - 1].range.upperBound) - hint)
                }!
            } else {
                pick = matches.count > 1 ? bestStart(matches, length: tail.count, pastedKeys: pastedKeys, toks: toks) : matches[0]
            }
            startToken = pick + tail.count
            startChar = toks[pick + tail.count - 1].range.upperBound
        }

        var endChar = field.endIndex
        if !anchors.suffixHead.isEmpty {
            var head = anchors.suffixHead
            var matches = sequenceMatches(head, in: toks, from: startToken)
            if matches.isEmpty, head.count > 2 {
                head = Array(head.prefix(2))
                matches = sequenceMatches(head, in: toks, from: startToken)
            }
            guard let first = matches.first else {
                return fallbackSpan(pastedKeys: pastedKeys, field: field, hint: hint)
            }
            endChar = toks[first].range.lowerBound
        }
        guard startChar <= endChar else { return nil }
        let span = trimSeparators(String(field[startChar..<endChar]))
        return span.isEmpty ? nil : span
    }

    /// Punctuation that belongs to the anchor words around a paste, not to the paste ("Hey team, |Check…").
    private static let leadingSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.;:!?)]}"))
    private static let trailingSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "([{"))

    private static func trimSeparators(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars
        while let first = scalars.first, leadingSeparators.contains(first) { scalars.removeFirst() }
        while let last = scalars.last, trailingSeparators.contains(last) { scalars.removeLast() }
        return String(scalars)
    }

    /// When the anchor before the paste repeats, prefer the occurrence whose following words best match the paste.
    private static func bestStart(_ starts: [Int], length: Int, pastedKeys: [String], toks: [Token]) -> Int {
        var best = starts[0]
        var bestScore = -1
        for start in starts {
            let from = start + length
            let window = toks[from..<min(toks.count, from + pastedKeys.count)].map(\.key)
            let score = lcsLength(pastedKeys, window)
            if score > bestScore {
                bestScore = score
                best = start
            }
        }
        return best
    }

    private static func fallbackSpan(pastedKeys: [String], field: String, hint: Int?) -> String? {
        guard let range = overlapWindow(pastedKeys: pastedKeys, in: field, hint: hint) else { return nil }
        let span = String(field[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return span.isEmpty ? nil : span
    }

    private static func sequenceMatches(_ keys: [String], in toks: [Token], from start: Int) -> [Int] {
        guard !keys.isEmpty, toks.count >= keys.count, start <= toks.count - keys.count else { return [] }
        var found: [Int] = []
        for index in start...(toks.count - keys.count) {
            var ok = true
            for offset in 0..<keys.count where toks[index + offset].key != keys[offset] {
                ok = false
                break
            }
            if ok { found.append(index) }
        }
        return found
    }

    /// The token window in `field` that best matches `pastedKeys` in order (LCS), when it covers at least
    /// 65% of the pasted words. Expanded to where the paste's first and last words should sit, so an
    /// edited first or last word is still inside the span.
    static func overlapWindow(pastedKeys: [String], in field: String, hint: Int?) -> Range<String.Index>? {
        let n = pastedKeys.count
        guard n > 0, n <= 200 else { return nil }
        let toks = tokens(in: field)
        guard !toks.isEmpty else { return nil }
        let keySet = Set(pastedKeys)
        var best: (score: Int, start: Int, end: Int, distance: Int)?
        var seeds = 0
        for seed in toks.indices where keySet.contains(toks[seed].key) {
            seeds += 1
            if seeds > 400 { break }
            let windowEnd = min(toks.count, seed + n + 4)
            let window = toks[seed..<windowEnd].map(\.key)
            guard let alignment = lcsAlignment(pastedKeys, window), alignment.count > 0 else { continue }
            let firstPasted = alignment.firstA
            let lastPasted = alignment.lastA
            let start = max(0, seed - firstPasted)
            let end = min(toks.count - 1, seed + alignment.lastB + (n - 1 - lastPasted))
            let offset = field.distance(from: field.startIndex, to: toks[start].range.lowerBound)
            let distance = hint.map { abs(offset - $0) } ?? 0
            if best == nil || alignment.count > best!.score
                || (alignment.count == best!.score && distance < best!.distance)
            {
                best = (alignment.count, start, end, distance)
            }
        }
        guard let best, Double(best.score) / Double(n) >= 0.65 else { return nil }
        return toks[best.start].range.lowerBound..<toks[best.end].range.upperBound
    }

    private struct Alignment {
        let count: Int
        let firstA: Int
        let lastA: Int
        let lastB: Int
    }

    private static func lcsAlignment(_ a: [String], _ b: [String]) -> Alignment? {
        let m = a.count, n = b.count
        guard m > 0, n > 0 else { return nil }
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        guard dp[0][0] > 0 else { return nil }
        var i = 0, j = 0
        var firstA = -1, lastA = 0, lastB = 0
        while i < m && j < n {
            if a[i] == b[j] {
                if firstA < 0 { firstA = i }
                lastA = i
                lastB = j
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return Alignment(count: dp[0][0], firstA: max(0, firstA), lastA: lastA, lastB: lastB)
    }

    static func lcsLength(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        var current = previous
        for i in 1...a.count {
            for j in 1...b.count {
                current[j] = a[i - 1] == b[j - 1] ? previous[j - 1] + 1 : max(previous[j], current[j - 1])
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// Fraction of `reference`'s words still present, in order, in `text`.
    static func tokenOverlap(_ reference: String, _ text: String) -> Double {
        let a = tokens(in: normalizeForMatching(reference)).map(\.key)
        let b = tokens(in: normalizeForMatching(text)).map(\.key)
        guard !a.isEmpty else { return b.isEmpty ? 1 : 0 }
        guard !b.isEmpty else { return 0 }
        if a.count > 300 || b.count > 300 {
            let bs = Set(b)
            return Double(a.filter { bs.contains($0) }.count) / Double(a.count)
        }
        return Double(lcsLength(a, b)) / Double(a.count)
    }

    /// True when `candidate` is still an edited version of `baseline` rather than a post-send placeholder
    /// or unrelated message. Short 1–2 word pastes ("Ania" → "Anya", "super base" → "Supabase") have 0%
    /// exact token overlap when fixed, so they are allowed when they form a plausible correction or revert.
    static func isLikelySameSpan(
        baseline: String, candidate: String, applied: [AppliedLearnedRule] = []
    ) -> Bool {
        if tokenOverlap(baseline, candidate) >= 0.5 { return true }
        let baseTokens = tokens(in: normalizeForMatching(baseline))
        let candTokens = tokens(in: normalizeForMatching(candidate))
        guard (1...2).contains(baseTokens.count), (1...2).contains(candTokens.count) else { return false }
        let outcome = analyze(original: baseline, edited: candidate, applied: applied)
        return !outcome.corrections.isEmpty || !outcome.reverts.isEmpty
    }

    /// How many times the word sequence `phrase` appears in `text` (case-insensitive, possessive-insensitive).
    static func count(of phrase: String, in text: String) -> Int {
        let keys = tokens(in: phrase).map(\.key)
        let toks = tokens(in: normalizeForMatching(text))
        return sequenceMatches(keys, in: toks, from: 0).count
    }

    // MARK: - Corrections

    /// Compares `original` (what Yap pasted) with `edited` and returns high-confidence corrections only.
    static func extractCorrections(original: String, edited: String) -> [LearnedCorrection] {
        analyze(original: original, edited: edited).corrections
    }

    /// Everything one finished edit tells Yap: corrections, reverts of applied rules, and Class B words kept.
    static func analyze(
        original: String, edited: String, rawBeforePolish: String? = nil,
        applied: [AppliedLearnedRule] = [], watched: [ObservedLearnedWord] = []
    ) -> EditOutcome {
        var outcome = EditOutcome()
        let originalNorm = normalizeForMatching(original)
        let editedNorm = normalizeForMatching(edited)
        let origTokens = tokens(in: originalNorm)
        let editTokens = tokens(in: editedNorm)
        guard !origTokens.isEmpty, !editTokens.isEmpty else { return outcome }

        var consumed = Set<Int>()
        if origTokens.map(\.text) != editTokens.map(\.text) {
            let hunks = replacementHunks(from: origTokens.map(\.text), to: editTokens.map(\.text))
            outcome.hunkCount = hunks.count

            for (index, hunk) in hunks.enumerated() where !hunk.removed.isEmpty && !hunk.inserted.isEmpty {
                let removedKey = hunk.removed.map(matchKey).joined(separator: " ")
                let insertedKey = hunk.inserted.map(matchKey).joined(separator: " ")
                if let rule = applied.first(where: {
                    tokens(in: $0.intended).map(\.key).joined(separator: " ") == removedKey
                        && tokens(in: $0.heard).map(\.key).joined(separator: " ") == insertedKey
                }) {
                    if !outcome.reverts.contains(rule.id) { outcome.reverts.append(rule.id) }
                    consumed.insert(index)
                }
            }

            // Large rewrites (>50% of words changed): the user is rephrasing, not fixing what Yap heard.
            let removedWordCount = hunks.reduce(0) { $0 + $1.removed.count }
            let isRewrite = origTokens.count >= 4 && Double(removedWordCount) / Double(origTokens.count) > 0.50
            if !isRewrite {
                for (index, hunk) in hunks.enumerated() where !consumed.contains(index) {
                    guard let correction = correction(from: hunk, original: originalNorm, tokens: origTokens) else {
                        continue
                    }
                    if let raw = rawBeforePolish, count(of: correction.wrong, in: raw) == 0 {
                        outcome.skippedPolish += 1
                        continue
                    }
                    if !outcome.corrections.contains(where: { $0.wrong == correction.wrong && $0.right == correction.right }) {
                        outcome.corrections.append(correction)
                    }
                }
            }
        }

        for word in watched where !outcome.keeps.contains(word.id) {
            let pastedCount = count(of: word.heard, in: originalNorm)
            guard pastedCount > 0, count(of: word.heard, in: editedNorm) >= pastedCount else { continue }
            let heardKey = tokens(in: word.heard).map(\.key).joined(separator: " ")
            if outcome.corrections.contains(where: { tokens(in: $0.wrong).map(\.key).joined(separator: " ") == heardKey }) {
                continue
            }
            outcome.keeps.append(word.id)
        }
        return outcome
    }

    private static func correction(from hunk: DiffHunk, original: String, tokens origTokens: [Token]) -> LearnedCorrection? {
        let removed = hunk.removed
        let inserted = hunk.inserted
        // Only concise 1–2 word substitutions (never pure insertions or deletions).
        guard (1...2).contains(removed.count), (1...2).contains(inserted.count) else { return nil }
        let wrong = removed.joined(separator: " ")
        let right = inserted.joined(separator: " ")
        guard wrong != right, (2...32).contains(wrong.count), (2...32).contains(right.count) else { return nil }
        // Never learn purely numeric changes ("5" -> "6").
        if wrong.allSatisfy({ $0.isNumber || $0 == "." }) || right.allSatisfy({ $0.isNumber || $0 == "." }) {
            return nil
        }
        let single = removed.count == 1 && inserted.count == 1
        // Never promote meaning-reversing antonym pairs ("Enable" -> "Disable", "start" -> "stop").
        if single && isMeaningReversal(wrong, right) { return nil }

        let sentenceStart = isSentenceStart(tokenIndex: hunk.origStart, tokens: origTokens, in: original)
        if wrong.lowercased() == right.lowercased() {
            // Capitalising an everyday word ("deploy" -> "Deploy") is grammar, not a mishearing. A brand's
            // casing ("github" -> "GitHub") is learned; a plain capital only mid-sentence ("ania" -> "Ania").
            guard !isEverydayIntended(right), !sentenceStart || hasSpecialCasing(right) else { return nil }
        }
        // Inflections ("go" -> "went", "is" -> "was") and plurals are grammar edits.
        if single && isInflectionOnly(wrong, right) { return nil }

        // Stop-words are never hijacked, except when a stop-word was heard for a real term ("or" -> "org").
        let wrongIsStop = removed.count == 1 && stopWords.contains(wrong.lowercased())
        let rightIsStop = inserted.count == 1 && stopWords.contains(right.lowercased())
        if rightIsStop { return nil }
        if wrongIsStop && (isEverydayIntended(right) || right.count < 3) { return nil }

        guard isPlausibleCorrection(wrong: wrong, right: right) else { return nil }
        guard let kind = classify(removed: removed, inserted: inserted) else { return nil }

        let (before, after) = context(around: hunk, tokens: origTokens)
        return LearnedCorrection(wrong: wrong, right: right, kind: kind, before: before, after: after)
    }

    /// The nearest two lowercased content words on each side of the hunk (looking at most four words away).
    private static func context(around hunk: DiffHunk, tokens: [Token]) -> (before: [String], after: [String]) {
        let keys = tokens.map(\.key)
        return (
            contextWords(in: keys, from: hunk.origStart - 1, step: -1),
            contextWords(in: keys, from: hunk.origEnd, step: 1)
        )
    }

    static let contextReach = 4

    static func isContextWord(_ key: String) -> Bool {
        key.count >= 2 && !stopWords.contains(key) && !key.allSatisfy(\.isNumber)
    }

    /// Up to two content words walking from `start` in `step` direction, within `contextReach` words.
    static func contextWords(in keys: [String], from start: Int, step: Int) -> [String] {
        var found: [String] = []
        var index = start
        var walked = 0
        while index >= 0, index < keys.count, walked < contextReach, found.count < 2 {
            if isContextWord(keys[index]) { found.append(keys[index]) }
            index += step
            walked += 1
        }
        return found
    }

    private static func isSentenceStart(tokenIndex: Int, tokens: [Token], in text: String) -> Bool {
        guard tokenIndex > 0, tokenIndex < tokens.count else { return true }
        let gap = text[tokens[tokenIndex - 1].range.upperBound..<tokens[tokenIndex].range.lowerBound]
        return gap.contains(where: { ".!?\n:".contains($0) })
    }

    // MARK: - Classification

    /// Decides how a correction may be used:
    /// - `.spelling` (A): same letters, different spacing/casing, for an unusual word ("super base" → "Supabase").
    /// - `.term` (A): an unusual word for another unusual word ("Ania" → "Anya", "clawd" → "Claude").
    /// - `.termFromWord` (B): an everyday word for a term ("cloud" → "Claude"); only ever applied in context.
    /// - `.confusion` (B): one everyday word for another that sounds alike ("broad" → "prod"); context only.
    static func classify(removed: [String], inserted: [String]) -> LearnedKind? {
        guard !removed.isEmpty, !inserted.isEmpty else { return nil }
        let wrong = removed.joined(separator: " ")
        let right = inserted.joined(separator: " ")
        let heardEveryday = removed.allSatisfy { Vocabulary.isEveryday($0) }
        let intendedEveryday = inserted.allSatisfy(isEverydayIntended)

        let wrongBytes = normalizedBytes(wrong), rightBytes = normalizedBytes(right)
        if wrongBytes == rightBytes {
            return intendedEveryday ? nil : .spelling
        }
        // Words the model split apart that the user joined into one unusual term ("super base" → "Supabase").
        if removed.count > inserted.count, inserted.count == 1, !intendedEveryday,
            Vocabulary.similarity(wrongBytes, rightBytes) >= 0.75
        {
            return .spelling
        }
        let intendedIsTerm = inserted.contains { word in
            Vocabulary.isTerm(word) || (word.first?.isUppercase == true && !Vocabulary.isEveryday(word))
        }
        if intendedIsTerm || !intendedEveryday {
            return heardEveryday ? .termFromWord : .term
        }
        // Both everyday: only a close sound-alike of a single word counts ("broad" → "prod", "except" → "accept").
        guard heardEveryday, removed.count == 1, inserted.count == 1 else { return nil }
        let a = normalizedBytes(wrong), b = normalizedBytes(right)
        guard !a.isEmpty, !b.isEmpty else { return nil }
        let ratio = Double(max(a.count, b.count)) / Double(min(a.count, b.count))
        guard ratio <= 1.6 else { return nil }
        let soundA = joinedSoundKey(wrong), soundB = joinedSoundKey(right)
        guard !soundA.isEmpty, !soundB.isEmpty, Vocabulary.similarity(soundA, soundB) >= 0.75 else { return nil }
        guard Vocabulary.similarity(a, b) >= 0.34 || soundA.first == soundB.first else { return nil }
        return .confusion
    }

    /// An everyday word written in everyday casing ("prod", "Deploy"), as opposed to "GitHub" or "API".
    static func isEverydayIntended(_ word: String) -> Bool {
        Vocabulary.isEveryday(word) && !hasSpecialCasing(word)
    }

    static func hasSpecialCasing(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        guard letters.count >= 2 else { return false }
        if letters.allSatisfy(\.isUppercase) { return true }
        return word.dropFirst().contains(where: \.isUppercase) && word.contains(where: \.isLowercase)
    }

    private static let irregularLemmas: [String: String] = [
        "am": "be", "is": "be", "are": "be", "was": "be", "were": "be", "been": "be", "being": "be", "be": "be",
        "has": "have", "had": "have", "have": "have", "having": "have",
        "does": "do", "did": "do", "done": "do", "do": "do", "doing": "do",
        "goes": "go", "went": "go", "gone": "go", "go": "go", "going": "go",
    ]

    static func lemma(_ word: String) -> String {
        let lower = word.lowercased()
        if let known = irregularLemmas[lower] { return known }
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = lower
        let (tag, _) = tagger.tag(at: lower.startIndex, unit: .word, scheme: .lemma)
        return tag?.rawValue.lowercased() ?? lower
    }

    /// Plural-only ("file" → "files") or lemma-only ("go" → "went") edits.
    static func isInflectionOnly(_ a: String, _ b: String) -> Bool {
        let la = matchKey(a), lb = matchKey(b)
        guard la != lb else { return false }
        for (x, y) in [(la, lb), (lb, la)] {
            if y == x + "s" || y == x + "es" { return true }
            if x.hasSuffix("y"), y == String(x.dropLast()) + "ies" { return true }
        }
        return lemma(la) == lemma(lb)
    }

    private static let antonymPairs: Set<String> = [
        "enable|disable", "enabled|disabled", "enabling|disabling",
        "allow|deny", "allowed|denied", "accept|reject", "accepted|rejected",
        "add|remove", "create|delete", "open|close", "start|stop", "show|hide",
        "true|false", "yes|no", "on|off", "in|out", "up|down", "push|pull",
        "include|exclude", "lock|unlock", "load|unload", "mount|unmount",
        "connect|disconnect", "install|uninstall", "check|uncheck", "read|unread",
        "valid|invalid", "visible|invisible", "active|inactive", "sync|async",
        "before|after", "min|max", "first|last", "left|right", "light|dark", "old|new",
    ]

    private static func isMeaningReversal(_ a: String, _ b: String) -> Bool {
        let la = a.lowercased(), lb = b.lowercased()
        return antonymPairs.contains("\(la)|\(lb)") || antonymPairs.contains("\(lb)|\(la)")
    }

    /// True when `wrong` and `right` are orthographically or phonetically close enough to be an ASR
    /// mishearing rather than the user changing their mind ("five" → "six").
    static func isPlausibleCorrection(wrong: String, right: String) -> Bool {
        let normA = normalizedBytes(wrong)
        let normB = normalizedBytes(right)
        guard !normA.isEmpty, !normB.isEmpty else { return false }
        if normA == normB { return true }
        if Vocabulary.similarity(normA, normB) >= 0.50 { return true }
        let soundA = joinedSoundKey(wrong)
        let soundB = joinedSoundKey(right)
        if !soundA.isEmpty && !soundB.isEmpty, Vocabulary.similarity(soundA, soundB) >= 0.65 { return true }
        return false
    }

    static func normalizedBytes(_ text: String) -> [UInt8] {
        Array(text.lowercased().utf8.filter { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) })
    }

    static func joinedSoundKey(_ text: String) -> [UInt8] {
        var joined: [UInt8] = []
        for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            for byte in Vocabulary.soundKey(String(word)) where joined.last != byte {
                joined.append(byte)
            }
        }
        return joined
    }

    // MARK: - Diff

    struct DiffHunk {
        let origStart: Int
        let origEnd: Int
        let removed: [String]
        let inserted: [String]
    }

    /// Aligned replacement hunks via bounded DP LCS on token arrays, after trimming identical prefix and
    /// suffix spans so huge documents never allocate quadratic DP matrices.
    static func replacementHunks(from a: [String], to b: [String]) -> [DiffHunk] {
        var commonPrefix = 0
        let minLen = min(a.count, b.count)
        while commonPrefix < minLen && a[commonPrefix] == b[commonPrefix] {
            commonPrefix += 1
        }
        var commonSuffix = 0
        while commonSuffix < (minLen - commonPrefix)
            && a[a.count - 1 - commonSuffix] == b[b.count - 1 - commonSuffix]
        {
            commonSuffix += 1
        }

        let aMid = Array(a[commonPrefix..<(a.count - commonSuffix)])
        let bMid = Array(b[commonPrefix..<(b.count - commonSuffix)])
        let m = aMid.count
        let n = bMid.count
        guard m > 0 || n > 0 else { return [] }
        // A real spelling fix never rewrites >200 tokens.
        guard m <= 200, n <= 200 else { return [] }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                dp[i][j] = aMid[i] == bMid[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }

        var hunks: [DiffHunk] = []
        var i = 0
        var j = 0
        while i < m || j < n {
            if i < m && j < n && aMid[i] == bMid[j] {
                i += 1
                j += 1
            } else {
                let startI = i
                var rem: [String] = []
                var ins: [String] = []
                while i < m || j < n {
                    if i < m && j < n && aMid[i] == bMid[j] { break }
                    if i < m && (j == n || dp[i + 1][j] >= dp[i][j + 1]) {
                        rem.append(aMid[i])
                        i += 1
                    } else if j < n {
                        ins.append(bMid[j])
                        j += 1
                    }
                }
                if !rem.isEmpty || !ins.isEmpty {
                    hunks.append(
                        DiffHunk(
                            origStart: commonPrefix + startI, origEnd: commonPrefix + i,
                            removed: rem, inserted: ins))
                }
            }
        }
        return hunks
    }
}
