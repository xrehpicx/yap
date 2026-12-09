import Foundation

/// Pure-Swift token drafter for exact greedy prompt-lookup speculative decoding.
///
/// In dictation cleanup, 85–95% of output tokens are exact copies of the ASR input (or of the
/// previous partial rewrite for the same take). Proposing `k` tokens directly from those candidate
/// sequences lets the verifier check all `k + 1` positions in a single Metal forward pass while
/// producing the exact same greedy argmax output as token-by-token decoding.
public struct PromptLookupDrafter: Sendable {
    public struct Candidate: Sendable {
        public let tokens: [Int]
        /// Optional lowercase alphanumeric-stripped token pieces for casing/punctuation recovery.
        public let normalizedPieces: [String]

        public init(tokens: [Int], normalizedPieces: [String] = []) {
            self.tokens = tokens
            self.normalizedPieces = normalizedPieces
        }
    }

    private let candidates: [Candidate]
    private let eosToken: Int?
    private var cursors: [Int]
    private var lastProposedEmpty = false

    public init(candidates: [Candidate], eosToken: Int?) {
        self.candidates = candidates.filter { !$0.tokens.isEmpty }
        self.eosToken = eosToken
        self.cursors = Array(repeating: 0, count: self.candidates.count)
    }

    /// Extracts the dictation body wrapped in triple quotes (`"""\n...\n"""`) from a user prompt,
    /// falling back to the trimmed user content when no triple quotes are present.
    public static func extractSourceText(from userContent: String) -> String {
        let delimiter = "\"\"\""
        if let open = userContent.range(of: delimiter),
            let close = userContent.range(of: delimiter, range: open.upperBound..<userContent.endIndex)
        {
            return String(userContent[open.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return userContent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Produces a lightly sentence-capitalized variant of `source` for Round-1 drafting when the
    /// raw input starts with a lowercase word (never touching identifiers like `camelCase`,
    /// `snake_case`, file names, or slash commands).
    public static func capitalizedDraftVariant(of source: String) -> String? {
        guard let first = source.first, first.isLowercase else { return nil }
        let firstWord = source.prefix(while: { !$0.isWhitespace })
        if firstWord.contains(".") || firstWord.contains("_") || firstWord.contains("/")
            || firstWord.dropFirst().contains(where: \.isUppercase)
        {
            return nil
        }
        return first.uppercased() + source.dropFirst()
    }

    /// Normalizes a decoded token piece for resilient cursor alignment across casing/punctuation edits.
    public static func normalizePiece(_ piece: String) -> String {
        var out = ""
        out.reserveCapacity(piece.count)
        for scalar in piece.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Proposes up to `maxDraft` candidate next tokens given the tokens emitted so far
    /// (plus the normalized piece of the most recently emitted token, if available).
    public mutating func propose(
        emitted: [Int],
        lastEmittedPiece: String? = nil,
        maxDraft: Int
    ) -> [Int] {
        guard maxDraft > 0, !candidates.isEmpty else { return [] }

        // Round 1 (before any token has been emitted): draft directly from the primary candidate
        // (draftHint if provided, else sourceTokens) and include EOS if the whole utterance fits.
        if emitted.isEmpty {
            return slice(candidateIndex: 0, from: 0, maxDraft: maxDraft)
        }

        // Strategy 1: Exact suffix n-gram match (n = 4, 3, 2, 1) across candidates, preferring
        // forward matches near the monotone cursor so repeated words align locally.
        for n in stride(from: min(4, emitted.count), through: 1, by: -1) {
            let suffix = emitted[(emitted.count - n)...]
            for idx in candidates.indices {
                let tokens = candidates[idx].tokens
                if let matchEnd = findSuffix(suffix, in: tokens, near: cursors[idx]) {
                    cursors[idx] = matchEnd
                    return slice(candidateIndex: idx, from: matchEnd, maxDraft: maxDraft)
                }
            }
        }

        // Strategy 2: Normalized piece alignment (handles capitalization flips like "can" -> "Can",
        // punctuation insertion/replacement like "," or "." -> "?", or skipped fillers).
        if let rawPiece = lastEmittedPiece {
            let norm = Self.normalizePiece(rawPiece)
            if norm.isEmpty {
                // Pure punctuation / whitespace emitted: first align on tokens before this punctuation
                // so our cursor reflects any tokens accepted just before the edit.
                if emitted.count >= 2 {
                    let beforePunct = emitted.dropLast()
                    for n in stride(from: min(3, beforePunct.count), through: 1, by: -1) {
                        let tail = beforePunct[(beforePunct.count - n)...]
                        var aligned = false
                        for idx in candidates.indices {
                            if let matchEnd = findSuffix(tail, in: candidates[idx].tokens, near: cursors[idx]) {
                                cursors[idx] = matchEnd
                                aligned = true
                            }
                        }
                        if aligned { break }
                    }
                }
                // If the candidate's current token is also pure punctuation (e.g. "." replaced by "?"),
                // advance past it so we propose the next word or EOS instead of re-proposing the old mark.
                for idx in candidates.indices {
                    let pieces = candidates[idx].normalizedPieces
                    if cursors[idx] < pieces.count, pieces[cursors[idx]].isEmpty {
                        cursors[idx] += 1
                    }
                }
                for idx in candidates.indices where cursors[idx] <= candidates[idx].tokens.count {
                    let draft = slice(candidateIndex: idx, from: cursors[idx], maxDraft: maxDraft)
                    if !draft.isEmpty { return draft }
                }
            } else {
                for idx in candidates.indices {
                    let pieces = candidates[idx].normalizedPieces
                    guard !pieces.isEmpty else { continue }
                    let start = max(0, cursors[idx] - 1)
                    let end = min(pieces.count, cursors[idx] + 8)
                    guard start < end else { continue }
                    for pos in start..<end where pieces[pos] == norm {
                        cursors[idx] = pos + 1
                        return slice(candidateIndex: idx, from: pos + 1, maxDraft: maxDraft)
                    }
                }
                // Word insertion (e.g. missing article "a" / "the" inserted by the LLM):
                // align on tokens immediately preceding the inserted word so the cursor stays on
                // the very next original word instead of dropping to a 1-token round.
                if emitted.count >= 2 {
                    let beforeInsert = emitted.dropLast()
                    for n in stride(from: min(3, beforeInsert.count), through: 1, by: -1) {
                        let tail = beforeInsert[(beforeInsert.count - n)...]
                        for idx in candidates.indices {
                            if let matchEnd = findSuffix(tail, in: candidates[idx].tokens, near: cursors[idx]) {
                                cursors[idx] = matchEnd
                                return slice(candidateIndex: idx, from: matchEnd, maxDraft: maxDraft)
                            }
                        }
                    }
                }
            }
        }

        // If cursor is already at the end of primary candidate and we just emitted terminal punctuation,
        // propose EOS so we save a full step on sentence endings.
        if let eosToken, let rawPiece = lastEmittedPiece,
            rawPiece.trimmingCharacters(in: .whitespacesAndNewlines).last.map({ ".!?".contains($0) }) == true,
            cursors.indices.contains(0), cursors[0] >= max(0, candidates[0].tokens.count - 2)
        {
            return [eosToken]
        }

        lastProposedEmpty = true
        return []
    }

    private func slice(candidateIndex: Int, from start: Int, maxDraft: Int) -> [Int] {
        let tokens = candidates[candidateIndex].tokens
        var draft: [Int] = []
        draft.reserveCapacity(min(maxDraft, max(1, tokens.count - start + 1)))
        if start < tokens.count {
            let take = min(maxDraft, tokens.count - start)
            draft.append(contentsOf: tokens[start..<(start + take)])
        }
        if draft.count < maxDraft, let eosToken, start >= tokens.count || start + draft.count >= tokens.count {
            draft.append(eosToken)
        }
        return draft
    }

    /// Searches `tokens` for `suffix`, preferring the first match at or after `max(0, cursor - 2)`
    /// within a local forward window before falling back to a full forward scan.
    private func findSuffix(_ suffix: ArraySlice<Int>, in tokens: [Int], near cursor: Int) -> Int? {
        let n = suffix.count
        guard n > 0, tokens.count >= n else { return nil }
        let lastStart = tokens.count - n

        // Pass 1: local forward window around monotone cursor.
        let localStart = max(0, min(lastStart, cursor - n))
        let localEnd = min(lastStart, cursor + 16)
        if localStart <= localEnd {
            for pos in localStart...localEnd {
                if matches(suffix, in: tokens, at: pos) {
                    return pos + n
                }
            }
        }

        // Pass 2: anywhere forward from cursor.
        if localEnd + 1 <= lastStart {
            for pos in (localEnd + 1)...lastStart {
                if matches(suffix, in: tokens, at: pos) {
                    return pos + n
                }
            }
        }

        // Pass 3: full scan (only for n >= 2 to avoid jumping backwards on a single stopword).
        if n >= 2, localStart > 0 {
            for pos in 0..<localStart {
                if matches(suffix, in: tokens, at: pos) {
                    return pos + n
                }
            }
        }
        return nil
    }

    private func matches(_ suffix: ArraySlice<Int>, in tokens: [Int], at start: Int) -> Bool {
        var i = suffix.startIndex
        var j = start
        while i < suffix.endIndex {
            if tokens[j] != suffix[i] { return false }
            i += 1
            j += 1
        }
        return true
    }
}

/// Computes the length of the longest common prefix of two token arrays.
public func longestCommonPrefixLength(_ a: [Int], _ b: [Int]) -> Int {
    let limit = min(a.count, b.count)
    var i = 0
    while i < limit && a[i] == b[i] { i += 1 }
    return i
}

/// Computes the length of the longest common suffix of two token arrays (not overlapping `prefixLength`).
public func longestCommonSuffixLength(_ a: [Int], _ b: [Int], excludingPrefix prefixLength: Int = 0) -> Int {
    let maxSuffix = min(a.count, b.count) - prefixLength
    guard maxSuffix > 0 else { return 0 }
    var k = 0
    while k < maxSuffix && a[a.count - 1 - k] == b[b.count - 1 - k] { k += 1 }
    return k
}
