import FluidAudio
import Foundation

/// Zero-latency inverse text normalization (spoken form → written form) for dictation, backed by
/// FluidAudio's bundled NeMo FST engine (`TextNormalizer`, Rust, no model, no network).
///
/// - "It cost five dollars and fifty cents." → "It cost $5.50."
/// - "The launch is january fifth twenty twenty five." → "The launch is January 5, 2025."
/// - "We grew twenty five percent." → "We grew 25%."
///
/// Guard rails on top of the engine, because dictation is often about code:
/// - Code identifiers, file names, paths, URLs, emails, `backtick spans` and version-like tokens
///   are masked before the engine sees them and restored byte-for-byte afterwards.
/// - Ordinal words stay words unless they complete a date ("first of all" never becomes
///   "1st of all"; "January fifth" still becomes "January 5").
/// - Everyday small numbers stay words (`smallNumbersAsWords`: "no one knows", "two kids").
/// - Text without a single number, month, or currency word returns untouched without calling the
///   engine at all, so the common dictation path costs one word scan.
enum InverseTextNormalization {
    /// Normalizes `input` when it contains spoken numbers/currency/dates; otherwise returns it.
    static func apply(_ input: String) -> String {
        guard !input.isEmpty, needsNormalization(input) else { return input }
        let normalizer = TextNormalizer.shared
        guard normalizer.isNativeAvailable else { return input }

        let (masked, restore) = maskProtectedSpans(in: input)
        let normalized = normalizer.normalizeSentence(masked, smallNumbersAsWords: true)
        // Every sentinel must survive the engine; otherwise fall back to the raw text.
        for sentinel in restore.keys where !normalized.contains(sentinel) {
            return input
        }
        var out = normalized
        for (sentinel, original) in restore {
            out = out.replacingOccurrences(of: String(sentinel), with: original)
        }
        out = polishWrittenForms(out)
        // Sanity: never let ITN blank out or explode a take.
        guard !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              out.count <= input.count + 8
        else { return input }
        return out
    }

    /// Loads the FST grammars once off the hot path (the very first call pays ~10 ms).
    static func warmUp() {
        _ = TextNormalizer.shared.normalizeSentence("twenty five percent", smallNumbersAsWords: true)
    }

    // MARK: - Fast path

    static let cardinalWords: Set<String> = [
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion", "trillion",
    ]

