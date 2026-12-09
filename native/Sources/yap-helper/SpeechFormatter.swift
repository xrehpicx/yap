import Foundation

/// Deterministic sub-millisecond written-to-spoken text cleaner.
/// Used both as the instant fast-path (for tiny or already-clean selections) and as the final
/// sanitizer on streamed SLM output so markdown, URLs, backticks, camelCase, and symbols never
/// leak verbatim into text-to-speech.
enum SpeechFormatter {
    static func clean(_ input: String) -> String {
        var s = input

        // 1. Replace fenced code blocks with a brief spoken cue instead of reading syntax aloud.
        s = replaceRegex(s, #"```(\w*)\n[\s\S]*?```"#) { match in
            let lang = match.count > 1 ? match[1] : ""
            return lang.isEmpty ? " There's a code snippet here. " : " There's a \(lang) code snippet here. "
        }

        // 2. Markdown links [label](url) -> label.
        s = replaceRegex(s, #"\[([^\]]+)\]\([^)]+\)"#) { $0.count > 1 ? $0[1] : "" }

        // 3. Bare URLs -> concise spoken form.
        s = replaceRegex(s, #"https?://(?:www\.)?([A-Za-z0-9.-]+)(/[^\s)\]]*)?"#) { m in
            let host = (m.count > 1 ? m[1] : "a web page").lowercased()
            let path = m.count > 2 ? m[2] : ""
            if host.contains("github.com") {
                if path.contains("/pull/") { return "a GitHub pull request" }
                if path.contains("/issues/") { return "a GitHub issue" }
                return "a GitHub link"
            }
            let cleanHost = host
                .replacingOccurrences(of: ".com", with: "")
                .replacingOccurrences(of: ".org", with: "")
                .replacingOccurrences(of: ".io", with: "")
            return "a link on \(cleanHost)"
        }

        // 4. Strip markdown headings, bold/italic, blockquotes, list markers, backticks.
        s = replaceRegex(s, #"(?m)^\s{0,3}#{1,6}\s+"#) { _ in "" }
        s = replaceRegex(s, #"(?m)^\s*[-*+]\s+"#) { _ in "" }
        s = replaceRegex(s, #"(?m)^\s*>\s?"#) { _ in "" }
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "")

        // 5. Common developer arrows, shorthands, and parenthesized issue numbers.
        s = s.replacingOccurrences(of: " -> ", with: " to ")
        s = s.replacingOccurrences(of: "->", with: " to ")
        s = s.replacingOccurrences(of: " => ", with: " yields ")
        s = s.replacingOccurrences(of: "TL;DR:", with: "Bottom line,")
        s = s.replacingOccurrences(of: "TL;DR", with: "Bottom line")
        s = replaceRegex(s, #"\(#(\d+)\)"#) { _ in "" }

        // 6. Versions like v0.1.12 -> version 0 point 1 point 12 (avoid duplicating "version").
        s = replaceRegex(s, #"(?i)\bversion\s+v(\d+)\.(\d+)(?:\.(\d+))?\b"#) { m in
            if m.count > 3 && !m[3].isEmpty {
                return "version \(m[1]) point \(m[2]) point \(m[3])"
            }
            return "version \(m[1]) point \(m[2])"
        }
        s = replaceRegex(s, #"\bv(\d+)\.(\d+)(?:\.(\d+))?\b"#) { m in
            if m.count > 3 && !m[3].isEmpty {
                return "version \(m[1]) point \(m[2]) point \(m[3])"
            }
            return "version \(m[1]) point \(m[2])"
        }

        // 7. Units like 122ms, 175MB, 24kHz, 20.8x.
        s = replaceRegex(s, #"\b(\d+(?:\.\d+)?)\s*ms\b"#) { "\($0[1]) milliseconds" }
        s = replaceRegex(s, #"\b(\d+(?:\.\d+)?)\s*MB\b"#) { "\($0[1]) megabytes" }
        s = replaceRegex(s, #"\b(\d+(?:\.\d+)?)\s*GB\b"#) { "\($0[1]) gigabytes" }
        s = replaceRegex(s, #"\b(\d+(?:\.\d+)?)\s*kHz\b"#) { "\($0[1]) kilohertz" }
        s = replaceRegex(s, #"\b(\d+(?:\.\d+)?)x\b"#) { "\($0[1]) times" }

        // 8. Strip empty call parens () on method names.
        s = s.replacingOccurrences(of: "()", with: "")

        // 9. File paths like src/cache/redis.ts:84 -> redis dot ts.
        s = replaceRegex(s, #"\b(?:[\w.-]+/)+([\w.-]+)\.([A-Za-z0-9]+)(?::\d+)?\b"#) { m in
            "\(m[1]) dot \(m[2])"
        }

        // 10. Split dotted method calls like Foo.bar -> Foo bar (keeps decimals like 11.1 intact).
        s = replaceRegex(s, #"([A-Za-z])\.([A-Za-z])"#) { "\($0[1]) \($0[2])" }

        // 11. Common technical pronunciations before camelCase splitting.
        let earlyReplacements: [(String, String)] = [
            ("PostgreSQL", "Postgres Q L"),
            ("FluidAudio", "Fluid Audio"),
            ("PocketTts", "Pocket T T S"),
            ("TTFA", "time to first audio"),
            ("MLState", "M L state"),
            ("ML State", "M L state"),
            ("KV ", "K V "),
            ("API", "A P I"),
            ("URL", "U R L"),
            ("CPU", "C P U"),
            ("GPU", "G P U"),
            ("ANE", "Neural Engine"),
            ("RTFx", "times real time"),
            ("dBFS", "decibels full scale"),
        ]
        for (k, v) in earlyReplacements {
            s = s.replacingOccurrences(of: k, with: v)
        }

        // 12. Split snake_case and ALL_CAPS_CONSTANTS.
        s = replaceRegex(s, #"\b([A-Za-z0-9]+(?:_[A-Za-z0-9]+)+)\b"#) { m in
            m[1].replacingOccurrences(of: "_", with: " ").lowercased()
        }

        // 13. Split remaining camelCase / PascalCase identifiers (preserve "GitHub").
        s = replaceRegex(s, #"([a-z])([A-Z])"#) { m in
            let pair = "\(m[1])\(m[2])"
            return pair == "tH" ? pair : "\(m[1]) \(m[2])"
        }
        s = replaceRegex(s, #"([A-Z]+)([A-Z][a-z])"#) { "\($0[1]) \($0[2])" }

        // 14. Collapse line breaks and excess whitespace into clean pauses.
        s = replaceRegex(s, #"\n+"#) { _ in ". " }
        s = replaceRegex(s, #"(?:\.\s*){2,}"#) { _ in ". " }
        s = replaceRegex(s, #"\s+"#) { _ in " " }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the text is short and already plain enough that skipping the LLM avoids
    /// hallucinated explanations or answering questions, starting speech in ~10 ms.
    static func shouldFastPath(_ input: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCodeFence = trimmed.contains("```")
        let hasURL = trimmed.contains("http://") || trimmed.contains("https://")
        let hasBullets =
            trimmed.contains("\n- ") || trimmed.contains("\n* ") || trimmed.hasPrefix("## ")
            || trimmed.hasPrefix("# ")
        let hasErrorCode = trimmed.range(of: #"[A-Z]{2,}_[A-Z]{2,}"#, options: .regularExpression) != nil
        if hasCodeFence || hasURL || hasBullets || hasErrorCode {
            return false
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        return words.count <= 14
    }

    /// Splits a cleaned passage into TTS-safe chunks (<= 28 words each) so PocketTTS's 512-position
    /// KV window never overflows on long verbatim clipboard text.
    static func chunkForTTS(_ cleaned: String, maxWords: Int = 26) -> [String] {
        var remaining = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remaining.isEmpty else { return [] }
        var chunks: [String] = []
        var isFirst = true

        while !remaining.isEmpty {
            let words = remaining.split(whereSeparator: \.isWhitespace)
            if words.count <= (isFirst ? min(14, maxWords) : maxWords) {
                chunks.append(remaining)
                break
            }
            if let splitIdx = findSplitIndex(in: remaining, isFirstChunk: isFirst, maxWords: maxWords) {
                let piece = String(remaining[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                remaining = String(remaining[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    chunks.append(piece)
                    isFirst = false
                }
            } else {
                // Hard word boundary fallback so no chunk ever exceeds maxWords.
                let prefixWords = words.prefix(maxWords).joined(separator: " ")
                let restWords = words.dropFirst(maxWords).joined(separator: " ")
                chunks.append(prefixWords)
                remaining = restWords
                isFirst = false
            }
        }
        return chunks
    }

    /// Finds a clean streaming split boundary in incremental SLM output (or batch text),
    /// protecting decimals (`11.1`), versions (`0.1.12`), and dotted identifiers (`Foo.bar`).
    static func findSplitIndex(in text: String, isFirstChunk: Bool, maxWords: Int = 22) -> String.Index? {
        let words = text.split(whereSeparator: \.isWhitespace)

        func isSentencePeriod(at idx: String.Index) -> Bool {
            let next = text.index(after: idx)
            guard next < text.endIndex else { return false }
            if text[next].isNumber || text[next].isLetter { return false }
            return text[next].isWhitespace
        }

        if isFirstChunk {
            if words.count >= 3 {
                for idx in text.indices {
                    let ch = text[idx]
                    if ",;:\u{2014}!?".contains(ch) {
                        let next = text.index(after: idx)
                        if next == text.endIndex || text[next].isWhitespace {
                            return next
                        }
                    } else if ch == ".", isSentencePeriod(at: idx) {
                        return text.index(after: idx)
                    }
                }
            }
            if words.count >= 5 && text.last?.isWhitespace == true {
                return text.endIndex
            }
            return nil
        }

        for idx in text.indices {
            let ch = text[idx]
            if "!?".contains(ch) {
                let next = text.index(after: idx)
                if next == text.endIndex || text[next].isWhitespace {
                    return next
                }
            } else if ch == ".", isSentencePeriod(at: idx) {
                return text.index(after: idx)
            }
        }

        if words.count >= maxWords {
            for idx in text.indices.reversed() {
                let ch = text[idx]
                if ",;:\u{2014}".contains(ch) {
                    let next = text.index(after: idx)
                    if next == text.endIndex || text[next].isWhitespace {
                        return next
                    }
                }
            }
            if text.last?.isWhitespace == true {
                return text.endIndex
            }
        }
        return nil
    }

    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    private static func compiledRegex(_ pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        if let hit = regexCache[pattern] {
            regexCacheLock.unlock()
            return hit
        }
        regexCacheLock.unlock()
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        regexCacheLock.lock()
        regexCache[pattern] = re
        regexCacheLock.unlock()
        return re
    }

    private static func replaceRegex(
        _ input: String, _ pattern: String, transform: ([String]) -> String
    ) -> String {
        guard let re = compiledRegex(pattern) else { return input }
        let ns = input as NSString
        let matches = re.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var out = ""
        var last = 0
        for m in matches {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            var groups: [String] = []
            for g in 0..<m.numberOfRanges {
                let r = m.range(at: g)
                groups.append(r.location != NSNotFound ? ns.substring(with: r) : "")
            }
            out += transform(groups)
            last = m.range.location + m.range.length
        }
        out += ns.substring(with: NSRange(location: last, length: ns.length - last))
        return out
    }
}