    static let ordinalWords: Set<String> = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth",
        "eighteenth", "nineteenth", "twentieth", "thirtieth",
    ]

    static let monthWords: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december",
    ]

    private static let unitWords: Set<String> = [
        "dollar", "dollars", "cent", "cents", "percent", "euro", "euros", "pound", "pounds",
    ]

    /// True when any word could start a spoken number, date, or amount.
    static func needsNormalization(_ text: String) -> Bool {
        var sawCardinal = false
        var sawMonth = false
        var sawOrdinal = false
        for raw in text.split(whereSeparator: { !$0.isLetter && $0 != "'" }) {
            let word = raw.lowercased()
            for part in word.split(separator: "-") {
                let p = String(part)
                if cardinalWords.contains(p) && p != "oh" { sawCardinal = true }
                if monthWords.contains(p) { sawMonth = true }
                if ordinalWords.contains(p) { sawOrdinal = true }
                if unitWords.contains(p) && text.contains(where: \.isNumber) { return true }
            }
        }
        return sawCardinal || (sawMonth && sawOrdinal)
    }

    // MARK: - Masking

    /// Sentinels live in a different Private-Use-Area block than `TextNormalizer`'s own masks
    /// (U+E000…), so the two never collide.
    private static let sentinelBase: UInt32 = 0xF100

    private static let backtickSpan = try! NSRegularExpression(pattern: "`[^`\\n]+`")
    private static let token = try! NSRegularExpression(pattern: "\\S+")
    private static let abbreviations: Set<String> = [
        "a.m", "p.m", "a.m.", "p.m.", "e.g", "e.g.", "i.e", "i.e.", "etc.", "vs.", "u.s", "u.s.", "mr.", "mrs.",
        "ms.", "dr.", "st.", "no.",
    ]
    private static let edgePunctuation = CharacterSet(charactersIn: "\"'“”‘’()[]{}<>,;:!?.")

    /// Replaces protected spans with sentinel characters. Returns the masked text and the restore map.
    static func maskProtectedSpans(in input: String) -> (masked: String, restore: [Character: String]) {
        var ranges: [Range<String.Index>] = []
        let full = NSRange(input.startIndex..., in: input)
        for m in backtickSpan.matches(in: input, range: full) {
            if let r = Range(m.range, in: input) { ranges.append(r) }
        }
        let tokens = token.matches(in: input, range: full).compactMap { Range($0.range, in: input) }
        for (i, tokenRange) in tokens.enumerated() {
            if ranges.contains(where: { $0.overlaps(tokenRange) }) { continue }
            let rawToken = input[tokenRange]
            // Trim surrounding punctuation so "App.swift," protects "App.swift" and keeps the comma.
            var lo = tokenRange.lowerBound
            var hi = tokenRange.upperBound
            while lo < hi, let s = input[lo].unicodeScalars.first, edgePunctuation.contains(s) {
                lo = input.index(after: lo)
            }
            while hi > lo {
                let prev = input.index(before: hi)
                guard let s = input[prev].unicodeScalars.first, edgePunctuation.contains(s) else { break }
                hi = prev
            }
            guard lo < hi else { continue }
            let core = String(input[lo..<hi])
            if isProtectedToken(core, raw: String(rawToken)) {
                ranges.append(lo..<hi)
                continue
            }
            let lower = core.lowercased()
            // Spoken operators stay words unless they sit between two numbers ("plus one to that").
            if operatorWords.contains(lower) {
                let prevWord = i > 0 ? strippedLower(input[tokens[i - 1]]) : ""
                let nextWord = i + 1 < tokens.count ? strippedLower(input[tokens[i + 1]]) : ""
                if !(isNumberish(prevWord) && isNumberish(nextWord)) { ranges.append(lo..<hi) }
                continue
            }
            // Ordinals outside a date stay words ("first of all", "in a second").
            if ordinalWords.contains(lower) || lower.split(separator: "-").last.map({ ordinalWords.contains(String($0)) }) == true {
                let prevWord = i > 0 ? strippedLower(input[tokens[i - 1]]) : ""
                let prevPrev = i > 1 ? strippedLower(input[tokens[i - 2]]) : ""
                let followsMonth = monthWords.contains(prevWord)
                    || (cardinalWords.contains(prevWord) && monthWords.contains(prevPrev))
                if !followsMonth { ranges.append(lo..<hi) }
            }
        }
        guard !ranges.isEmpty else { return (input, [:]) }
        ranges.sort { $0.lowerBound < $1.lowerBound }

        var out = ""
        var restore: [Character: String] = [:]
        var cursor = input.startIndex
        var next = sentinelBase
        for r in ranges where r.lowerBound >= cursor {
            guard let scalar = UnicodeScalar(next) else { break }
            next += 1
            let sentinel = Character(scalar)
            out += input[cursor..<r.lowerBound]
            out.append(sentinel)
            restore[sentinel] = String(input[r])
            cursor = r.upperBound
        }
        out += input[cursor...]
        return (out, restore)
    }

    private static let operatorWords: Set<String> = [
        "plus", "minus", "times", "dash", "slash", "dot", "hash", "colon", "pipe", "point",
    ]

    private static func isNumberish(_ word: String) -> Bool {
        !word.isEmpty && (word.allSatisfy(\.isNumber) || word.split(separator: "-").allSatisfy { cardinalWords.contains(String($0)) })
    }

    private static func strippedLower(_ s: Substring) -> String {
        s.lowercased().trimmingCharacters(in: edgePunctuation)
    }

    /// Code identifiers, file names, paths, URLs, emails, handles, and alphanumeric tokens.
    static func isProtectedToken(_ core: String, raw: String) -> Bool {
        let lower = core.lowercased()
        if abbreviations.contains(lower) || abbreviations.contains(raw.lowercased()) { return false }
        if lower.contains("://") || lower.hasPrefix("www.") { return true }
        if core.contains("@") || core.hasPrefix("#") || core.hasPrefix("$") || core.hasPrefix("~") { return true }
        if core.contains("/") || core.contains("\\") || core.contains("_") || core.contains("=") { return true }
        if core.contains("(") || core.contains(")") || core.contains("{") || core.contains("<") { return true }
        // Dotted names (App.swift, os.path, v1.2.3) but not decimals ("2.5") or initials ("U.S").
        if core.contains("."), core.contains(where: \.isLetter) {
            let parts = core.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }), parts.contains(where: { $0.count >= 2 }) {
                return true
            }
        }
        // Mixed letters + digits (mp3, gpt4o, v2, 3x).
        if core.contains(where: \.isLetter) && core.contains(where: \.isNumber) { return true }
        // camelCase / PascalCase with an inner capital after a lowercase (useState, iPhone, GitHub).
        let chars = Array(core)
        if chars.count >= 3 {
            for k in 1..<chars.count where chars[k].isUppercase && chars[k - 1].isLowercase {
                return true
            }
        }
        return false
    }

    // MARK: - Written-form polish

    private static let percentWord = try! NSRegularExpression(
        pattern: "(\\d)\\s+percent\\b", options: [.caseInsensitive])
    private static let monthDayYear = try! NSRegularExpression(
        pattern: "\\b(january|february|march|april|may|june|july|august|september|october|november|december)\\s+(\\d{1,2})(?:,)?\\s+(\\d{4})\\b",
        options: [.caseInsensitive])
    private static let monthDay = try! NSRegularExpression(
        pattern: "\\b(january|february|march|april|may|june|july|august|september|october|november|december)(\\s+\\d{1,2}\\b)",
        options: [.caseInsensitive])
    private static let leadingZeroClock = try! NSRegularExpression(pattern: "\\b0(\\d:\\d{2})\\b")
    /// The engine splits multi-dot versions: "1.2 .3" → "1.2.3".
    private static let splitVersion = try! NSRegularExpression(pattern: "(\\d)\\s+\\.(\\d)")

    /// Finishes the engine's output the way people write: "25%", "January 5, 2025", "3:30 p.m.".
    static func polishWrittenForms(_ input: String) -> String {
        var text = input
        text = percentWord.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1%")
        text = replace(monthDayYear, in: text) { groups in
            "\(groups[1].capitalized) \(groups[2]), \(groups[3])"
        }
        text = replace(monthDay, in: text) { groups in
            "\(groups[1].capitalized)\(groups[2])"
        }
        text = leadingZeroClock.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        text = splitVersion.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1.$2")
        return text
    }

    private static func replace(
        _ regex: NSRegularExpression, in text: String, with build: ([String]) -> String
    ) -> String {
        var out = text
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for m in matches.reversed() {
            guard let whole = Range(m.range, in: out) else { continue }
            var groups: [String] = []
            for g in 0..<m.numberOfRanges {
                if let r = Range(m.range(at: g), in: out) { groups.append(String(out[r])) } else { groups.append("") }
            }
            out.replaceSubrange(whole, with: build(groups))
        }
        return out
    }
}
