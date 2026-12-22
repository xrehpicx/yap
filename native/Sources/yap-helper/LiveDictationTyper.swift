import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

// MARK: - Content-Anchored Stable-Prefix Consensus

/// Single-word mid-speech replacement emitted when ASR revises only the immediately preceding
/// emitted word (e.g. `"US"` → `"UX"`) and holds that revision steady across 3 consecutive passes.
struct WordReplacement: Equatable, Sendable {
    let oldWord: String
    let newWord: String
}

/// Structured output of a single incremental ASR consensus pass.
struct ConsensusUpdate: Equatable, Sendable {
    let appendWords: [String]
    let replaceLastWord: WordReplacement?
    let didIndexShift: Bool
    let didPauseFlush: Bool
    let suppressedStutters: Int

    static let empty = ConsensusUpdate(
        appendWords: [],
        replaceLastWord: nil,
        didIndexShift: false,
        didPauseFlush: false,
        suppressedStutters: 0
    )
}

/// Content-anchored stable-prefix consensus extractor for incremental ASR passes.
///
/// Key invariants:
/// - **Content-anchored (NOT index-indexed):** locates the last 3 emitted words within `±3`
///   positions of the expected index (nearest match first), falling back to the last 2 emitted
///   words within `±2` positions — NEVER anchoring on 1 word alone. Emits strictly AFTER the
///   anchor so upstream ASR inserts (`"in to"` → `"into"` / `"ha"` insert) never duplicate words
///   and upstream deletions never drop words.
/// - **Post-shift stabilization:** after any index shift, temporarily raises active `stabilityLag`
///   to `2` words for `1.0 s` before returning to the configured lag (default `1`).
/// - **1-word live replace:** if the preceding 2+ words anchor cleanly, only the single last
///   emitted word changed, and that revised word holds steady across 3 consecutive passes (and
///   `!userTouched`), emits a single clean 1-word replacement (`"US"` → `"UX"`).
/// - **Boundary stutter guard:** suppresses accidental immediate repeats that `Formatter.stutters`
///   would collapse (sharing its exact exclusion list: `"had had"`, `"that that"`, `"very very"`,
///   numbers, and never dropping across sentence punctuation like `"this. This"`).
/// - **Pause flush:** on `trailingSilenceSeconds >= 0.45 s` with 2 identical consecutive trailing
///   passes, drops effective lag to `0` so the sentence tail flushes immediately.
struct StablePrefixConsensus: Sendable {
    /// Minimum trailing silence (seconds) before dropping effective lag to `0` to flush the tail.
    static let defaultPauseFlushSilenceSeconds: Double = 0.45
    /// Duration (seconds) to hold raised `stabilityLag = 2` after an upstream index shift.
    static let shiftLagHoldSeconds: TimeInterval = 1.0
    /// Number of consecutive identical passes required before applying a 1-word live replace.
    static let singleWordReplaceRequiredPasses = 3
    /// Bare vocal hesitation fillers suppressed at the streaming boundary so they never flash into
    /// the user's text field mid-take.
    static let streamingHesitationFillers: Set<String> = [
        "uh", "um", "uhh", "umm", "er", "erm", "ah", "hmm",
    ]
    /// Lowercase 2-letter consonant-only non-word fragments emitted by ASR on aborted false starts
    /// (e.g. `"tr"` before `"use"`). Uppercase acronyms (`"PR"`, `"DR"`, `"ST"`, `"SH"`) are preserved.
    static let streamingTruncatedFragments: Set<String> = [
        "tr", "st", "sh", "th", "wh", "pr", "fr", "br", "cr", "dr", "gr", "pl", "cl", "fl", "sl",
        "ch", "sp", "sc", "sk", "sm", "sn", "sw", "bl", "gl", "wr", "kn",
    ]
    private static let streamingTrailingPunctuation = CharacterSet(charactersIn: ".,!?;:…—–-")

    static func isStreamingBareFiller(_ rawToken: String) -> Bool {
        guard !rawToken.contains("/") else { return false }
        return streamingHesitationFillers.contains(normalizeToken(rawToken))
    }

    static func isStreamingTruncatedFragment(_ rawToken: String) -> Bool {
        guard !rawToken.contains("/"), !rawToken.contains("-"), !rawToken.contains("_") else {
            return false
        }
        let stripped = rawToken.trimmingCharacters(in: streamingTrailingPunctuation)
        guard !stripped.isEmpty, stripped.allSatisfy({ $0.isASCII && $0.isLetter && $0.isLowercase }) else {
            return false
        }
        return streamingTruncatedFragments.contains(stripped)
    }

    static func isStreamingSingleConsonantFragment(_ rawToken: String) -> Bool {
        guard !rawToken.contains("/"), !rawToken.contains("-"), !rawToken.contains("_") else {
            return false
        }
        let stripped = rawToken.trimmingCharacters(in: streamingTrailingPunctuation)
        guard stripped.count == 1,
              let ch = stripped.first,
              ch.isASCII && ch.isLetter && ch.isLowercase
        else { return false }
        return !"aeiou".contains(ch)
    }

    let stabilityLag: Int
    let pauseFlushSilenceSeconds: Double
    private(set) var emittedWords: [String] = []
    private(set) var didPauseFlush = false
    /// Normalized hypothesis tokens consumed so far (including boundary-suppressed stutters) so
    /// anchoring stays locked whether ASR retains or later collapses a duplicate token.
    private var consumedNormalized: [String] = []
    private var expectedEndIndex: Int = 0
    private var shiftLagUntil: TimeInterval?

    private var previousWords: [String] = []
    private var previousNormalized: [String] = []

    private struct PendingReplacement: Equatable, Sendable {
        let normalized: String
        let raw: String
        var streak: Int
    }
    private var pendingReplacement: PendingReplacement?

    init(
        stabilityLag: Int = 1,
        pauseFlushSilenceSeconds: Double = defaultPauseFlushSilenceSeconds
    ) {
        self.stabilityLag = max(0, stabilityLag)
        self.pauseFlushSilenceSeconds = max(0, pauseFlushSilenceSeconds)
    }

    /// Currently active stability lag (raised to at least `2` for `1.0 s` after any index shift).
    func activeStabilityLag(at now: TimeInterval) -> Int {
        if let until = shiftLagUntil, now < until {
            return max(stabilityLag, 2)
        }
        return stabilityLag
    }

    /// Convenience wrapper returning only newly confirmed words to append.
    mutating func ingest(
        hypothesis: String,
        trailingSilenceSeconds: Double = 0,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [String] {
        ingestUpdate(
            hypothesis: hypothesis,
            trailingSilenceSeconds: trailingSilenceSeconds,
            now: now,
            allowSingleWordReplace: false
        ).appendWords
    }

    /// Present an unambiguous extension immediately. If the decoder revises the
    /// last word, replace only that word and only while the editor is untouched.
    /// Upstream changes still go through content anchoring and shift recovery.
    mutating func preview(
        hypothesis: String, trailingSilenceSeconds: Double, now: TimeInterval,
        canRevise: Bool, editableCharacters: Int = KeyUpSuffixDiff.defaultMaxSafeBackspaces
    ) -> ConsensusUpdate {
        var words = Self.tokenize(hypothesis)
        guard let last = words.last else { return .empty }
        // Offline decoders often punctuate every partial as if speech ended.
        // Leave that provisional stop to final polish instead of typing it mid-sentence.
        if last.hasSuffix("."), last.count > 1, !last.dropLast().contains(".") {
            words[words.count - 1].removeLast()
        }
        let norm = words.map(Self.normalizeToken)
        let count = consumedNormalized.count
        var replacement: WordReplacement?
        if !norm.starts(with: consumedNormalized) {
            guard canRevise, let last = emittedWords.last, last.count <= 32,
                  consumedNormalized.last == Self.normalizeToken(last),
                  norm.count >= count, count > 0,
                  norm.starts(with: consumedNormalized.dropLast()),
                  !Self.isStreamingBareFiller(words[count - 1]),
                  !Self.isStreamingTruncatedFragment(words[count - 1]),
                  !Self.isStreamingSingleConsonantFragment(words[count - 1])
            else {
                // A decoder may revise two or more provisional words at once. Neither the old
                // tail anchor nor the single-word correction can ever advance after that.
                if canRevise, let update = resumeRevisedTail(
                    words: words, norm: norm, editableCharacters: editableCharacters
                ) { return update }
                return ingestUpdate(hypothesis: hypothesis, trailingSilenceSeconds: trailingSilenceSeconds,
                                    now: now, allowSingleWordReplace: canRevise)
            }
            replacement = WordReplacement(oldWord: last, newWord: words[count - 1])
            emittedWords[emittedWords.count - 1] = words[count - 1]
            consumedNormalized[count - 1] = norm[count - 1]
        }
        pendingReplacement = nil
        previousWords = words
        previousNormalized = norm
        return emit(words: words, norm: norm, currAnchorEnd: count, confirmedCount: words.count - count,
                    didShift: false, pauseFlush: false, replacement: replacement)
    }

    /// Two successive growing decodes can agree with each other while both have
    /// lost the old tail. Find a unique nearby phrase, even if an earlier word
    /// shifted too. Never search the editor or use a floating single word.
    mutating func recoverPreview(_ hypothesis: String, editable: Int) -> ConsensusUpdate? {
        guard previousNormalized.count > consumedNormalized.count else { return nil }
        var words = Self.tokenize(hypothesis)
        guard let last = words.last, !emittedWords.isEmpty else { return nil }
        if last.hasSuffix("."), last.count > 1, !last.dropLast().contains(".") {
            words[words.count - 1].removeLast()
        }
        let norm = words.map(Self.normalizeToken)
        let stable = zip(norm, previousNormalized).prefix { $0 == $1 }.count
        let old = consumedNormalized
        guard stable >= 3, stable > old.count, !norm.starts(with: old),
              Self.locateContentAnchor(in: norm, consumedNormalized: old,
                                       emittedNormalized: emittedWords.map(Self.normalizeToken),
                                       expectedEndIndex: expectedEndIndex) == nil else { return nil }

        // Re-anchor past an insertion or a rewrite upstream. A short opening
        // draft can instead be replaced in full after exact field verification.
        var boundary: (remove: Int, start: Int)?
        for n in 0...min(8, max(0, old.count - 3)) where old.count - n >= 3 {
            let end = old.count - n
            let key = old[(end - 3)..<end]
            let hits = (3...stable).filter { norm[($0 - 3)..<$0].elementsEqual(key) }
            guard hits.count == 1, let pos = hits.first, abs(end - pos) <= 8,
                  pos + n < stable,
                  !(3...old.count).contains(where: { $0 != end && old[($0 - 3)..<$0].elementsEqual(key) })
            else { continue }
            boundary = (n, pos)
            break
        }
        if boundary == nil, old.count <= 4, norm.first == old.first, stable >= old.count + 2 {
            boundary = (old.count, 0)
        }
        guard let (remove, start) = boundary else { return nil }
        var cursor = start
        var replacement: WordReplacement?
        if remove > 0 {
            let tail = emittedWords.suffix(remove)
            let phrase = tail.joined(separator: " ")
            if tail.map(Self.normalizeToken).elementsEqual(old.suffix(remove)),
               phrase.count + 1 <= min(editable, KeyUpSuffixDiff.defaultMaxSafeBackspaces),
               !Self.isStreamingBareFiller(words[start]), !Self.isStreamingTruncatedFragment(words[start]),
               !Self.isStreamingSingleConsonantFragment(words[start]) {
                replacement = WordReplacement(oldWord: phrase, newWord: words[start])
                emittedWords.removeLast(remove)
                emittedWords.append(words[start])
                cursor += 1
            } else {
                // Leave a frozen pause untouched. Only resume after a stable
                // continuation, with the original context in the same position.
                guard start >= 3, remove <= 2, start + remove == old.count,
                      stable >= old.count + 3, norm.prefix(start).elementsEqual(old.prefix(start)),
                      Set(old.suffix(remove)).isDisjoint(with: norm[old.count..<stable]) else { return nil }
                cursor += remove
            }
        }
        consumedNormalized = Array(norm.prefix(cursor))
        expectedEndIndex = cursor
        previousWords = words
        previousNormalized = norm
        pendingReplacement = nil
        return emit(words: words, norm: norm, currAnchorEnd: cursor, confirmedCount: stable - cursor,
                    didShift: true, pauseFlush: false, replacement: replacement)
    }

    /// Reopen a short, unfrozen tail only after two decodes agree on the new words.
    /// Require an unchanged prefix and exact correspondence with the words actually emitted.
    private mutating func resumeRevisedTail(
        words: [String], norm: [String], editableCharacters: Int
    ) -> ConsensusUpdate? {
        let count = consumedNormalized.count
        guard count >= 5, norm.count > count, previousNormalized.count >= count else { return nil }
        let shared = zip(consumedNormalized, norm).prefix { $0 == $1 }.count
        let changed = count - shared
        guard shared >= 3, (2...6).contains(changed), emittedWords.count >= changed,
              previousNormalized.prefix(count).elementsEqual(norm.prefix(count)),
              Self.locateContentAnchor(in: norm, consumedNormalized: consumedNormalized,
                                       emittedNormalized: emittedWords.map(Self.normalizeToken),
                                       expectedEndIndex: expectedEndIndex) == nil,
              !Self.isStreamingBareFiller(words[shared]),
              !Self.isStreamingTruncatedFragment(words[shared]),
              !Self.isStreamingSingleConsonantFragment(words[shared]) else { return nil }
        let old = emittedWords.suffix(changed)
        guard old.map(Self.normalizeToken).elementsEqual(consumedNormalized.suffix(changed)) else { return nil }
        let tail = old.joined(separator: " ")
        guard tail.count + 1 <= min(editableCharacters, KeyUpSuffixDiff.defaultMaxSafeBackspaces) else { return nil }
        emittedWords.removeLast(changed)
        emittedWords.append(words[shared])
        consumedNormalized = Array(norm.prefix(shared + 1))
        expectedEndIndex = shared + 1
        pendingReplacement = nil
        previousWords = words
        previousNormalized = norm
        return emit(words: words, norm: norm, currAnchorEnd: shared + 1, confirmedCount: words.count - shared - 1,
                    didShift: false, pauseFlush: false,
                    replacement: WordReplacement(oldWord: tail, newWord: words[shared]))
    }

    /// Feeds the latest cumulative partial hypothesis from incremental ASR and returns newly
    /// confirmed words and/or a 3-pass-confirmed 1-word live replacement.
    mutating func ingestUpdate(
        hypothesis: String,
        trailingSilenceSeconds: Double = 0,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        allowSingleWordReplace: Bool = true
    ) -> ConsensusUpdate {
        let words = Self.tokenize(hypothesis)
        let norm = words.map(Self.normalizeToken)

        defer {
            previousWords = words
            previousNormalized = norm
        }

        // Need at least 2 consecutive passes to confirm anything.
        guard !previousNormalized.isEmpty, !words.isEmpty else {
            didPauseFlush = false
            return .empty
        }

        let isSilentPause = trailingSilenceSeconds >= pauseFlushSilenceSeconds
        if !isSilentPause {
            didPauseFlush = false
        }

        // 1. Locate content anchor in `norm`.
        let currAnchor: Int?
        let prevAnchor: Int?

        if emittedWords.isEmpty {
            if !consumedNormalized.isEmpty {
                if norm.starts(with: consumedNormalized) {
                    currAnchor = consumedNormalized.count
                    prevAnchor = previousNormalized.starts(with: consumedNormalized) ? consumedNormalized.count : nil
                } else {
                    // ASR dropped leading suppressed filler/fragment tokens; re-anchor from index 0.
                    consumedNormalized.removeAll(keepingCapacity: true)
                    currAnchor = 0
                    prevAnchor = 0
                }
            } else {
                currAnchor = 0
                prevAnchor = 0
            }
            pendingReplacement = nil
        } else if emittedWords.count == 1 {
            // NEVER search/anchor on a floating 1-word match. Only advance from exact start-of-utterance
            // prefix (accounting for any suppressed leading filler/fragment tokens in `consumedNormalized`).
            let target0 = Self.normalizeToken(emittedWords[0])
            if consumedNormalized.count >= 2, norm.starts(with: consumedNormalized) {
                currAnchor = consumedNormalized.count
                if previousNormalized.starts(with: consumedNormalized) {
                    prevAnchor = consumedNormalized.count
                } else if previousNormalized.first == target0 {
                    prevAnchor = 1
                } else {
                    prevAnchor = nil
                }
            } else if norm.first == target0, previousNormalized.first == target0 {
                currAnchor = 1
                prevAnchor = 1
            } else {
                currAnchor = nil
                prevAnchor = nil
            }
            pendingReplacement = nil
        } else {
            let emittedNorm = emittedWords.map(Self.normalizeToken)
            currAnchor = Self.locateContentAnchor(
                in: norm,
                consumedNormalized: consumedNormalized,
                emittedNormalized: emittedNorm,
                expectedEndIndex: expectedEndIndex
            )

            if let foundCurr = currAnchor {
                pendingReplacement = nil
                // Locate the corresponding anchor in `previousNormalized` around `expectedEndIndex`
                // (or `foundCurr` if `previousNormalized` already had the shifted layout).
                prevAnchor = Self.locateContentAnchor(
                    in: previousNormalized,
                    consumedNormalized: consumedNormalized,
                    emittedNormalized: emittedNorm,
                    expectedEndIndex: expectedEndIndex
                ) ?? Self.locateContentAnchor(
                    in: previousNormalized,
                    consumedNormalized: consumedNormalized,
                    emittedNormalized: emittedNorm,
                    expectedEndIndex: foundCurr
                )
            } else {
                // 2. Normal tail anchor failed: check 1-Word Live Replace candidate ("US" -> "UX")!
                //    Requires >= 2 preceding emitted words anchoring cleanly + only the single last
                //    emitted word changed + 3 consecutive stable passes + !userTouched.
                if let replaceUpdate = evaluateSingleWordReplacement(
                    words: words,
                    norm: norm,
                    now: now,
                    allowSingleWordReplace: allowSingleWordReplace
                ) {
                    return replaceUpdate
                }
                didPauseFlush = false
                return .empty
            }
        }

        guard let currAnchorEnd = currAnchor else {
            didPauseFlush = false
            return .empty
        }

        let didShift = !emittedWords.isEmpty && (currAnchorEnd != expectedEndIndex)
        if didShift {
            shiftLagUntil = now + Self.shiftLagHoldSeconds
            expectedEndIndex = currAnchorEnd
        }

        guard let prevAnchorEnd = prevAnchor else {
            // Re-anchored on this pass after an unanchored pass; wait 1 more pass for 2-pass agreement.
            didPauseFlush = false
            return ConsensusUpdate(
                appendWords: [],
                replaceLastWord: nil,
                didIndexShift: didShift,
                didPauseFlush: false,
                suppressedStutters: 0
            )
        }

        // Count consecutive identical normalized words AFTER the anchor across both passes.
        let prevRemaining = previousNormalized.count - prevAnchorEnd
        let currRemaining = norm.count - currAnchorEnd
        guard currRemaining > 0 else {
            return ConsensusUpdate(
                appendWords: [],
                replaceLastWord: nil,
                didIndexShift: didShift,
                didPauseFlush: didPauseFlush,
                suppressedStutters: 0
            )
        }

        let maxCompare = min(prevRemaining, currRemaining)
        var stableAfterAnchor = 0
        while stableAfterAnchor < maxCompare,
              previousNormalized[prevAnchorEnd + stableAfterAnchor] == norm[currAnchorEnd + stableAfterAnchor]
        {
            stableAfterAnchor += 1
        }

        let baseLag = activeStabilityLag(at: now)
        let trailingWordsStable = (prevRemaining == currRemaining) && (stableAfterAnchor == currRemaining)
        let effectiveLag = (isSilentPause && trailingWordsStable) ? 0 : baseLag

        guard currRemaining > effectiveLag else {
            return ConsensusUpdate(
                appendWords: [],
                replaceLastWord: nil,
                didIndexShift: didShift,
                didPauseFlush: false,
                suppressedStutters: 0
            )
        }

        let maxConfirmable = currRemaining - effectiveLag
        let confirmedCount = min(stableAfterAnchor, maxConfirmable)
        guard confirmedCount > 0 else {
            return ConsensusUpdate(
                appendWords: [],
                replaceLastWord: nil,
                didIndexShift: didShift,
                didPauseFlush: false,
                suppressedStutters: 0
            )
        }

        return emit(words: words, norm: norm, currAnchorEnd: currAnchorEnd, confirmedCount: confirmedCount,
                    didShift: didShift, pauseFlush: effectiveLag == 0, replacement: nil)
    }

    private mutating func emit(
        words: [String], norm: [String], currAnchorEnd: Int, confirmedCount: Int,
        didShift: Bool, pauseFlush: Bool, replacement: WordReplacement?
    ) -> ConsensusUpdate {
        // Hold back trailing bare vocal hesitation fillers and 1–2 letter consonant-only non-word
        // fragments at the streaming boundary until a later ASR update confirms or replaces them.
        var emitCount = confirmedCount
        while emitCount > 0 {
            let tailIndex = currAnchorEnd + emitCount - 1
            let tailWord = words[tailIndex]
            let isAtHypothesisTail = (tailIndex == words.count - 1)
            if Self.isStreamingBareFiller(tailWord)
                || Self.isStreamingTruncatedFragment(tailWord)
                || (isAtHypothesisTail && Self.isStreamingSingleConsonantFragment(tailWord))
            {
                emitCount -= 1
            } else {
                break
            }
        }
        guard emitCount > 0 else {
            return ConsensusUpdate(
                appendWords: [],
                replaceLastWord: replacement,
                didIndexShift: didShift,
                didPauseFlush: false,
                suppressedStutters: 0
            )
        }

        // Emit strictly AFTER `currAnchorEnd`, passing every word through the Boundary Stutter Guard
        // and streaming bare-filler / truncated-fragment filter.
        // An upstream insertion/deletion can move the anchor. Rebase the decoder cursor so
        // subsequent extensions immediately use preview again, independent of displayed edits.
        if currAnchorEnd != consumedNormalized.count || !norm.starts(with: consumedNormalized) {
            consumedNormalized = Array(norm.prefix(currAnchorEnd))
        }
        var newlyConfirmed: [String] = []
        newlyConfirmed.reserveCapacity(emitCount)
        var suppressed = 0

        for offset in 0..<emitCount {
            let wordIdx = currAnchorEnd + offset
            let candidate = words[wordIdx]
            let candidateNorm = norm[wordIdx]
            consumedNormalized.append(candidateNorm)

            if Self.isStreamingBareFiller(candidate) || Self.isStreamingTruncatedFragment(candidate) {
                suppressed += 1
                continue
            }
            if Self.isStreamingSingleConsonantFragment(candidate),
               wordIdx + 1 < words.count,
               let ch = candidateNorm.first,
               norm[wordIdx + 1].count > 1,
               norm[wordIdx + 1].first == ch
            {
                suppressed += 1
                continue
            }

            if let prevEmitted = emittedWords.last,
               Formatter.wouldCollapseStutter(previous: prevEmitted, candidate: candidate)
            {
                suppressed += 1
                continue
            }

            emittedWords.append(candidate)
            newlyConfirmed.append(candidate)
        }

        expectedEndIndex = currAnchorEnd + emitCount
        if pauseFlush, !newlyConfirmed.isEmpty {
            didPauseFlush = true
        }

        return ConsensusUpdate(
            appendWords: newlyConfirmed,
            replaceLastWord: replacement,
            didIndexShift: didShift,
            didPauseFlush: didPauseFlush,
            suppressedStutters: suppressed
        )
    }

    /// Syncs the trailing emitted words after Pause Snap shortens/repairs the open sentence so
    /// subsequent ASR hypotheses keep anchoring cleanly without shifting or duplicating.
    mutating func syncAfterOpenSpanRepair(oldOpenSpan: String, newOpenSpan: String) {
        let oldTokens = Self.tokenize(oldOpenSpan)
        let newTokens = Self.tokenize(newOpenSpan)
        guard !oldTokens.isEmpty, oldTokens.count <= emittedWords.count else { return }
        let start = emittedWords.count - oldTokens.count
        let tailMatches = zip(emittedWords[start...], oldTokens).allSatisfy {
            Self.normalizeToken($0) == Self.normalizeToken($1)
        }
        guard tailMatches else { return }
        emittedWords.replaceSubrange(start..<emittedWords.count, with: newTokens)
        // The next cumulative decode still contains the original speech.
        // Keep its cursor independent of the repaired words shown in the editor.
        pendingReplacement = nil
    }

    mutating func reset() {
        emittedWords.removeAll(keepingCapacity: false)
        consumedNormalized.removeAll(keepingCapacity: false)
        previousWords.removeAll(keepingCapacity: false)
        previousNormalized.removeAll(keepingCapacity: false)
        expectedEndIndex = 0
        shiftLagUntil = nil
        pendingReplacement = nil
        didPauseFlush = false
    }

    // MARK: - Anchor Search & 1-Word Live Replace

    private mutating func evaluateSingleWordReplacement(
        words: [String],
        norm: [String],
        now: TimeInterval,
        allowSingleWordReplace: Bool
    ) -> ConsensusUpdate? {
        // Must have >= 2 preceding emitted words before the single last emitted word.
        guard emittedWords.count >= 3 else {
            pendingReplacement = nil
            return nil
        }

        let precedingEmitted = Array(emittedWords.dropLast()).map(Self.normalizeToken)
        let precedingConsumed = consumedNormalized.count >= 3
            ? Array(consumedNormalized.dropLast())
            : precedingEmitted
        let preExpectedEnd = max(0, expectedEndIndex - 1)

        guard let preAnchorEnd = Self.locateContentAnchor(
            in: norm,
            consumedNormalized: precedingConsumed,
            emittedNormalized: precedingEmitted,
            expectedEndIndex: preExpectedEnd
        ), preAnchorEnd < words.count else {
            pendingReplacement = nil
            return nil
        }

        let oldWord = emittedWords[emittedWords.count - 1]
        let oldNorm = Self.normalizeToken(oldWord)
        let candidateRaw = words[preAnchorEnd]
        let candidateNorm = norm[preAnchorEnd]

        guard !candidateNorm.isEmpty,
              candidateNorm != oldNorm,
              !Self.isStreamingBareFiller(candidateRaw),
              !Self.isStreamingTruncatedFragment(candidateRaw),
              !Self.isStreamingSingleConsonantFragment(candidateRaw),
              !Formatter.wouldCollapseStutter(previous: emittedWords[emittedWords.count - 2], candidate: candidateRaw)
        else {
            pendingReplacement = nil
            return nil
        }

        let nextStreak: Int
        if let existing = pendingReplacement, existing.normalized == candidateNorm {
            nextStreak = existing.streak + 1
        } else {
            nextStreak = 1
        }
        pendingReplacement = PendingReplacement(normalized: candidateNorm, raw: candidateRaw, streak: nextStreak)

        guard nextStreak >= Self.singleWordReplaceRequiredPasses, allowSingleWordReplace else {
            return nil
        }

        // Confirmed across 3 consecutive passes! Commit the single-word replacement.
        let replacement = WordReplacement(oldWord: oldWord, newWord: candidateRaw)
        emittedWords[emittedWords.count - 1] = candidateRaw
        if !consumedNormalized.isEmpty {
            consumedNormalized[consumedNormalized.count - 1] = candidateNorm
        } else {
            consumedNormalized = emittedWords.map(Self.normalizeToken)
        }
        let newEnd = preAnchorEnd + 1
        let shifted = newEnd != expectedEndIndex
        if shifted {
            shiftLagUntil = now + Self.shiftLagHoldSeconds
        }
        expectedEndIndex = newEnd
        pendingReplacement = nil

        return ConsensusUpdate(
            appendWords: [],
            replaceLastWord: replacement,
            didIndexShift: shifted,
            didPauseFlush: false,
            suppressedStutters: 0
        )
    }

    /// Locates the last 3 words within `±3` of `expectedEndIndex` (nearest match first), falling
    /// back to the last 2 words within `±2` of `expectedEndIndex`. NEVER anchors on 1 word alone.
    private static func locateContentAnchor(
        in haystack: [String],
        consumedNormalized: [String],
        emittedNormalized: [String],
        expectedEndIndex: Int
    ) -> Int? {
        // 1. Try 3-word anchor within ±3 positions (preferring consumed history, then emitted).
        if consumedNormalized.count >= 3,
           let end = searchAnchor(
               needle: Array(consumedNormalized.suffix(3)),
               in: haystack,
               expectedEndIndex: expectedEndIndex,
               maxDelta: 3
           )
        {
            return end
        }
        if emittedNormalized.count >= 3, emittedNormalized != consumedNormalized,
           let end = searchAnchor(
               needle: Array(emittedNormalized.suffix(3)),
               in: haystack,
               expectedEndIndex: expectedEndIndex,
               maxDelta: 3
           )
        {
            return end
        }

        // 2. Fallback to 2-word anchor within ±2 positions. NEVER fall back to 1 word!
        if consumedNormalized.count >= 2,
           let end = searchAnchor(
               needle: Array(consumedNormalized.suffix(2)),
               in: haystack,
               expectedEndIndex: expectedEndIndex,
               maxDelta: 2
           )
        {
            return end
        }
        if emittedNormalized.count >= 2, emittedNormalized != consumedNormalized,
           let end = searchAnchor(
               needle: Array(emittedNormalized.suffix(2)),
               in: haystack,
               expectedEndIndex: expectedEndIndex,
               maxDelta: 2
           )
        {
            return end
        }

        return nil
    }

    private static func searchAnchor(
        needle: [String],
        in haystack: [String],
        expectedEndIndex: Int,
        maxDelta: Int
    ) -> Int? {
        let k = needle.count
        guard k >= 2, haystack.count >= k else { return nil }
        let expectedStart = expectedEndIndex - k

        // Nearest match first: 0, -1, +1, -2, +2, ...
        for dist in 0...maxDelta {
            let candidates = dist == 0 ? [0] : [-dist, dist]
            for delta in candidates {
                let start = expectedStart + delta
                guard start >= 0, start + k <= haystack.count else { continue }
                var matches = true
                for i in 0..<k {
                    if haystack[start + i] != needle[i] {
                        matches = false
                        break
                    }
                }
                if matches {
                    return start + k
                }
            }
        }
        return nil
    }

    static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func normalizeToken(_ token: String) -> String {
        let trimSet = CharacterSet(charactersIn: ".,!?;:\"'()[]{}—–-…“”‘’`")
        let stripped = token.trimmingCharacters(in: trimSet).lowercased()
        return stripped.isEmpty ? token.lowercased() : stripped
    }
}

// MARK: - Pause Snap Engine

/// Computes a deletion/repair-only Pause Snap edit for the currently open sentence after
/// `>= 0.45 s` of trailing silence, applying Yap's lightweight stutter/repair rules plus
/// `YapRepair-22M` with strict no-flicker caps (`48` standard / `120` YapRepair sentence drop).
enum PauseSnapEngine {
    static let silenceThresholdSeconds: Double = 0.45
    static let maxStandardBackspaces = 48
    static let maxYapRepairBackspaces = 120
    static let maxBurstDurationSeconds: Double = 0.04

    struct Plan: Equatable, Sendable {
        let backspaceCount: Int
        let replacementText: String
        let repairedOpenSpan: String
        let usedYapRepair: Bool
    }

    static func computePlan(
        openSpan: String,
        userTouched: Bool,
        formatterPass: (String) -> String = Formatter.formatLivePauseSnap,
        sentenceRepairPass: (String) -> String = { SentenceRepairer.shared.repair($0) }
    ) -> Plan? {
        guard !userTouched else { return nil }
        guard !openSpan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let hadLeadingSpace = openSpan.hasPrefix(" ")
        let hadTrailingSpace = openSpan.hasSuffix(" ")
        let afterFormatter = formatterPass(openSpan)
        var afterRepair = sentenceRepairPass(afterFormatter)
        if hadLeadingSpace, !afterRepair.isEmpty, !afterRepair.hasPrefix(" ") {
            afterRepair = " " + afterRepair
        }
        if hadTrailingSpace, !afterRepair.isEmpty, !afterRepair.hasSuffix(" ") {
            afterRepair.append(" ")
        }

        let usedYapRepair = (afterRepair != afterFormatter)
        guard afterRepair != openSpan else { return nil }
        // No-flicker rule: deletion/repair only (never expand with digit/paragraph rewrites mid-take).
        guard afterRepair.count <= openSpan.count else { return nil }

        let origChars = Array(openSpan)
        let repChars = Array(afterRepair)
        let minLen = min(origChars.count, repChars.count)
        var common = 0
        while common < minLen, origChars[common] == repChars[common] {
            common += 1
        }
        let backspaces = origChars.count - common
        let cap = usedYapRepair ? maxYapRepairBackspaces : maxStandardBackspaces
        guard backspaces > 0, backspaces <= cap else { return nil }

        return Plan(
            backspaceCount: backspaces,
            replacementText: String(repChars[common...]),
            repairedOpenSpan: afterRepair,
            usedYapRepair: usedYapRepair
        )
    }

    /// Computes a per-backspace delay (ns) for instant Pause Snap deletion bursts (`0` for `<= 8`
    /// backspaces, `250–300 µs` for larger counts so even 60–120 char repairs finish in `<= 30 ms`).
    static func burstStepDelayNanoseconds(totalKeystrokes: Int) -> UInt64 {
        SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: totalKeystrokes)
    }
}

// MARK: - Positive-Proof Focus Gate

/// Raw accessibility signals gathered for positive-proof live-typing eligibility.
struct LiveTypingFocusSignals: Equatable, Sendable {
    let axTrusted: Bool
    let pasteMode: Config.Paste
    let bundleID: String?
    let role: String?
    let subrole: String?
    let selectedTextSettable: Bool
    let axEditable: Bool
    let isChromiumOrElectron: Bool
}

/// Positive proof required before Live Dictation may emit bare keystrokes.
///
/// Guarantees:
/// - NEVER allows `.unknown` focus (web page body, groups, windows, Desktop, Finder non-text,
///   buttons, lists) or `AXSecureTextField`.
/// - `pasteMode == .always` means `"always ⌘V"` and NEVER grants live typing on unproven focus.
enum LiveTypingFocusProof: Equatable, Sendable {
    case nativeTextInput
    case chromiumEditable
    case opaqueTerminal(bundleID: String)
    case unproven(reason: String)

    var isProven: Bool {
        switch self {
        case .nativeTextInput, .chromiumEditable, .opaqueTerminal:
            return true
        case .unproven:
            return false
        }
    }

    var isOpaqueTerminal: Bool {
        if case .opaqueTerminal = self { return true }
        return false
    }

    static func evaluate(_ signals: LiveTypingFocusSignals) -> LiveTypingFocusProof {
        guard signals.axTrusted else {
            return .unproven(reason: "ax_not_trusted")
        }
        guard signals.pasteMode != .clipboard else {
            return .unproven(reason: "clipboard_only")
        }
        // Privacy & safety: NEVER stream bare letters into a password/secure field.
        if signals.subrole == "AXSecureTextField" || signals.role == "AXSecureTextField" {
            return .unproven(reason: "secure_text_field")
        }

        // 1. Native editable text role (`AXTextField`, `AXTextArea`, `AXComboBox`, `AXSearchField`)
        //    or settable `AXSelectedText` (also covers Terminal.app and iTerm2 which expose AXTextArea).
        if let role = signals.role, Inserter.textRoles.contains(role) {
            return signals.isChromiumOrElectron ? .chromiumEditable : .nativeTextInput
        }
        if signals.selectedTextSettable {
            return signals.isChromiumOrElectron ? .chromiumEditable : .nativeTextInput
        }

        // 2. Chromium / Electron editable input (`AXEditable == true`, e.g. contenteditable composers).
        if signals.axEditable {
            return .chromiumEditable
        }

        // 3. Allowlisted GPU terminals (Ghostty, Warp, Kitty, Alacritty, WezTerm, Zed).
        if let bundleID = signals.bundleID, TypingCaretLocator.gpuTerminalBundleIDs.contains(bundleID) {
            return .opaqueTerminal(bundleID: bundleID)
        }

        // Everything else (`.unknown`, Finder desktop/list, AXWebArea without AXEditable, AXGroup,
        // AXWindow, buttons, lists — even when `pasteMode == .always`!) stays unproven in `Listening`.
        return .unproven(reason: signals.role ?? "no_focused_element")
    }
}

// MARK: - User Touch Classifier

/// Classifies real user HID events while the origin app is frontmost to maintain `userTouched`.
enum UserTouchClassifier {
    /// Virtual key codes for `⌘`-modified app/window/tab navigation shortcuts that switch focus
    /// without editing the origin text field.
    private static let commandNavigationKeyCodes: Set<Int64> = [
        Int64(kVK_Tab),       // ⌘Tab (app switch)
        Int64(kVK_ANSI_Grave),// ⌘` (window switch)
        Int64(kVK_Space),     // ⌘Space (Spotlight / launcher)
        Int64(kVK_ANSI_H),    // ⌘H (hide)
        Int64(kVK_ANSI_M),    // ⌘M (minimize)
        Int64(kVK_ANSI_Q),    // ⌘Q (quit)
        Int64(kVK_ANSI_W),    // ⌘W (close tab/window)
        Int64(kVK_ANSI_T),    // ⌘T (new tab)
        Int64(kVK_ANSI_N),    // ⌘N (new window)
        Int64(kVK_ANSI_L),    // ⌘L (address bar)
        Int64(kVK_ANSI_K),    // ⌘K (command palette / channel switcher)
        Int64(kVK_ANSI_1), Int64(kVK_ANSI_2), Int64(kVK_ANSI_3),
        Int64(kVK_ANSI_4), Int64(kVK_ANSI_5), Int64(kVK_ANSI_6),
        Int64(kVK_ANSI_7), Int64(kVK_ANSI_8), Int64(kVK_ANSI_9),
        Int64(kVK_ANSI_LeftBracket), Int64(kVK_ANSI_RightBracket),
        Int64(kVK_LeftArrow), Int64(kVK_RightArrow),
    ]

    static func shouldMarkUserTouchedForKeyDown(
        userData: Int64,
        keyCode: Int64,
        flags: CGEventFlags,
        originAppIsFrontmost: Bool
    ) -> Bool {
        guard originAppIsFrontmost else { return false }
        guard userData != HotkeyMonitor.syntheticEventTag else { return false }
        if keyCode == Int64(kVK_Escape) { return false }
        // Ignore ⌘-modified app/tab/window switching keys so switching away doesn't poison resume.
        if flags.contains(.maskCommand), commandNavigationKeyCodes.contains(keyCode) {
            return false
        }
        return true
    }

    static func shouldMarkUserTouchedForMouseDown(
        originAppIsFrontmost: Bool,
        isActivatingReturnClick: Bool,
        clickedInsideOriginApp: Bool = true
    ) -> Bool {
        guard originAppIsFrontmost else { return false }
        guard !isActivatingReturnClick else { return false }
        guard clickedInsideOriginApp else { return false }
        return true
    }
}

// MARK: - Return Safety Check & Smart Detached Clipboard

struct ReturnSafetyInput: Equatable, Sendable {
    let isOpaqueTerminal: Bool
    let userTouched: Bool
    let sameElement: Bool
    let selectionLength: Int?
    let textBeforeCaret: String?
    let alreadyTypedText: String
}

enum ReturnSafetyResult: Equatable, Sendable {
    case safe
    case unsafe(reason: String)

    var isSafe: Bool {
        if case .safe = self { return true }
        return false
    }
}

/// Evaluates whether it is 100% safe to resume typing / drain buffered words into the origin field.
/// - Readable fields must pass ALL 3: (1) `CFEqual` same element, (2) zero-length selection
///   (`selectedRange.length == 0`), (3) text before caret ends with the last `32` typed characters
///   (or the full typed prefix if `< 32` chars).
/// - Opaque GPU terminals resume only if `!userTouched`.
enum ReturnSafetyCheck {
    static let suffixMatchCharacterCount = 32

    static func evaluate(_ input: ReturnSafetyInput) -> ReturnSafetyResult {
        if input.isOpaqueTerminal {
            return input.userTouched ? .unsafe(reason: "opaque_terminal_user_touched") : .safe
        }

        // 1. Same AX element (`CFEqual`).
        guard input.sameElement else {
            return .unsafe(reason: "element_changed")
        }
        // 2. Zero-length selection (caret, not a highlighted range).
        guard let selLen = input.selectionLength, selLen == 0 else {
            return .unsafe(reason: "selection_nonzero_or_unreadable")
        }
        // 3. Text immediately before caret ends with the last 32 typed characters (or full prefix if < 32).
        guard let rawBefore = input.textBeforeCaret else {
            return .unsafe(reason: "text_before_caret_unreadable")
        }
        let before = rawBefore.replacingOccurrences(of: "\u{00A0}", with: " ")
        let expected = String(input.alreadyTypedText.suffix(suffixMatchCharacterCount))
        guard expected.isEmpty || before.hasSuffix(expected) else {
            return .unsafe(reason: "caret_suffix_mismatch")
        }
        return .safe
    }
}

struct SmartClipboardPayload: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case restOnly
        case fullText
    }

    let text: String
    let kind: Kind
    let toastTitle: String
    let toastDetail: String
}

/// Resolves what to copy to the clipboard when a live-typing take ends in `Detached`:
/// - Rest-only (`"Rest copied"` / `"⌘V to finish"`) if the already-typed prefix is still intact in
///   the origin field and there is remaining untyped text.
/// - Full text (`"Copied"` / `"⌘V to paste"`) if the typed prefix is gone, unreadable, or empty.
enum SmartDetachedClipboard {
    static func resolve(
        alreadyTypedText: String,
        finalText: String,
        originFieldText: String?
    ) -> SmartClipboardPayload {
        let fullPayload = SmartClipboardPayload(
            text: finalText,
            kind: .fullText,
            toastTitle: "Copied",
            toastDetail: "⌘V to paste"
        )

        guard !alreadyTypedText.isEmpty,
              let rawFieldText = originFieldText,
              !rawFieldText.isEmpty
        else {
            return fullPayload
        }

        let fieldText = rawFieldText.replacingOccurrences(of: "\u{00A0}", with: " ")
        let trimmedTyped = alreadyTypedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTyped.isEmpty else { return fullPayload }

        // Check whether the already-typed prefix is still intact in the origin field.
        let checkSnippet = String(trimmedTyped.suffix(ReturnSafetyCheck.suffixMatchCharacterCount))
        let prefixIntact = fieldText.contains(alreadyTypedText)
            || fieldText.contains(trimmedTyped)
            || fieldText.contains(checkSnippet)
        guard prefixIntact else { return fullPayload }

        guard let rest = extractUntypedRest(alreadyTyped: alreadyTypedText, finalText: finalText),
              !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return fullPayload
        }

        return SmartClipboardPayload(
            text: rest,
            kind: .restOnly,
            toastTitle: "Rest copied",
            toastDetail: "⌘V to finish"
        )
    }

    /// Computes only the untyped tail of `finalText` that follows `alreadyTyped`, never duplicating
    /// already-typed words.
    static func extractUntypedRest(alreadyTyped: String, finalText: String) -> String? {
        guard !alreadyTyped.isEmpty, !finalText.isEmpty else { return nil }

        // 1. Exact suffix patch with zero backspaces (most common case).
        let patch = KeyUpSuffixDiff.compute(alreadyTyped: alreadyTyped, finalText: finalText)
        if patch.backspaceCount == 0, !patch.textToInsert.isEmpty {
            return patch.textToInsert
        }

        // 2. Case-insensitive prefix match (e.g. "hello world " vs "Hello world how are you?").
        let trimmedAlready = alreadyTyped.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlready.isEmpty,
           finalText.count > trimmedAlready.count,
           finalText.prefix(trimmedAlready.count).lowercased() == trimmedAlready.lowercased()
        {
            var rest = String(finalText.dropFirst(trimmedAlready.count))
            if alreadyTyped.hasSuffix(" "), rest.hasPrefix(" ") {
                rest.removeFirst()
            }
            return rest
        }

        // 3. Word-level tail anchor in `finalText` (e.g. early punctuation changed before detaching).
        let typedWords = StablePrefixConsensus.tokenize(alreadyTyped).map(StablePrefixConsensus.normalizeToken)
        let finalSpans = KeyUpSuffixDiff.wordSpans(in: finalText)
        guard !typedWords.isEmpty, !finalSpans.isEmpty else { return nil }

        let maxAnchor = min(3, typedWords.count)
        let minAnchor = typedWords.count == 1 ? 1 : 2
        for anchorLen in stride(from: maxAnchor, through: minAnchor, by: -1) {
            let needle = Array(typedWords.suffix(anchorLen))
            if anchorLen == 1, KeyUpSuffixDiff.weakSingleAnchorStopwords.contains(needle[0]) {
                continue
            }
            guard finalSpans.count >= anchorLen else { continue }
            let candidates = KeyUpSuffixDiff.matchingAnchorStarts(
                needle: needle,
                in: finalSpans,
                expectedEndIndex: typedWords.count
            )
            for idx in candidates {
                let endIdx = finalSpans[idx + anchorLen - 1].endIndex
                var rest = String(finalText[endIdx...])
                if alreadyTyped.hasSuffix(" "), rest.hasPrefix(" ") {
                    rest.removeFirst()
                }
                let finalPreTokens = finalSpans[0..<(idx + anchorLen)].map(\.normalized)
                if KeyUpSuffixDiff.wouldDuplicateTailSpan(
                    keptTyped: alreadyTyped,
                    insertedText: rest,
                    finalPreAnchorTokens: finalPreTokens
                ) {
                    continue
                }
                return rest
            }
        }
        return nil
    }
}

// MARK: - Focus-Handoff State Machine

enum LiveTypingState: Equatable, Sendable {
    case idle
    case listening
    case live
    case held(bufferedWords: Int)
    case draining(bufferedWords: Int)
    case detached
    case parked(bufferedWords: Int)
    case landed
}

enum LiveTypingKeyUpDecision: Equatable, Sendable {
    case fallthroughToInserter
    case finalizeLive(allowPostActions: Bool)
    case park(bufferedWords: Int)
    case detachedSmartCopy

    func forComposer(bundleID: String?, typed: String, userTouched: Bool) -> Self {
        guard LiveDraftEdit.requiresVerifiedTail(bundleID) else { return self }
        switch self {
        case .finalizeLive(allowPostActions: true) where typed.isEmpty && !userTouched:
            // A short take never emitted a preview. Use normal one-shot delivery.
            return .fallthroughToInserter
        case .park:
            // A parked keystroke replay can't verify the entire draft on return.
            return .detachedSmartCopy
        default: return self
        }
    }
}

/// Pure, deterministic state machine governing `Listening → Live → Held → Draining → Detached / Parked`.
struct LiveTypingFocusStateMachine: Equatable, Sendable {
    private(set) var state: LiveTypingState = .idle
    /// Set to `true` the moment a session ever leaves `.live` (enters `.held`, `.parked`, or
    /// `.detached`). Guarantees auto-send and voice commands NEVER fire afterward.
    private(set) var everLeftLive: Bool = false

    var allowPostActions: Bool {
        !everLeftLive && state == .live
    }

    @discardableResult
    mutating func begin(proof: LiveTypingFocusProof) -> LiveTypingState {
        everLeftLive = false
        state = proof.isProven ? .live : .listening
        return state
    }

    @discardableResult
    mutating func promoteFromListening(proof: LiveTypingFocusProof) -> LiveTypingState {
        guard state == .listening, proof.isProven else { return state }
        state = .live
        return state
    }

    @discardableResult
    mutating func focusLost(bufferedWords: Int = 0) -> LiveTypingState {
        switch state {
        case .live, .draining:
            everLeftLive = true
            state = .held(bufferedWords: max(0, bufferedWords))
        case .held:
            state = .held(bufferedWords: max(0, bufferedWords))
        default:
            break
        }
        return state
    }

    @discardableResult
    mutating func updateHeldBuffer(count: Int) -> LiveTypingState {
        if case .held = state {
            state = .held(bufferedWords: max(0, count))
        }
        return state
    }

    @discardableResult
    mutating func applyReturnCheck(_ result: ReturnSafetyResult, bufferedWords: Int) -> LiveTypingState {
        switch state {
        case .held, .parked:
            if result.isSafe {
                state = .draining(bufferedWords: max(0, bufferedWords))
            } else {
                everLeftLive = true
                state = .detached
            }
        default:
            break
        }
        return state
    }

    @discardableResult
    mutating func updateDrainingBuffer(remaining: Int) -> LiveTypingState {
        if case .draining = state {
            state = .draining(bufferedWords: max(0, remaining))
        }
        return state
    }

    @discardableResult
    mutating func finishDraining(wasParked: Bool) -> LiveTypingState {
        guard case .draining = state else { return state }
        state = wasParked ? .landed : .live
        return state
    }

    @discardableResult
    mutating func handleKeyUp(remainingWords: Int) -> LiveTypingKeyUpDecision {
        switch state {
        case .idle, .listening, .landed:
            return .fallthroughToInserter
        case .live:
            return .finalizeLive(allowPostActions: !everLeftLive)
        case .draining:
            return .finalizeLive(allowPostActions: false)
        case .held:
            everLeftLive = true
            if remainingWords > 0 {
                state = .parked(bufferedWords: remainingWords)
                return .park(bufferedWords: remainingWords)
            }
            return .finalizeLive(allowPostActions: false)
        case .parked(let count):
            return .park(bufferedWords: count)
        case .detached:
            everLeftLive = true
            return .detachedSmartCopy
        }
    }

    /// Once the user may have sent the draft, a new empty composer can still
    /// be the very same AX element. Never resume typing into it.
    mutating func submitted() {
        switch state {
        case .live, .draining, .held:
            everLeftLive = true
            state = .detached
        default: break
        }
    }

    mutating func markLanded() {
        state = .landed
    }

    mutating func reset() {
        state = .idle
        everLeftLive = false
    }
}

// MARK: - Voice-Paced Adaptive Character Drip

/// Tracks the speaker's rolling speaking rate (chars/sec) and adapts keystroke drip speed so
/// live typing glides continuously at ~1.15× voice pace when backlog is small, accelerating
/// smoothly only if backlog builds — eliminating chunky burst-and-stall interval pasting.
struct VoicePacedCadence: Sendable {
    static let defaultSpeakingCharsPerSecond: Double = 18.0
    static let minSpeakingCharsPerSecond: Double = 12.0
    static let maxSpeakingCharsPerSecond: Double = 34.0
    static let minCruiseCharsPerSecond: Double = 16.0
    static let maxCruiseCharsPerSecond: Double = 32.0
    static let lowBacklogLimit = 10
    static let accelerateThreshold = 14
    static let maxCatchUpCharsPerSecond: Double = 65.0

    private(set) var speakingCharsPerSecond: Double = defaultSpeakingCharsPerSecond
    private var lastArrivalTime: TimeInterval?

    init(initialSpeakingCharsPerSecond: Double = defaultSpeakingCharsPerSecond) {
        self.speakingCharsPerSecond = Self.clamp(
            initialSpeakingCharsPerSecond,
            min: Self.minSpeakingCharsPerSecond,
            max: Self.maxSpeakingCharsPerSecond
        )
    }

    /// Updates the rolling speaking rate EMA from newly confirmed characters arriving at monotonic
    /// timestamp `now` (seconds). Long silence pauses (`> 2.5 s`) reset the anchor instead of
    /// pulling down the estimated speech rate.
    mutating func recordArrival(charCount: Int, now: TimeInterval) {
        guard charCount > 0 else { return }
        defer { lastArrivalTime = now }
        guard let prev = lastArrivalTime else { return }
        let dt = now - prev
        guard dt >= 0.08, dt <= 2.5 else { return }
        let sample = Self.clamp(
            Double(charCount) / dt,
            min: Self.minSpeakingCharsPerSecond,
            max: Self.maxSpeakingCharsPerSecond
        )
        speakingCharsPerSecond = speakingCharsPerSecond * 0.65 + sample * 0.35
    }

    /// Computes the smooth target emission rate (chars/sec) for `backlogChars` remaining in queue.
    func targetCharsPerSecond(backlogChars: Int) -> Double {
        let backlog = max(0, backlogChars)
        let cruiseRate = Self.clamp(
            speakingCharsPerSecond * 1.15,
            min: Self.minCruiseCharsPerSecond,
            max: Self.maxCruiseCharsPerSecond
        )
        if backlog <= Self.lowBacklogLimit {
            return cruiseRate
        }
        if backlog <= Self.accelerateThreshold {
            let t = Double(backlog - Self.lowBacklogLimit) / Double(Self.accelerateThreshold - Self.lowBacklogLimit)
            let rampTarget = max(cruiseRate, 35.0)
            return cruiseRate + (rampTarget - cruiseRate) * t
        }
        let catchUpStart = max(cruiseRate, 35.0)
        let t = min(1.0, Double(backlog - Self.accelerateThreshold) / 30.0)
        return catchUpStart + (Self.maxCatchUpCharsPerSecond - catchUpStart) * t
    }

    /// Instant zero-emulation per-character delay (words post atomically via chunked Unicode events).
    func charDelayNanoseconds(backlogChars: Int) -> UInt64 {
        0
    }

    /// Zero artificial inter-word breath pause so words snap in immediately.
    func wordBreathNanoseconds(backlogChars: Int) -> UInt64 {
        0
    }

    /// Zero artificial per-character drain delay — buffered tails snap in via chunked Unicode bursts.
    static func drainCharDelayNanoseconds(totalChars: Int, maxDurationSeconds: Double = 0.45) -> UInt64 {
        0
    }

    mutating func reset() {
        speakingCharsPerSecond = Self.defaultSpeakingCharsPerSecond
        lastArrivalTime = nil
    }

    private static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        Swift.max(lo, Swift.min(hi, value))
    }
}

// MARK: - Key-Up Minimal Suffix Diff

struct KeyUpPatch: Equatable, Sendable {
    /// Number of trailing characters of `alreadyTyped` to delete via Backspace (`kVK_Delete`).
    let backspaceCount: Int
    /// Exact suffix text to insert after backspacing.
    let textToInsert: String
    /// True when paragraph-preservation anchored on the tail instead of replacing an early edit.
    let preservedEarlyParagraph: Bool

    var isNoOp: Bool { backspaceCount == 0 && textToInsert.isEmpty }

    var containsActionKeys: Bool {
        textToInsert.contains { $0.isNewline || $0 == "\t" }
    }

    func prefersVerifiedSelection(before: String, final: String) -> Bool {
        guard !before.isEmpty, !final.isEmpty, before != final else { return false }
        return containsActionKeys || backspaceCount > SyntheticUnicodeTyper.instantBackspaceThreshold ||
            (preservedEarlyParagraph && String(before.dropLast(backspaceCount)) + textToInsert != final)
    }

    /// A refused rewrite and an exact match can both produce an empty patch.
    func needsRecovery(before: String, after: String, final: String) -> Bool {
        guard !final.isEmpty else { return false }
        let patched = String(before.dropLast(backspaceCount)) + textToInsert
        if after != patched && !isNoOp { return true }
        guard after != final, isNoOp || preservedEarlyParagraph else { return false }
        // A successful tail edit can leave a wrong word hundreds of characters earlier.
        // Never auto-submit that as a finished dictation. Cosmetic differences are fine.
        return KeyUpSuffixDiff.wordSpans(in: after).map(\.normalized)
            != KeyUpSuffixDiff.wordSpans(in: final).map(\.normalized)
    }
}

/// Computes the minimal trailing edit required on key-up to reconcile `alreadyTyped` with the
/// complete formatted `finalText` — appending remaining words cleanly, fixing tiny trailing
/// punctuation/clause cleanups via minimal Backspace + retype, and NEVER deleting a whole paragraph.
enum KeyUpSuffixDiff {
    /// Maximum trailing characters we will backspace for routine punctuation / trailing-word cleanup.
    static let defaultMaxSafeBackspaces = 48
    /// Extended backspace cap when reconciling an active-sentence spoken self-correction
    /// (e.g. `"10 minutes? No, 20 minutes."` → `"20 minutes?"`).
    static let maxSelfCorrectionBackspaces = 120
    /// Extended backspace cap for faithful single-paragraph polish/cleanup reconciliations
    /// (e.g. mid-sentence filler removal, homophone repair, compound merges) executed via fast
    /// chunked backspace + Unicode bursts (`<= 30 ms`). Never crosses `\n` paragraph breaks.
    static let maxSingleParagraphPolishBackspaces = 240

    private static let selfCorrectionSingleCues: Set<String> = [
        "no", "actually", "wait", "sorry", "instead", "not", "nevermind",
    ]
    private static let selfCorrectionPhraseCues: [(String, String)] = [
        ("i", "mean"), ("scratch", "that"), ("never", "mind"), ("make", "that"), ("make", "it"),
    ]

    static func compute(
        alreadyTyped: String,
        finalText: String,
        maxSafeBackspaces: Int = defaultMaxSafeBackspaces,
        allowBackspaces: Bool = true
    ) -> KeyUpPatch {
        if alreadyTyped == finalText {
            return KeyUpPatch(backspaceCount: 0, textToInsert: "", preservedEarlyParagraph: false)
        }
        if alreadyTyped.isEmpty {
            return KeyUpPatch(backspaceCount: 0, textToInsert: finalText, preservedEarlyParagraph: false)
        }
        if finalText.isEmpty {
            return KeyUpPatch(backspaceCount: 0, textToInsert: "", preservedEarlyParagraph: true)
        }

        if !allowBackspaces {
            let tail = appendOnlyTail(alreadyTyped: alreadyTyped, finalText: finalText)
            return KeyUpPatch(
                backspaceCount: 0,
                textToInsert: tail,
                preservedEarlyParagraph: !finalText.hasPrefix(alreadyTyped)
            )
        }

        let aChars = Array(alreadyTyped)
        let fChars = Array(finalText)

        // 1. Exact common character prefix from index 0.
        let minLen = min(aChars.count, fChars.count)
        var common = 0
        while common < minLen, aChars[common] == fChars[common] {
            common += 1
        }

        let exactBackspaces = aChars.count - common
        // Pure append!
        if exactBackspaces == 0 {
            return KeyUpPatch(
                backspaceCount: 0,
                textToInsert: String(fChars[common...]),
                preservedEarlyParagraph: false
            )
        }

        // Small trailing patch (e.g. punctuation, trailing space removal, or last-word repair).
        let effectiveCap: Int = aChars.count > 64
            ? min(maxSafeBackspaces, aChars.count / 2)
            : maxSafeBackspaces
        if exactBackspaces <= effectiveCap {
            return KeyUpPatch(
                backspaceCount: exactBackspaces,
                textToInsert: String(fChars[common...]),
                preservedEarlyParagraph: false
            )
        }

        // 1b. Active-sentence spoken self-correction rewrite (up to ~120 chars back within the
        //     current paragraph): e.g. `"Can you wake me up in 10 minutes? No, 20 minutes. "` →
        //     `"Can you wake me up in 20 minutes?"`.
        if exactBackspaces <= maxSelfCorrectionBackspaces {
            let retracted = String(aChars[common...])
            let replacement = String(fChars[common...])
            if isActiveSentenceSelfCorrection(retracted: retracted, replacement: replacement) {
                return KeyUpPatch(
                    backspaceCount: exactBackspaces,
                    textToInsert: replacement,
                    preservedEarlyParagraph: false
                )
            }
        }

        // 1c. Case-insensitive prefix match for self-corrections when an earlier capitalization
        //     change prevented an exact prefix match from index 0.
        var ciCommon = 0
        while ciCommon < minLen, String(aChars[ciCommon]).lowercased() == String(fChars[ciCommon]).lowercased() {
            ciCommon += 1
        }
        let ciBackspaces = aChars.count - ciCommon
        if ciCommon > common, ciBackspaces <= maxSelfCorrectionBackspaces {
            let retracted = String(aChars[ciCommon...])
            let replacement = String(fChars[ciCommon...])
            if isActiveSentenceSelfCorrection(retracted: retracted, replacement: replacement) {
                return KeyUpPatch(
                    backspaceCount: ciBackspaces,
                    textToInsert: replacement,
                    preservedEarlyParagraph: ciCommon > 0
                )
            }
        }

        // 1d. Single-paragraph polish reconciliation: when an LLM or deterministic polish cleans
        //     mid-sentence words (e.g. `", "` -> `" for "`, `"pseudo"` -> `"sudo"`, `"uh tr"`
        //     stripped, `"pass key"` -> `"passkey"`), reconcile cleanly from `common` via fast
        //     chunked backspace + Unicode bursts instead of discarding the entire rewrite.
        //     Strictly preserves multi-paragraph (`\n`) boundaries, `userTouched` (`allowBackspaces
        //     == false`), and pure early capitalization/comma drift.
        if exactBackspaces <= maxSingleParagraphPolishBackspaces,
           !alreadyTyped.contains("\n"),
           !finalText.contains("\n"),
           isSingleParagraphPolish(alreadyTyped: alreadyTyped, finalText: finalText)
        {
            return KeyUpPatch(
                backspaceCount: exactBackspaces,
                textToInsert: String(fChars[common...]),
                preservedEarlyParagraph: false
            )
        }

        // 2. Paragraph-preservation anchor: an early word/capitalization/comma changed in a long
        //    dictation (e.g. "hello world ... feature " -> "Hello world, ... feature tomorrow.").
        //    Align on the trailing words of `alreadyTyped` inside `finalText` so we NEVER delete
        //    the whole paragraph — only patch/append the tiny trailing suffix!
        if let anchored = computeAnchoredTailPatch(
            alreadyTyped: alreadyTyped,
            finalText: finalText,
            maxSafeBackspaces: effectiveCap
        ) {
            return anchored
        }

        // 3. Conservative fallback: if text was completely rewritten beyond the safe backspace cap,
        //    preserve the already-typed paragraph untouched rather than deleting it.
        return KeyUpPatch(backspaceCount: 0, textToInsert: "", preservedEarlyParagraph: true)
    }

    private static func isActiveSentenceSelfCorrection(retracted: String, replacement: String) -> Bool {
        guard !retracted.contains("\n"),
              replacement.count < retracted.count
        else { return false }

        let tokens = StablePrefixConsensus.tokenize(retracted).map(StablePrefixConsensus.normalizeToken)
        guard !tokens.isEmpty else { return false }
        if tokens.contains(where: { selfCorrectionSingleCues.contains($0) }) {
            return true
        }
        if tokens.count >= 2 {
            for i in 0..<(tokens.count - 1) {
                if selfCorrectionPhraseCues.contains(where: { $0.0 == tokens[i] && $0.1 == tokens[i + 1] }) {
                    return true
                }
            }
        }
        return false
    }

    private static let polishFillerSingleTokens: Set<String> = [
        "uh", "um", "uhh", "umm", "er", "erm", "ah", "hmm", "like",
    ]

    private static func stripPolishFillers(_ tokens: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(tokens.count)
        var i = 0
        while i < tokens.count {
            if i + 1 < tokens.count, tokens[i] == "you", tokens[i + 1] == "know" {
                i += 2
                continue
            }
            if polishFillerSingleTokens.contains(tokens[i]) {
                i += 1
                continue
            }
            result.append(tokens[i])
            i += 1
        }
        return result
    }

    private static func isSingleParagraphPolish(alreadyTyped: String, finalText: String) -> Bool {
        let aTrimmed = alreadyTyped.trimmingCharacters(in: .whitespacesAndNewlines)
        let fTrimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !aTrimmed.isEmpty, !fTrimmed.isEmpty else { return false }

        let lenRatio = Double(fTrimmed.count) / Double(aTrimmed.count)
        guard (0.55...1.45).contains(lenRatio) else { return false }

        let aNorm = wordSpans(in: alreadyTyped).map(\.normalized)
        let fNorm = wordSpans(in: finalText).map(\.normalized)
        guard !aNorm.isEmpty, !fNorm.isEmpty else { return false }

        // If every word of `alreadyTyped` (except possibly the single trailing word) already matches
        // the exact prefix of `finalText`, only early capitalization/comma drift occurred — let
        // `computeAnchoredTailPatch` preserve the early paragraph with zero/minimal backspaces.
        if aNorm.count <= fNorm.count, Array(fNorm.prefix(aNorm.count)) == aNorm {
            return false
        }
        if aNorm.count >= 2, aNorm.count - 1 <= fNorm.count,
           Array(fNorm.prefix(aNorm.count - 1)) == Array(aNorm.dropLast())
        {
            return false
        }

        let aContent = stripPolishFillers(aNorm)
        let fContent = stripPolishFillers(fNorm)
        guard !aContent.isEmpty, !fContent.isEmpty else { return false }

        var fCounts: [String: Int] = [:]
        for token in fContent { fCounts[token, default: 0] += 1 }
        var matched = 0
        for token in aContent {
            if let remaining = fCounts[token], remaining > 0 {
                matched += 1
                fCounts[token] = remaining - 1
            }
        }
        let overlap = Double(matched) / Double(min(aContent.count, fContent.count))
        return overlap >= 0.50
    }

    private static let tokenPunctuationSet = CharacterSet(charactersIn: ".,!?;:\"'()[]{}—–-…“”‘’`")

    private static func trailingPunctuation(of token: Substring) -> String {
        var idx = token.endIndex
        while idx > token.startIndex {
            let prev = token.index(before: idx)
            if token[prev].unicodeScalars.allSatisfy({ tokenPunctuationSet.contains($0) }) {
                idx = prev
            } else {
                break
            }
        }
        if idx == token.startIndex { return "" }
        return String(token[idx..<token.endIndex])
    }

    /// Computes a strictly append-only suffix (zero backspaces, zero duplicated pre-anchor text)
    /// when backspacing is forbidden (e.g. `userTouched == true`).
    ///
    /// 1. Exact prefix match (`finalText.hasPrefix(alreadyTyped)`) returns the remaining tail.
    /// 2. Otherwise anchors on the last 2–3 normalized words of `alreadyTyped` (or last 1 word if
    ///    `alreadyTyped` has only 1 word) inside `finalText` and returns strictly the untouched
    ///    suffix after that word match (handling leading spacing and trailing-punctuation-only tails).
    /// 3. If no clean anchor exists at the end of `alreadyTyped`, returns `""` (safe no-op).
    static func appendOnlyTail(alreadyTyped: String, finalText: String) -> String {
        if alreadyTyped == finalText || finalText.isEmpty {
            return ""
        }
        if alreadyTyped.isEmpty {
            return finalText
        }
        if finalText.hasPrefix(alreadyTyped) {
            return String(finalText.dropFirst(alreadyTyped.count))
        }

        let aSpans = wordSpans(in: alreadyTyped)
        let fSpans = wordSpans(in: finalText)
        guard !aSpans.isEmpty, !fSpans.isEmpty else { return "" }

        let maxAnchor = min(3, aSpans.count)
        let minAnchor = aSpans.count == 1 ? 1 : 2
        let expectedEnd = aSpans.count
        let aLastSpan = aSpans[aSpans.count - 1]
        let aTrailingPunct = trailingPunctuation(of: alreadyTyped[aLastSpan.startIndex..<aLastSpan.endIndex])
        let alreadyEndsWithSpace = alreadyTyped.last?.isWhitespace == true

        for anchorLen in stride(from: maxAnchor, through: minAnchor, by: -1) {
            guard fSpans.count >= anchorLen else { continue }
            let aStart = aSpans.count - anchorLen
            let needle = aSpans[aStart..<aSpans.count].map(\.normalized)
            if anchorLen == 1, weakSingleAnchorStopwords.contains(needle[0]) {
                // Only allow a single stopword anchor if it matches the very first word of `finalText`.
                guard fSpans[0].normalized == needle[0] else { continue }
            }

            let candidates = matchingAnchorStarts(needle: needle, in: fSpans, expectedEndIndex: expectedEnd)
            for fStart in candidates {
                if anchorLen == 1, weakSingleAnchorStopwords.contains(needle[0]), fStart != 0 {
                    continue
                }
                let fLastIdx = fStart + anchorLen - 1
                let fLastSpan = fSpans[fLastIdx]
                let fTrailingPunct = trailingPunctuation(of: finalText[fLastSpan.startIndex..<fLastSpan.endIndex])
                let missingPunct: String
                if fTrailingPunct.isEmpty {
                    missingPunct = ""
                } else if aTrailingPunct.isEmpty {
                    missingPunct = fTrailingPunct
                } else if fTrailingPunct.hasPrefix(aTrailingPunct) {
                    missingPunct = String(fTrailingPunct.dropFirst(aTrailingPunct.count))
                } else {
                    missingPunct = ""
                }

                let restAfterSpan = String(finalText[fLastSpan.endIndex...])
                let hasRemainingWords = !restAfterSpan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                let candidateTail: String
                if hasRemainingWords {
                    if alreadyEndsWithSpace {
                        candidateTail = String(restAfterSpan.drop(while: { $0 == " " }))
                    } else if restAfterSpan.first?.isWhitespace == true {
                        candidateTail = missingPunct + restAfterSpan
                    } else {
                        candidateTail = missingPunct + " " + restAfterSpan
                    }
                } else if !missingPunct.isEmpty {
                    candidateTail = missingPunct + restAfterSpan
                } else if alreadyEndsWithSpace {
                    candidateTail = ""
                } else {
                    candidateTail = restAfterSpan
                }

                let finalPreTokens = fSpans[0..<(fLastIdx + 1)].map(\.normalized)
                if wouldDuplicateTailSpan(
                    keptTyped: alreadyTyped,
                    insertedText: candidateTail,
                    finalPreAnchorTokens: finalPreTokens
                ) {
                    continue
                }
                return candidateTail
            }
        }
        return ""
    }

    /// Common stopwords that must NEVER serve as a standalone 1-token anchor (e.g. matching an
    /// earlier `"and"` before an already-typed clause and duplicating the entire clause).
    static let weakSingleAnchorStopwords: Set<String> = [
        "and", "the", "to", "a", "an", "of", "in", "on", "at", "for",
        "is", "it", "i", "that", "was", "with", "but", "or", "so", "as",
        "by", "not", "my", "you", "we", "they", "he", "she", "be", "do", "all",
    ]

    struct WordSpan {
        let normalized: String
        let startIndex: String.Index
        let endIndex: String.Index
    }

    static func wordSpans(in text: String) -> [WordSpan] {
        var spans: [WordSpan] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let raw = String(text[start..<idx])
            spans.append(WordSpan(
                normalized: StablePrefixConsensus.normalizeToken(raw),
                startIndex: start,
                endIndex: idx
            ))
        }
        return spans
    }

    /// Returns all starting indices in `fSpans` matching `needle`, ordered closest to
    /// `expectedEndIndex` (breaking ties in favor of the later occurrence).
    static func matchingAnchorStarts(
        needle: [String],
        in fSpans: [WordSpan],
        expectedEndIndex: Int
    ) -> [Int] {
        let k = needle.count
        guard k > 0, fSpans.count >= k else { return [] }
        var starts: [Int] = []
        for fStart in stride(from: fSpans.count - k, through: 0, by: -1) {
            var matched = true
            for i in 0..<k {
                if fSpans[fStart + i].normalized != needle[i] {
                    matched = false
                    break
                }
            }
            if matched {
                starts.append(fStart)
            }
        }
        return starts.sorted { lhs, rhs in
            let dL = abs((lhs + k) - expectedEndIndex)
            let dR = abs((rhs + k) - expectedEndIndex)
            if dL != dR { return dL < dR }
            return lhs > rhs
        }
    }

    /// Duplication guard: returns `true` if `insertedText` begins with a 2+ word span that is
    /// already present near the tail of `keptTyped` more times than it appeared before the anchor
    /// in `finalText` (meaning the anchor bound too early and would double an already-typed clause).
    static func wouldDuplicateTailSpan(
        keptTyped: String,
        insertedText: String,
        finalPreAnchorTokens: [String],
        tailWindow: Int = 12
    ) -> Bool {
        let insertTokens = wordSpans(in: insertedText).map(\.normalized)
        guard insertTokens.count >= 2 else { return false }
        let keptTokens = wordSpans(in: keptTyped).map(\.normalized)
        guard keptTokens.count >= 2 else { return false }

        let keptTail = Array(keptTokens.suffix(tailWindow))
        let finalPreTail = Array(finalPreAnchorTokens.suffix(tailWindow))
        let maxStart = min(3, insertTokens.count - 1)
        for i in 0..<maxStart {
            let a = insertTokens[i]
            let b = insertTokens[i + 1]
            let keptCount = countBigram(a, b, in: keptTail)
            guard keptCount > 0 else { continue }
            let finalPreCount = countBigram(a, b, in: finalPreTail)
            if keptCount > finalPreCount {
                return true
            }
        }
        return false
    }

    private static func countBigram(_ first: String, _ second: String, in tokens: [String]) -> Int {
        guard tokens.count >= 2 else { return 0 }
        var count = 0
        for i in 0..<(tokens.count - 1) {
            if tokens[i] == first && tokens[i + 1] == second {
                count += 1
            }
        }
        return count
    }

    private static func computeAnchoredTailPatch(
        alreadyTyped: String,
        finalText: String,
        maxSafeBackspaces: Int
    ) -> KeyUpPatch? {
        let aSpans = wordSpans(in: alreadyTyped)
        let fSpans = wordSpans(in: finalText)
        guard !aSpans.isEmpty, !fSpans.isEmpty else { return nil }

        let maxTrim = min(2, aSpans.count - 1)

        func evaluateMatch(anchorEndIdx: Int, fStart: Int, anchorLen: Int) -> KeyUpPatch? {
            let aLastSpan = aSpans[anchorEndIdx - 1]
            let fLastSpan = fSpans[fStart + anchorLen - 1]
            let finalPreTokens = fSpans[0..<(fStart + anchorLen)].map(\.normalized)

            // Diff from the anchor word's start so trailing punctuation changes on the anchor word
            // (e.g. `"mistakes"` -> `"mistakes."`) are preserved cleanly; fall back to `endIndex`
            // if a capitalization change on the anchor word itself exceeds `maxSafeBackspaces`.
            for useWordStart in [true, false] {
                let aCut = useWordStart ? aLastSpan.startIndex : aLastSpan.endIndex
                let fCut = useWordStart ? fLastSpan.startIndex : fLastSpan.endIndex
                let aTail = Array(alreadyTyped[aCut...])
                let fTail = Array(finalText[fCut...])

                let m = min(aTail.count, fTail.count)
                var c = 0
                while c < m, aTail[c] == fTail[c] {
                    c += 1
                }
                let backspaces = aTail.count - c
                guard backspaces <= maxSafeBackspaces else { continue }
                let inserted = String(fTail[c...])
                let keptTyped = String(alreadyTyped.dropLast(backspaces))
                guard !wouldDuplicateTailSpan(
                    keptTyped: keptTyped,
                    insertedText: inserted,
                    finalPreAnchorTokens: finalPreTokens
                ) else {
                    return nil
                }
                return KeyUpPatch(
                    backspaceCount: backspaces,
                    textToInsert: inserted,
                    preservedEarlyParagraph: true
                )
            }
            return nil
        }

        // Pass 1: Prefer multi-word anchors (>= 2 consecutive tokens) across trim = 0...2 BEFORE
        // ever falling back to a single-token anchor.
        for trim in 0...maxTrim {
            let anchorEndIdx = aSpans.count - trim
            let maxAnchorLen = min(4, anchorEndIdx)
            guard maxAnchorLen >= 2 else { continue }

            for anchorLen in stride(from: maxAnchorLen, through: 2, by: -1) {
                let aStart = anchorEndIdx - anchorLen
                let needle = aSpans[aStart..<anchorEndIdx].map(\.normalized)
                guard fSpans.count >= anchorLen else { continue }

                for fStart in matchingAnchorStarts(needle: needle, in: fSpans, expectedEndIndex: anchorEndIdx) {
                    if let patch = evaluateMatch(anchorEndIdx: anchorEndIdx, fStart: fStart, anchorLen: anchorLen) {
                        return patch
                    }
                }
            }
        }

        // Speech after a pause can revise several provisional words. Require
        // agreement from the start and keep the usual deletion and paragraph caps.
        if fSpans.count > aSpans.count {
            let shared = zip(aSpans, fSpans).prefix { $0.normalized == $1.normalized }.count
            if shared >= 4, shared < aSpans.count,
               !alreadyTyped[aSpans[shared - 1].endIndex...].contains("\n"),
               let patch = evaluateMatch(anchorEndIdx: shared, fStart: shared - 4, anchorLen: 4) {
                return patch
            }
        }

        // Pass 2: Single-token fallback — NEVER allow common stopwords (`and`, `the`, `to`, ...).
        for trim in 0...maxTrim {
            let anchorEndIdx = aSpans.count - trim
            guard anchorEndIdx >= 1 else { continue }
            let token = aSpans[anchorEndIdx - 1].normalized
            guard !weakSingleAnchorStopwords.contains(token) else { continue }

            for fStart in matchingAnchorStarts(needle: [token], in: fSpans, expectedEndIndex: anchorEndIdx) {
                if let patch = evaluateMatch(anchorEndIdx: anchorEndIdx, fStart: fStart, anchorLen: 1) {
                    return patch
                }
            }
        }

        return nil
    }
}

// MARK: - Live Typing Boundary Spacing

/// Pure boundary-spacing rules for Live Dictation so consecutive takes (e.g. `"actual typing."`
/// followed by `"Especially..."`) and post-punctuation continuations (`"behind,"` followed by
/// `"especially"`) never glue words together, while keeping `alreadyTypedText` and
/// `KeyUpSuffixDiff` aligned.
enum LiveTypingBoundarySpacing {
    /// Characters immediately before the caret that should NOT be followed by an auto-inserted space.
    private static let noSpaceAfterChars: Set<Character> = Set("([{\"“'‘/\\-–—@#$~`")
    /// Leading characters of a newly emitted token that attach directly without a preceding space.
    private static let noSpaceBeforeChars: Set<Character> = Set(".,;:!?)]}”’'\"")

    /// Returns `true` when inserting `nextText` directly after `beforeCaret` requires a single
    /// separating `" "` (matching `Formatter.fitIntoContext`'s leading-glue rule).
    static func needsLeadingSpace(beforeCaret: String?, nextText: String) -> Bool {
        guard let beforeCaret, let lastBefore = beforeCaret.last else { return false }
        if lastBefore.isWhitespace { return false }
        if noSpaceAfterChars.contains(lastBefore) { return false }
        guard let firstNext = nextText.first else { return false }
        if firstNext.isWhitespace || noSpaceBeforeChars.contains(firstNext) { return false }
        return true
    }

    /// Ensures `finalPasteText` preserves the leading `" "` when Live Dictation prepended one at
    /// take start (e.g. consecutive take after `"actual typing."`), even if `capturedInsertionContext`
    /// was unavailable or `config.format` was off, so `KeyUpSuffixDiff` never strips it or drifts.
    static func reconcileTargetText(finalPasteText: String, didInsertLeadingSpace: Bool) -> String {
        guard didInsertLeadingSpace, !finalPasteText.isEmpty else { return finalPasteText }
        if finalPasteText.first?.isWhitespace == true { return finalPasteText }
        return " " + finalPasteText
    }
}

// MARK: - Synthetic Unicode Keystroke Emitter (Zero Clipboard Touch)

/// Emits chunked multi-character Unicode strings and tight Backspace bursts directly via
/// `CGEventKeyboardSetUnicodeString`, tagged with `HotkeyMonitor.syntheticEventTag` so Yap's
/// hotkey monitor ignores its own keystrokes and the user's clipboard is NEVER modified.
enum SyntheticUnicodeTyper {
    /// Combine complete words from the same model update. Reserve both boundary
    /// spaces so a batch fits one event. Oversize words use the grapheme-safe splitter.
    static func takeBatch(from queue: inout [String]) -> String {
        guard let first = queue.first else { return "" }
        var batch = first
        var n = 1
        while n < queue.count, batch.utf16.count + queue[n].utf16.count + 3 <= maxUnicodeChunkUTF16Units {
            batch += " " + queue[n]
            n += 1
        }
        queue.removeFirst(n)
        return batch
    }

    /// Safe UTF-16 code unit limit per single `CGEvent.keyboardSetUnicodeString` call.
    /// macOS supports up to 20 units; 16 leaves clean headroom so surrogate pairs and multi-scalar
    /// grapheme clusters never split across chunk boundaries.
    static let maxUnicodeChunkUTF16Units = 16
    /// Minimal inter-chunk yield (ns) used ONLY between multi-chunk bursts so Chromium/Electron
    /// IPC input queues preserve strict ordering while single-chunk words post with `0` sleep.
    static let interChunkDelayNanoseconds: UInt64 = 350_000 // 350 µs
    /// Backspace count threshold at or below which backspaces post back-to-back with `0` sleep.
    static let instantBackspaceThreshold = 8
    /// Tight per-backspace pacing (ns) for larger deletion bursts (`> 8` backspaces).
    static let defaultBackspaceDelayNanoseconds: UInt64 = 300_000 // 300 µs
    /// Lower floor (ns) for very large deletion bursts so Chromium/Cocoa never drops keystrokes.
    static let minBackspaceDelayNanoseconds: UInt64 = 250_000     // 250 µs
    /// Target total backspace burst budget (ns) so 60–120 char self-corrections finish in `<= 30 ms`.
    static let maxBackspaceBurstBudgetNanoseconds: UInt64 = 30_000_000 // 30 ms
    /// Tiny ordering barrier (ns) after a backspace burst before replacement Unicode chunks arrive.
    static let postBackspaceBarrierNanoseconds: UInt64 = 2_000_000 // 2 ms

    /// Splits `text` into `CGEvent`-safe UTF-16 chunks (`<= maxUnits`, clamped to `2...20`) without
    /// ever splitting a UTF-16 surrogate pair or grapheme cluster (when it fits in `limit`).
    /// Newlines (`\n`, `\r`, `\r\n` → `[0x000A]`) and tabs (`\t` → `[0x0009]`) are isolated into
    /// standalone chunks so they are emitted via virtual keys `kVK_Return` (36) / `kVK_Tab` (48).
    static func utf16Chunks(
        for text: String,
        maxUnits: Int = maxUnicodeChunkUTF16Units
    ) -> [[UniChar]] {
        guard !text.isEmpty else { return [] }
        let limit = max(2, min(maxUnits, 20))
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        current.reserveCapacity(limit)

        func flushCurrent() {
            if !current.isEmpty {
                chunks.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }

        for ch in text {
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                flushCurrent()
                chunks.append([0x000A])
                continue
            }
            if ch == "\t" {
                flushCurrent()
                chunks.append([0x0009])
                continue
            }

            let charUnits = Array(String(ch).utf16)
            guard !charUnits.isEmpty else { continue }

            if charUnits.count <= limit {
                if current.count + charUnits.count > limit {
                    flushCurrent()
                }
                current.append(contentsOf: charUnits)
            } else {
                // Pathological grapheme cluster longer than `limit`: split on Unicode.Scalar
                // boundaries so a 2-unit UTF-16 surrogate pair is NEVER split across chunks.
                flushCurrent()
                for scalar in ch.unicodeScalars {
                    let scalarUnits = Array(scalar.utf16)
                    if current.count + scalarUnits.count > limit {
                        flushCurrent()
                    }
                    current.append(contentsOf: scalarUnits)
                }
            }
        }

        flushCurrent()
        return chunks
    }

    /// Per-backspace delay (ns) for instant deletion bursts: `0` for `<= 8` backspaces,
    /// `250–300 µs` for larger counts so even 60–120 char corrections finish in `<= 30 ms`.
    static func backspaceDelayNanoseconds(count: Int) -> UInt64 {
        guard count > instantBackspaceThreshold else { return 0 }
        let budgetPerStep = maxBackspaceBurstBudgetNanoseconds / UInt64(count)
        return max(minBackspaceDelayNanoseconds, min(defaultBackspaceDelayNanoseconds, budgetPerStep))
    }

    /// Inter-chunk delay (ns) for `chunkCount` chunks: `0` for single-chunk posts,
    /// `350 µs` only between consecutive chunks of multi-chunk bursts.
    static func interChunkDelayNanoseconds(chunkCount: Int) -> UInt64 {
        chunkCount > 1 ? interChunkDelayNanoseconds : 0
    }

    static func postChunk(_ chunk: [UniChar], source: CGEventSource? = nil) {
        guard !chunk.isEmpty else { return }
        let eventSource = source ?? CGEventSource(stateID: .hidSystemState)
        if chunk.count == 1 {
            if chunk[0] == 0x000A || chunk[0] == 0x000D {
                postVirtualKey(CGKeyCode(kVK_Return), source: eventSource)
                return
            }
            if chunk[0] == 0x0009 {
                postVirtualKey(CGKeyCode(kVK_Tab), source: eventSource)
                return
            }
        }
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: isDown) else {
                continue
            }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            event.post(tap: .cghidEventTap)
        }
    }

    /// Posts an entire string instantaneously using multi-character UTF-16 `CGEvent` chunks
    /// (`0` sleep for single-chunk words; `<= 350 µs` yield only between multi-chunk bursts).
    static func postString(_ text: String) async {
        let chunks = utf16Chunks(for: text)
        guard !chunks.isEmpty else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        let delay = interChunkDelayNanoseconds(chunkCount: chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            postChunk(chunk, source: source)
            if delay > 0, idx + 1 < chunks.count {
                try? await Task.sleep(nanoseconds: delay)
            }
        }
    }

    /// Posts `count` backspaces as an instant/ultra-fast burst (`0` sleep for `<= 8`,
    /// `250–300 µs` for larger counts).
    static func postBackspaces(count: Int) async {
        guard count > 0 else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        let delay = backspaceDelayNanoseconds(count: count)
        for idx in 0..<count {
            postBackspace(source: source)
            if delay > 0, idx + 1 < count {
                try? await Task.sleep(nanoseconds: delay)
            }
        }
    }

    static func postCharacter(_ ch: Character) {
        let source = CGEventSource(stateID: .hidSystemState)
        for chunk in utf16Chunks(for: String(ch)) {
            postChunk(chunk, source: source)
        }
    }

    static func postBackspace(source: CGEventSource? = nil) {
        let eventSource = source ?? CGEventSource(stateID: .hidSystemState)
        postVirtualKey(CGKeyCode(kVK_Delete), source: eventSource)
    }

    private static func postVirtualKey(_ keyCode: CGKeyCode, source: CGEventSource?) {
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
                continue
            }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            event.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - Live Dictation Typer Controller

/// Coordinates **"Type as you speak" (Content-Anchored, Focus-Safe Live Dictation)** across its
/// full focus-handoff lifecycle: `Listening → Live → Held → Draining → Detached / Parked → Landed`.
final class LiveDictationTyper: @unchecked Sendable {
    enum KeyUpOutcome: Equatable, Sendable {
        /// Inactive or stayed in `.listening` (unproven focus, 0 keys sent) — fall through to `Inserter`.
        case fallthroughToInserter
        /// Cleanly finalized live into the origin field (post-actions allowed ONLY if session never left `.live`).
        case liveFinalized(allowPostActions: Bool)
        /// Released hotkey while in `.held` — buffered tail parked for up to `60 s` (NO duplicate paste!).
        case parked(
            originAppName: String,
            originBundleID: String?,
            bufferedWordCount: Int,
            fullText: String,
            autoCopiedFullText: Bool
        )
        /// Session was `.detached` — copied smart payload (`Rest copied` or `Copied`), NEVER duplicate-pastes!
        case detachedCopied(payload: SmartClipboardPayload)
    }

    struct ParkedInfo: Equatable, Sendable {
        let originPID: pid_t
        let originAppName: String
        let originBundleID: String?
        let bufferedWordCount: Int
        let fullText: String
        let autoCopiedFullText: Bool
    }

    /// Target start-to-start interval. Inference time counts toward the interval.
    static let pollIntervalNs: UInt64 = 100_000_000
    /// Slowed ASR poll cadence while in `.held` (`1 Hz`).
    static let heldPollIntervalNs: UInt64 = 1_000_000_000
    /// Initial speech accumulation wait before the first incremental pass (one 250 ms audio window).
    static let initialPollDelayNs: UInt64 = 250_000_000
    /// Maximum duration a Parked tail waits for the user to return to the origin app/field.
    static let parkedTimeoutSeconds: TimeInterval = 60.0
    /// Return safety check retry schedule (150 ms initial wait, 3× total within 400 ms).
    static let returnCheckRetryDelaysNs: [UInt64] = [
        150_000_000, // +150 ms
        125_000_000, // +275 ms
        125_000_000, // +400 ms
    ]

    // Callbacks to App / HUD (invoked on MainActor).
    var onStateChange: (@MainActor (LiveTypingState, String?, String?) -> Void)?
    var onWordLanded: (@MainActor () -> Void)?
    var onPromotedToLive: (@MainActor () -> Void)?
    var onParkedLanded: (@MainActor () -> Void)?
    var onParkedExpiredOrCleared: (@MainActor () -> Void)?
    var onDetachedToast: (@MainActor (SmartClipboardPayload) -> Void)?

    private let locator = TypingCaretLocator()
    private var _overlay: TypingShimmerOverlay?

    private var sessionID: UInt64 = 0
    private var stateMachine = LiveTypingFocusStateMachine()
    private var focusProof: LiveTypingFocusProof = .unproven(reason: "idle")
    private var targetPID: pid_t?
    private var targetBundleID: String?
    private var targetAppName: String?
    private var targetElement: AXUIElement?
    private var shimmerEnabled = false
    private var shimmerTask: Task<Void, Never>?
    private var locatorSessionActive = false
    private var activeConfig: Config?

    private var consensus = StablePrefixConsensus(
        stabilityLag: 1,
        pauseFlushSilenceSeconds: StablePrefixConsensus.defaultPauseFlushSilenceSeconds
    )
    private var cadence = VoicePacedCadence()
    private var alreadyTypedText = ""
    /// Character offset in `alreadyTypedText` where previously pause-snapped sentences end (frozen).
    private var frozenTypedOffset = 0
    private var didPauseSnapCurrentPause = false
    private var firstWord = FirstWordGate()
    /// Silence after which the open sentence settles for good.
    private var settleSilenceClosure: (@Sendable () -> Double)?
    /// Bounded text immediately before the caret captured when entering `.live` so consecutive takes
    /// (e.g. `"actual typing."` → `"Especially..."`) auto-insert a separating `" "` before word 1.
    private var initialTextBeforeCaret: String?
    private var initialCaretLocation: Int?
    /// Tracks whether Live Dictation auto-inserted a leading `" "` before the first emitted word.
    private var didInsertLeadingSpace = false
    /// Set `true` only when pushing a mid-word remainder back to the queue after focus loss so
    /// boundary spacing never inserts a space inside a split word.
    private var nextQueuedWordIsContinuation = false

    private var pendingWordQueue: [String] = []
    private var heldBufferWords: [String] = []
    private var userTouched = false
    private var inputRevision: UInt64 = 0
    private var ignoreNextReturnClickUntil: TimeInterval = 0

    // Parked session state (post-key-up).
    private struct ParkedContext {
        let finalText: String
        let finalPasteText: String
        let tailPatch: KeyUpPatch
        let tailWords: [String]
        let autoCopiedFullText: Bool
        let previousClipboardSnapshot: Inserter.PasteboardSnapshot?
        let autoCopyChangeCount: Int?
    }
    private var parkedContext: ParkedContext?
    private var parkedTimeoutTask: Task<Void, Never>?

    // Async tasks & OS monitors.
    private var pollTask: Task<Void, Never>?
    private var typingTask: Task<Void, Never>?
    private var reProbeTask: Task<Void, Never>?
    private var returnCheckTask: Task<Void, Never>?
    private var fetchPartialClosure: (@Sendable () async -> String?)?
    private var trailingSilenceClosure: (@Sendable () -> Double)?

    private var axObserver: AXObserver?
    private var axObservedAppElement: AXUIElement?
    private var inputMonitorTap: CFMachPort?
    private var inputMonitorSource: CFRunLoopSource?

    deinit {
        teardownAXObserver()
        teardownInputMonitor()
    }

    var state: LiveTypingState { stateMachine.state }
    var everLeftLive: Bool { stateMachine.everLeftLive }
    var isSessionActive: Bool {
        switch stateMachine.state {
        case .live, .held, .draining, .detached:
            return true
        case .idle, .listening, .parked, .landed:
            return false
        }
    }
    var isListeningOrActive: Bool {
        switch stateMachine.state {
        case .listening, .live, .held, .draining, .detached:
            return true
        case .idle, .parked, .landed:
            return false
        }
    }
    var isParked: Bool {
        if case .parked = stateMachine.state { return true }
        return false
    }
    var didEmitText: Bool { !alreadyTypedText.isEmpty }
    var didLoseFocus: Bool { stateMachine.everLeftLive }
    var originPID: pid_t? { targetPID }

    @MainActor
    private func getOverlay() -> TypingShimmerOverlay {
        if let existing = _overlay { return existing }
        let created = TypingShimmerOverlay()
        _overlay = created
        return created
    }

    private func withOverlayIfCreated(_ body: @escaping @MainActor (TypingShimmerOverlay) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard let existing = self._overlay else { return }
                body(existing)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    guard let existing = self._overlay else { return }
                    body(existing)
                }
            }
        }
    }

    /// Begins a live dictation session on `keyDown`.
    ///
    /// - If focus has positive proof (`LiveTypingFocusProof.isProven`), enters `.live` immediately,
    ///   locks onto `originElement` (`AXObserver` + per-word `CFEqual`), and starts streaming.
    /// - If focus is unproven (`.unknown`, `AXWebArea`, Finder, `AXSecureTextField`, etc.), stays
    ///   safely in `.listening` (0 keys sent, caller keeps `preparedDelivery` for safe key-up ⌘V
    ///   probe / copy), wakes Chromium/Electron AX tree, and re-probes at `+150 ms` and `+400 ms`
    ///   so cold Electron inputs can promote cleanly into `.live` once proven.
    @MainActor
    func startSession(
        targetSnapshot: Inserter.FocusSnapshot?,
        config: Config,
        shimmer: Bool,
        trailingSilenceProvider: (@Sendable () -> Double)? = nil,
        settleSilenceProvider: (@Sendable () -> Double)? = nil,
        fetchPartialHypothesis: @escaping @Sendable () async -> String?
    ) {
        cancel()

        guard AXIsProcessTrusted(), config.paste != .clipboard, let snapshot = targetSnapshot else {
            return
        }

        // Proactively wake Chromium/Electron AX tree if not already awake.
        let pid = snapshot.pid
        if ScreenContext.isElectronOrChromium(pid: pid) || ScreenContext.isElectronOrChromium(bundleID: snapshot.bundleID) {
            ScreenContext.enableElectronAccessibility(pid: pid)
        }

        let proof = Inserter.liveTypingFocusProof(for: snapshot, config: config)

        sessionID &+= 1
        let activeSession = sessionID
        activeConfig = config
        targetPID = snapshot.pid
        targetBundleID = snapshot.bundleID
        targetAppName = NSRunningApplication(processIdentifier: snapshot.pid)?.localizedName ?? "App"
        targetElement = snapshot.element
        shimmerEnabled = shimmer
        focusProof = proof
        userTouched = false
        ignoreNextReturnClickUntil = 0
        frozenTypedOffset = 0
        didPauseSnapCurrentPause = false
        initialTextBeforeCaret = nil
        initialCaretLocation = nil
        didInsertLeadingSpace = false
        nextQueuedWordIsContinuation = false
        alreadyTypedText = ""
        pendingWordQueue.removeAll(keepingCapacity: true)
        heldBufferWords.removeAll(keepingCapacity: true)
        parkedContext = nil
        consensus.reset()
        cadence.reset()
        fetchPartialClosure = fetchPartialHypothesis
        trailingSilenceClosure = trailingSilenceProvider
        settleSilenceClosure = settleSilenceProvider
        firstWord = FirstWordGate()

        let initialState = stateMachine.begin(proof: proof)
        notifyStateChange()

        if initialState == .live {
            activateLiveLockAndPolling(session: activeSession)
        } else {
            // Stay safely in `.listening` (0 keys sent). Re-probe at +150 ms and +400 ms so cold
            // Chromium/Electron inputs whose AX tree just woke up can promote cleanly to `.live`.
            scheduleColdFocusReProbes(session: activeSession, originPID: snapshot.pid, bundleID: snapshot.bundleID, config: config)
        }
    }

    @MainActor
    private func scheduleColdFocusReProbes(
        session: UInt64,
        originPID: pid_t,
        bundleID: String?,
        config: Config
    ) {
        reProbeTask?.cancel()
        reProbeTask = Task { @MainActor [weak self] in
            let delaysNs: [UInt64] = [150_000_000, 250_000_000] // +150 ms, +400 ms
            for delayNs in delaysNs {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled,
                      let self,
                      self.sessionID == session,
                      self.stateMachine.state == .listening
                else { return }

                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == originPID else {
                    return
                }
                let freshElement = Inserter.captureFocusedElement(for: originPID)
                let freshSnapshot = Inserter.FocusSnapshot(pid: originPID, bundleID: bundleID, element: freshElement)
                let freshProof = Inserter.liveTypingFocusProof(for: freshSnapshot, config: config)
                if freshProof.isProven {
                    self.targetElement = freshElement
                    self.focusProof = freshProof
                    self.stateMachine.promoteFromListening(proof: freshProof)
                    self.notifyStateChange()
                    self.onPromotedToLive?()
                    Log.info("live typing: cold focus promoted to Live (\(bundleID ?? "unknown"))")
                    self.activateLiveLockAndPolling(session: session)
                    return
                }
            }
        }
    }

    @MainActor
    private func activateLiveLockAndPolling(session: UInt64) {
        guard let pid = targetPID else { return }

        if !focusProof.isOpaqueTerminal, let el = targetElement {
            let initial = ScreenContext.caretSnapshot(
                of: el,
                pid: pid,
                timeout: 0.05,
                maxBeforeChars: LiveDraftEdit.prefixLength
            )
            initialTextBeforeCaret = initial?.textBeforeCaret
            initialCaretLocation = initial?.selectionLocation
        } else {
            initialCaretLocation = nil
            initialTextBeforeCaret = nil
        }

        installAXObserver(for: pid)
        installInputMonitor()

        if shimmerEnabled {
            locatorSessionActive = true
            let locatorRef = locator
            let bundleID = targetBundleID
            let focusedEl = targetElement
            Task.detached(priority: .userInitiated) {
                locatorRef.beginSession(pid: pid, bundleID: bundleID, focusedElement: focusedEl)
            }
        }

        startPollLoop(session: session)
    }

    @MainActor
    private func startPollLoop(session: UInt64) {
        pollTask?.cancel()
        guard let fetchPartialHypothesis = fetchPartialClosure else { return }
        let trailingSilenceProvider = trailingSilenceClosure

        pollTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.initialPollDelayNs)
            while !Task.isCancelled {
                guard let self, self.sessionID == session else { break }
                let currentState = self.stateMachine.state

                switch currentState {
                case .live:
                    let started = DispatchTime.now().uptimeNanoseconds
                    if !self.verifyOriginFocusLocked() {
                        self.transitionToHeld(reason: "poll_focus_check")
                    } else if let hypothesis = await fetchPartialHypothesis(), !hypothesis.isEmpty {
                        guard !Task.isCancelled, self.sessionID == session else { break }
                        if self.stateMachine.state == .live {
                            if !self.verifyOriginFocusLocked() {
                                self.transitionToHeld(reason: "post_asr_focus_check")
                            } else {
                                await self.processLiveHypothesis(
                                    hypothesis,
                                    trailingSilence: trailingSilenceProvider?() ?? 0,
                                    session: session
                                )
                            }
                        } else if case .held = self.stateMachine.state {
                            self.bufferHeldHypothesis(
                                hypothesis,
                                trailingSilence: trailingSilenceProvider?() ?? 0
                            )
                        }
                    }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - started
                    if elapsed < Self.pollIntervalNs {
                        try? await Task.sleep(nanoseconds: Self.pollIntervalNs - elapsed)
                    }

                case .held:
                    // Slowed 1 Hz poll while held — buffers newly spoken words cleanly in memory.
                    if let hypothesis = await fetchPartialHypothesis(), !hypothesis.isEmpty {
                        guard !Task.isCancelled, self.sessionID == session else { break }
                        if case .held = self.stateMachine.state {
                            self.bufferHeldHypothesis(
                                hypothesis,
                                trailingSilence: trailingSilenceProvider?() ?? 0
                            )
                        }
                    }
                    try? await Task.sleep(nanoseconds: Self.heldPollIntervalNs)

                case .draining:
                    // Wait briefly for draining to complete before resuming live polling.
                    try? await Task.sleep(nanoseconds: 80_000_000)

                case .detached, .idle, .listening, .parked, .landed:
                    return
                }
            }
        }
    }

    @MainActor
    private func processLiveHypothesis(_ hypothesis: String, trailingSilence: Double, session: UInt64) async {
        guard firstWord.admit(hypothesis) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A standalone "send message" must not type its own trigger into the field.
        if !didEmitText, let config = activeConfig, config.voiceCommandsEnabled,
           VoiceCommandMatcher.isStandalonePrefix(hypothesis, rules: config.voiceCommands) { return }
        var update: ConsensusUpdate
        let previousConsensus = consensus
        if !focusProof.isOpaqueTerminal, !stateMachine.everLeftLive, !userTouched {
            update = consensus.preview(
                hypothesis: hypothesis, trailingSilenceSeconds: trailingSilence, now: now,
                canRevise: pendingWordQueue.isEmpty && typingTask == nil &&
                    alreadyTypedText.count > frozenTypedOffset,
                editableCharacters: alreadyTypedText.count - frozenTypedOffset)
        } else {
            update = consensus.ingestUpdate(
                hypothesis: hypothesis, trailingSilenceSeconds: trailingSilence,
                now: now, allowSingleWordReplace: !userTouched)
        }

        if update.appendWords.isEmpty, update.replaceLastWord == nil, !focusProof.isOpaqueTerminal,
           !userTouched, !stateMachine.everLeftLive, typingTask == nil, pendingWordQueue.isEmpty,
           let element = targetElement, let start = initialCaretLocation, let prefix = initialTextBeforeCaret {
            var recovered = previousConsensus
            if let next = recovered.recoverPreview(hypothesis, editable: alreadyTypedText.count - frozenTypedOffset),
               let field = LiveDraftEdit.Field.read(element),
               field.selection.location - start == alreadyTypedText.utf16.count,
               LiveDraftEdit.alreadyFinal(alreadyTypedText, in: field, start: start, prefix: prefix),
               verifyOriginFocusLocked(), sessionID == session, !userTouched {
                consensus = recovered
                update = next
                Log.info("live typing: resumed after revised preview (added=\(next.appendWords.count))")
            }
        }

        // Keep WhatsApp previews append-only. Reconcile all revisions once on
        // release, using what we actually emitted as the ownership check.
        let appendOnly = LiveDraftEdit.requiresVerifiedTail(targetBundleID)
        if let replacement = update.replaceLastWord, !userTouched, !appendOnly {
            if replacement.oldWord.contains(" ") {
                // A multi-word repair is never allowed to erase a frozen sentence or a user edit.
                let old = replacement.oldWord + " "
                guard alreadyTypedText.hasSuffix(old), old.count <= alreadyTypedText.count - frozenTypedOffset,
                      let pid = targetPID, let el = targetElement,
                      let caret = ScreenContext.caretSnapshot(of: el, pid: pid, timeout: 0.05, maxBeforeChars: 128),
                      caret.selectionLength == 0, caret.textBeforeCaret.hasSuffix(old) else {
                    consensus = previousConsensus
                    return
                }
            }
            guard await applySingleWordReplacement(replacement, session: session) else {
                if sessionID == session { consensus = previousConsensus }
                return
            }
            guard !Task.isCancelled, sessionID == session, stateMachine.state == .live else { return }
        }

        if !update.appendWords.isEmpty {
            didPauseSnapCurrentPause = false
            enqueueWords(update.appendWords, session: session)
        }

        // Pause Snap (`>= 0.45 s` trailing silence): once per open sentence, then freeze!
        let isPaused = trailingSilence >= (settleSilenceClosure?() ?? PauseSnapEngine.silenceThresholdSeconds)
        if !isPaused {
            didPauseSnapCurrentPause = false
        } else if !appendOnly, !didPauseSnapCurrentPause,
                  update.appendWords.isEmpty,
                  pendingWordQueue.isEmpty,
                  typingTask == nil,
                  !userTouched,
                  stateMachine.state == .live
        {
            didPauseSnapCurrentPause = true
            await runPauseSnapIfEligible(session: session)
        }
    }

    @MainActor
    private func bufferHeldHypothesis(_ hypothesis: String, trailingSilence: Double) {
        guard firstWord.admit(hypothesis) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let update = consensus.ingestUpdate(
            hypothesis: hypothesis,
            trailingSilenceSeconds: trailingSilence,
            now: now,
            allowSingleWordReplace: false
        )
        if !update.appendWords.isEmpty {
            heldBufferWords.append(contentsOf: update.appendWords)
            stateMachine.updateHeldBuffer(count: heldBufferWords.count)
            notifyStateChange()
        }
    }

    // MARK: - App Switch, Element Focus Change & Return Handling

    /// Called by `App` on `NSWorkspace.didActivateApplicationNotification`.
    @MainActor
    func handleAppSwitch(toPID newPID: pid_t) {
        guard let targetPID else { return }

        if newPID != targetPID {
            switch stateMachine.state {
            case .live, .draining:
                transitionToHeld(reason: "app_switched_to_\(newPID)")
            case .listening:
                // User switched away before focus was ever proven — stop cold re-probing.
                reProbeTask?.cancel()
                reProbeTask = nil
            default:
                break
            }
            return
        }

        // Returned to origin app!
        switch stateMachine.state {
        case .held, .parked:
            // Ignore the single activating click used to bring the origin window back to front.
            ignoreNextReturnClickUntil = ProcessInfo.processInfo.systemUptime + 0.30
            scheduleReturnSafetyCheck(session: sessionID)
        default:
            break
        }
    }

    /// Called by `App` on `NSWorkspace.didTerminateApplicationNotification`.
    @MainActor
    func handleAppTerminated(pid: pid_t) {
        guard let targetPID, targetPID == pid else { return }
        if isParked {
            Log.info("live typing: origin app quit while Parked; clearing parked tail")
            clearParkedState(notifyClear: true)
        } else if isListeningOrActive {
            transitionToHeld(reason: "origin_app_terminated")
        }
    }

    /// Activates the origin app when the user clicks the Parked HUD pill.
    @MainActor
    func activateParkedOriginApp() {
        guard isParked, let pid = targetPID else { return }
        ignoreNextReturnClickUntil = ProcessInfo.processInfo.systemUptime + 0.45
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    /// Copies the full text of a Parked take on user click (`"Copy all"`) and clears Parked state.
    @MainActor
    func copyAndDismissParked() -> String? {
        guard isParked, let ctx = parkedContext else { return nil }
        Inserter.copyPlainText(ctx.finalText, transient: false)
        clearParkedState(notifyClear: true)
        return ctx.finalText
    }

    @MainActor
    func dismissParked() {
        guard isParked else { return }
        clearParkedState(notifyClear: true)
    }

    @MainActor
    private func handleFocusedElementNotification() {
        guard let targetPID else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else { return }

        switch stateMachine.state {
        case .live, .draining:
            if !verifyOriginFocusLocked() {
                transitionToHeld(reason: "ax_focused_element_changed")
            }
        case .held, .parked:
            if verifyOriginFocusLocked() {
                scheduleReturnSafetyCheck(session: sessionID)
            }
        default:
            break
        }
    }

    @MainActor
    private func transitionToHeld(reason: String) {
        guard stateMachine.state == .live || isDrainingState else { return }
        returnCheckTask?.cancel()
        returnCheckTask = nil
        typingTask?.cancel()
        typingTask = nil

        // Preserve any queued words in memory so nothing is lost on focus loss!
        if !pendingWordQueue.isEmpty {
            heldBufferWords.append(contentsOf: pendingWordQueue)
            pendingWordQueue.removeAll(keepingCapacity: false)
        }

        stateMachine.focusLost(bufferedWords: heldBufferWords.count)
        withOverlayIfCreated { $0.endSession() }
        if locatorSessionActive {
            locatorSessionActive = false
            locator.endSession()
        }
        Log.info("live typing: Held (\(reason), holding \(heldBufferWords.count) buffered word(s))")
        notifyStateChange()
    }

    private var isDrainingState: Bool {
        if case .draining = stateMachine.state { return true }
        return false
    }

    /// Waits `150 ms` (retrying up to 3× within `400 ms`) and evaluates `ReturnSafetyCheck` before
    /// draining buffered words or detaching safely.
    @MainActor
    private func scheduleReturnSafetyCheck(session: UInt64) {
        returnCheckTask?.cancel()
        returnCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let wasParked = self.isParked
            var lastResult: ReturnSafetyResult = .unsafe(reason: "not_checked")

            for delayNs in Self.returnCheckRetryDelaysNs {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, self.sessionID == session else { return }
                guard let pid = self.targetPID,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                else {
                    // User switched away again before check completed — stay Held/Parked.
                    return
                }

                let result = self.evaluateLiveReturnSafety()
                lastResult = result
                if result.isSafe {
                    await self.beginDrainingAfterSafeReturn(session: session, wasParked: wasParked)
                    return
                }
            }

            // All retries within 400 ms failed — transition to Detached (NEVER type at moved caret!).
            guard !Task.isCancelled, self.sessionID == session else { return }
            guard let pid = self.targetPID,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            else { return }

            Log.info("live typing: Return Safety Check failed (\(lastResult)) → Detached")
            self.stateMachine.applyReturnCheck(lastResult, bufferedWords: 0)
            self.notifyStateChange()

            if wasParked, let ctx = self.parkedContext {
                let fieldText = self.readCurrentOriginFieldText()
                let payload = SmartDetachedClipboard.resolve(
                    alreadyTypedText: self.alreadyTypedText,
                    finalText: ctx.finalText,
                    originFieldText: fieldText
                )
                Inserter.copyPlainText(payload.text, transient: false)
                self.clearParkedState(notifyClear: false)
                self.onDetachedToast?(payload)
            }
        }
    }

    @MainActor
    private func evaluateLiveReturnSafety() -> ReturnSafetyResult {
        guard let pid = targetPID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        else {
            return .unsafe(reason: "not_frontmost")
        }

        if focusProof.isOpaqueTerminal {
            return ReturnSafetyCheck.evaluate(ReturnSafetyInput(
                isOpaqueTerminal: true,
                userTouched: userTouched,
                sameElement: true,
                selectionLength: nil,
                textBeforeCaret: nil,
                alreadyTypedText: alreadyTypedText
            ))
        }

        guard let originEl = targetElement else {
            return .unsafe(reason: "missing_origin_element")
        }
        guard let currentEl = Inserter.captureFocusedElement(for: pid, timeout: 0.12) else {
            return .unsafe(reason: "missing_current_element")
        }
        let sameEl = CFEqual(originEl, currentEl)
        guard sameEl else {
            return .unsafe(reason: "element_changed")
        }
        let caret = ScreenContext.caretSnapshot(of: currentEl, pid: pid, timeout: 0.12, maxBeforeChars: 128)
        return ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: false,
            userTouched: userTouched,
            sameElement: true,
            selectionLength: caret?.selectionLength,
            textBeforeCaret: caret?.textBeforeCaret,
            alreadyTypedText: alreadyTypedText
        ))
    }

    @MainActor
    private func beginDrainingAfterSafeReturn(session: UInt64, wasParked: Bool) async {
        if wasParked {
            guard let ctx = parkedContext else { return }
            let wordCount = max(1, ctx.tailWords.count)
            stateMachine.applyReturnCheck(.safe, bufferedWords: wordCount)
            notifyStateChange()

            let landed = await drainParkedPatch(ctx, session: session)
            guard sessionID == session else { return }
            if landed {
                // Restore previous clipboard if we auto-copied full text on key-up and nothing else wrote to it.
                if ctx.autoCopiedFullText,
                   let snap = ctx.previousClipboardSnapshot,
                   let expectedCount = ctx.autoCopyChangeCount,
                   NSPasteboard.general.changeCount == expectedCount
                {
                    snap.restore(to: NSPasteboard.general)
                }
                stateMachine.finishDraining(wasParked: true)
                notifyStateChange()
                clearParkedState(notifyClear: false, preserveLandedState: true)
                onParkedLanded?()
                Log.info("live typing: Parked tail landed cleanly in \(targetAppName ?? "origin app")")
            }
            return
        }

        // Mid-take return from `.held` -> snap `heldBufferWords` in via instant chunked Unicode bursts, then back to `.live`!
        let wordsToDrain = heldBufferWords
        stateMachine.applyReturnCheck(.safe, bufferedWords: wordsToDrain.count)
        notifyStateChange()

        let eventSource = CGEventSource(stateID: .hidSystemState)
        while !heldBufferWords.isEmpty {
            guard sessionID == session, isDrainingState else { return }
            guard verifyOriginFocusLocked() else {
                transitionToHeld(reason: "focus_lost_mid_drain")
                return
            }
            let word = heldBufferWords.removeFirst()
            let isContinuation = nextQueuedWordIsContinuation
            nextQueuedWordIsContinuation = false
            let needsLeadingSpace = !isContinuation && needsLeadingSpaceBefore(word)

            let combined = (needsLeadingSpace ? " " : "") + word + " "
            let combinedChunks = SyntheticUnicodeTyper.utf16Chunks(for: combined)

            if combinedChunks.count == 1 {
                if alreadyTypedText.isEmpty && needsLeadingSpace {
                    didInsertLeadingSpace = true
                }
                SyntheticUnicodeTyper.postChunk(combinedChunks[0], source: eventSource)
                alreadyTypedText.append(combined)
            } else {
                if needsLeadingSpace {
                    if alreadyTypedText.isEmpty { didInsertLeadingSpace = true }
                    SyntheticUnicodeTyper.postChunk(Array(" ".utf16), source: eventSource)
                    alreadyTypedText.append(" ")
                }
                let wordChunks = SyntheticUnicodeTyper.utf16Chunks(for: word)
                let chunkDelay = SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: wordChunks.count)
                for (idx, chunk) in wordChunks.enumerated() {
                    guard sessionID == session, isDrainingState else { return }
                    guard verifyOriginFocusLocked() else {
                        let remaining = wordChunks[idx...].map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
                        if !remaining.isEmpty {
                            heldBufferWords.insert(remaining, at: 0)
                            nextQueuedWordIsContinuation = idx > 0
                        }
                        transitionToHeld(reason: "focus_lost_mid_drain_char")
                        return
                    }
                    SyntheticUnicodeTyper.postChunk(chunk, source: eventSource)
                    alreadyTypedText.append(String(utf16CodeUnits: chunk, count: chunk.count))
                    if chunkDelay > 0, idx + 1 < wordChunks.count {
                        try? await Task.sleep(nanoseconds: chunkDelay)
                    }
                }
                guard sessionID == session, isDrainingState, verifyOriginFocusLocked() else {
                    transitionToHeld(reason: "focus_lost_mid_drain_space")
                    return
                }
                SyntheticUnicodeTyper.postChunk(Array(" ".utf16), source: eventSource)
                alreadyTypedText.append(" ")
            }

            onWordLanded?()
            stateMachine.updateDrainingBuffer(remaining: heldBufferWords.count)
            notifyStateChange()
            if !heldBufferWords.isEmpty {
                try? await Task.sleep(nanoseconds: SyntheticUnicodeTyper.interChunkDelayNanoseconds)
            }
        }

        guard sessionID == session, isDrainingState else { return }
        stateMachine.finishDraining(wasParked: false)
        notifyStateChange()
        Log.info("live typing: drained buffered words and resumed Live")
    }

    @MainActor
    private func drainParkedPatch(_ ctx: ParkedContext, session: UInt64) async -> Bool {
        var patch = ctx.tailPatch
        // Never skip backspaces while still typing replacement text: when userTouched is true,
        // recompute a strictly append-only tail so already-typed clauses can never duplicate.
        if userTouched, patch.backspaceCount > 0 {
            patch = KeyUpSuffixDiff.compute(
                alreadyTyped: alreadyTypedText,
                finalText: ctx.finalPasteText,
                allowBackspaces: false
            )
        }
        guard !patch.isNoOp else { return true }

        let eventSource = CGEventSource(stateID: .hidSystemState)
        if patch.backspaceCount > 0 {
            let bsDelay = SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: patch.backspaceCount)
            var interruptedByUserTouch = false
            for idx in 0..<patch.backspaceCount {
                let focusOK = (idx % 8 == 0) ? verifyOriginFocusLocked() : isOriginAppFrontmost()
                guard sessionID == session, isDrainingState, focusOK else {
                    stateMachine.focusLost(bufferedWords: ctx.tailWords.count)
                    stateMachine.handleKeyUp(remainingWords: ctx.tailWords.count)
                    notifyStateChange()
                    return false
                }
                if userTouched {
                    interruptedByUserTouch = true
                    break
                }
                SyntheticUnicodeTyper.postBackspace(source: eventSource)
                if !alreadyTypedText.isEmpty {
                    alreadyTypedText.removeLast()
                    frozenTypedOffset = min(frozenTypedOffset, alreadyTypedText.count)
                }
                if bsDelay > 0, idx + 1 < patch.backspaceCount {
                    try? await Task.sleep(nanoseconds: bsDelay)
                }
            }
            if interruptedByUserTouch {
                patch = KeyUpSuffixDiff.compute(
                    alreadyTyped: alreadyTypedText,
                    finalText: ctx.finalPasteText,
                    allowBackspaces: false
                )
                guard !patch.isNoOp else { return true }
            } else if !patch.textToInsert.isEmpty {
                try? await Task.sleep(nanoseconds: SyntheticUnicodeTyper.postBackspaceBarrierNanoseconds)
            }
        }

        let chunks = SyntheticUnicodeTyper.utf16Chunks(for: patch.textToInsert)
        let chunkDelay = SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: chunks.count)
        var wordsRemaining = ctx.tailWords.count

        for (idx, chunk) in chunks.enumerated() {
            guard sessionID == session, isDrainingState, verifyOriginFocusLocked() else {
                // Lost focus mid-parked-drain -> stay parked with remaining tail!
                let remainingPatch = KeyUpSuffixDiff.compute(
                    alreadyTyped: alreadyTypedText,
                    finalText: ctx.finalPasteText,
                    allowBackspaces: !userTouched
                )
                let remWords = StablePrefixConsensus.tokenize(remainingPatch.textToInsert)
                parkedContext = ParkedContext(
                    finalText: ctx.finalText,
                    finalPasteText: ctx.finalPasteText,
                    tailPatch: remainingPatch,
                    tailWords: remWords,
                    autoCopiedFullText: ctx.autoCopiedFullText,
                    previousClipboardSnapshot: ctx.previousClipboardSnapshot,
                    autoCopyChangeCount: ctx.autoCopyChangeCount
                )
                stateMachine.focusLost(bufferedWords: max(1, remWords.count))
                _ = stateMachine.handleKeyUp(remainingWords: max(1, remWords.count))
                notifyStateChange()
                return false
            }
            SyntheticUnicodeTyper.postChunk(chunk, source: eventSource)
            let chunkText = String(utf16CodeUnits: chunk, count: chunk.count)
            alreadyTypedText.append(chunkText)
            let spacesInChunk = chunkText.reduce(0) { $0 + ($1 == " " ? 1 : 0) }
            if spacesInChunk > 0 && wordsRemaining > 1 {
                wordsRemaining = max(1, wordsRemaining - spacesInChunk)
                stateMachine.updateDrainingBuffer(remaining: wordsRemaining)
                notifyStateChange()
            }
            if chunkDelay > 0, idx + 1 < chunks.count {
                try? await Task.sleep(nanoseconds: chunkDelay)
            }
        }
        return true
    }

    // MARK: - Key-Up Finalization & Cancellation

    /// Cancel queued previews at key-up. An in-flight decode may still finish,
    /// but its result must never be typed after release. Preserves `heldBufferWords` and
    /// `alreadyTypedText` for key-up finalization / Parking / Detached smart clipboard.
    @MainActor
    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        shimmerTask?.cancel()
        shimmerTask = nil
        reProbeTask?.cancel()
        reProbeTask = nil
    }

    @MainActor
    private func drainInFlightTyping() async {
        stopPolling()
        pendingWordQueue.removeAll(keepingCapacity: false)
        if let activeTyping = typingTask {
            await activeTyping.value
        }
        if let activeReturn = returnCheckTask {
            activeReturn.cancel()
            returnCheckTask = nil
        }
    }

    /// Reconciles `alreadyTypedText` with the final formatted text on key-up across all states:
    /// - `.listening` → `.fallthroughToInserter` (safe ⌘V probe / copy)
    /// - `.live` → minimal suffix diff (`KeyUpSuffixDiff`), post-actions allowed only if `!everLeftLive`
    /// - `.held` → transitions to `.parked` (up to `60 s`, optional auto-copy with clipboard restore)
    /// - `.detached` → copies smart payload (`Rest copied` vs `Copied`), NEVER falls through to duplicate paste!
    @MainActor
    func finalizeOnKeyUp(
        finalText: String,
        finalPasteText: String,
        autoCopyWhenNoField: Bool
    ) async -> KeyUpOutcome {
        let session = sessionID
        await drainInFlightTyping()
        guard session == sessionID, !Task.isCancelled else { return .liveFinalized(allowPostActions: false) }

        // If we thought we were in `.live` but focus slipped away before key-up finished transcribing,
        // move cleanly into `.held` instead of typing into the wrong window!
        if stateMachine.state == .live, !verifyOriginFocusLocked() {
            transitionToHeld(reason: "key_up_focus_lost")
        }

        let spacedFinalText = LiveTypingBoundarySpacing.reconcileTargetText(
            finalPasteText: finalPasteText,
            didInsertLeadingSpace: didInsertLeadingSpace
        )
        // Sentences that settled during a pause stay as they are on screen unless their words changed.
        let settled = userTouched || LiveDraftEdit.requiresVerifiedTail(targetBundleID) ? nil : SettledPrefix.reconcile(
            typed: alreadyTypedText, lockedCount: frozenTypedOffset, final: spacedFinalText)
        let effectiveFinalPasteText = settled ?? spacedFinalText

        let patch = KeyUpSuffixDiff.compute(
            alreadyTyped: alreadyTypedText,
            finalText: effectiveFinalPasteText,
            allowBackspaces: !userTouched
        )
        let remainingWordCount = StablePrefixConsensus.tokenize(patch.textToInsert).count
            + (patch.textToInsert.isEmpty ? 0 : (StablePrefixConsensus.tokenize(patch.textToInsert).isEmpty ? 1 : 0))

        let decision = stateMachine.handleKeyUp(remainingWords: remainingWordCount)
            .forComposer(bundleID: targetBundleID, typed: alreadyTypedText, userTouched: userTouched)

        switch decision {
        case .fallthroughToInserter:
            finishVisualsAndLocator(immediately: false)
            resetState()
            return .fallthroughToInserter

        case .finalizeLive(let allowPostActions):
            let before = alreadyTypedText
            let repair = userTouched && stateMachine.everLeftLive
                ? DraftRepair.uncertain
                : await reconcileDraft(patch, final: effectiveFinalPasteText, session: session)
            guard sessionID == session else { return .liveFinalized(allowPostActions: false) }
            if repair == .landed {
                alreadyTypedText = effectiveFinalPasteText
            } else if repair == .unavailable, !userTouched, !patch.isNoOp, !patch.containsActionKeys,
                      patch.backspaceCount <= KeyUpSuffixDiff.defaultMaxSafeBackspaces {
                await applyFinalPatch(patch, session: session)
            }
            guard sessionID == session else { return .liveFinalized(allowPostActions: false) }
            if repair == .uncertain || (repair == .unavailable &&
                patch.needsRecovery(before: before, after: alreadyTypedText, final: effectiveFinalPasteText)) {
                // Never auto-submit a partial draft or paste over an unverified field.
                let payload = SmartClipboardPayload(text: finalText, kind: .fullText,
                    toastTitle: "Full dictation copied", toastDetail: "Couldn’t verify the final edit. Paste only if needed.")
                Inserter.copyPlainText(payload.text, transient: false)
                Log.info("live typing: unverified final edit, copied full dictation (draft=\(before.count) final=\(effectiveFinalPasteText.count) touched=\(userTouched) repair=\(repair))")
                finishVisualsAndLocator(immediately: false)
                resetState()
                return .detachedCopied(payload: payload)
            }
            let safePostActions = allowPostActions && !userTouched
            finishVisualsAndLocator(immediately: false)
            resetState()
            return .liveFinalized(allowPostActions: safePostActions)

        case .park(let count):
            let appName = targetAppName ?? "App"
            let bundleID = targetBundleID
            let tailWords = StablePrefixConsensus.tokenize(patch.textToInsert)
            var prevSnapshot: Inserter.PasteboardSnapshot?
            var copyChangeCount: Int?
            if autoCopyWhenNoField {
                prevSnapshot = Inserter.capturePasteboardSnapshot()
                Inserter.copyPlainText(finalText, transient: false)
                copyChangeCount = NSPasteboard.general.changeCount
            }
            parkedContext = ParkedContext(
                finalText: finalText,
                finalPasteText: effectiveFinalPasteText,
                tailPatch: patch,
                tailWords: tailWords,
                autoCopiedFullText: autoCopyWhenNoField,
                previousClipboardSnapshot: prevSnapshot,
                autoCopyChangeCount: copyChangeCount
            )
            finishVisualsAndLocator(immediately: false)
            startParkedTimeout(session: sessionID)
            notifyStateChange()
            Log.info("live typing: Parked \(count) word(s) for \(appName) (autoCopy=\(autoCopyWhenNoField))")
            return .parked(
                originAppName: appName,
                originBundleID: bundleID,
                bufferedWordCount: count,
                fullText: finalText,
                autoCopiedFullText: autoCopyWhenNoField
            )

        case .detachedSmartCopy:
            let fieldText = readCurrentOriginFieldText()
            let payload = SmartDetachedClipboard.resolve(
                alreadyTypedText: alreadyTypedText,
                finalText: finalText,
                originFieldText: fieldText
            )
            Inserter.copyPlainText(payload.text, transient: false)
            finishVisualsAndLocator(immediately: false)
            resetState()
            Log.info("live typing: Detached smart copy (\(payload.kind)) → \(payload.toastTitle)")
            return .detachedCopied(payload: payload)
        }
    }

    /// Cancels an active or parked live typing session immediately (e.g. Escape key or new take).
    /// Already-typed prefix stays untouched in the field.
    func cancel() {
        let doCancel: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let wasParked = self.isParked
            self.sessionID &+= 1
            self.pollTask?.cancel()
            self.pollTask = nil
            self.typingTask?.cancel()
            self.typingTask = nil
            self.reProbeTask?.cancel()
            self.reProbeTask = nil
            self.returnCheckTask?.cancel()
            self.returnCheckTask = nil
            self.parkedTimeoutTask?.cancel()
            self.parkedTimeoutTask = nil
            self.finishVisualsAndLocator(immediately: true)
            self.resetState()
            if wasParked {
                self.onParkedExpiredOrCleared?()
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { doCancel() }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { doCancel() }
            }
        }
    }

    @MainActor
    private func startParkedTimeout(session: UInt64) {
        parkedTimeoutTask?.cancel()
        parkedTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.parkedTimeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.sessionID == session, self.isParked else { return }
            Log.info("live typing: Parked timeout (60 s) reached; clearing parked state")
            self.clearParkedState(notifyClear: true)
        }
    }

    @MainActor
    private func clearParkedState(notifyClear: Bool, preserveLandedState: Bool = false) {
        parkedTimeoutTask?.cancel()
        parkedTimeoutTask = nil
        returnCheckTask?.cancel()
        returnCheckTask = nil
        parkedContext = nil
        teardownAXObserver()
        teardownInputMonitor()
        if !preserveLandedState {
            resetState()
        } else {
            // Reset internal data after `.landed` while leaving `.landed` for HUD's 0.6s hide.
            let prevSession = sessionID
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 650_000_000)
                guard let self, self.sessionID == prevSession, self.stateMachine.state == .landed else { return }
                self.resetState()
            }
        }
        if notifyClear {
            onParkedExpiredOrCleared?()
        }
    }

    // MARK: - Word Queue, 1-Word Live Replace, Pause Snap & Instant Chunked Emission

    private func needsLeadingSpaceBefore(_ word: String) -> Bool {
        if alreadyTypedText.isEmpty {
            return LiveTypingBoundarySpacing.needsLeadingSpace(
                beforeCaret: initialTextBeforeCaret,
                nextText: word
            )
        }
        return LiveTypingBoundarySpacing.needsLeadingSpace(
            beforeCaret: alreadyTypedText,
            nextText: word
        )
    }

    @MainActor
    private func enqueueWords(_ words: [String], session: UInt64) {
        let addedChars = words.reduce(0) { $0 + $1.count + 1 }
        cadence.recordArrival(charCount: addedChars, now: ProcessInfo.processInfo.systemUptime)
        pendingWordQueue.append(contentsOf: words)
        guard typingTask == nil else { return }

        typingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionID == session {
                    self.typingTask = nil
                }
            }

            while !Task.isCancelled {
                guard self.sessionID == session, self.stateMachine.state == .live else { break }
                guard !self.pendingWordQueue.isEmpty else { break }

                let batch = SyntheticUnicodeTyper.takeBatch(from: &self.pendingWordQueue)
                await self.typeBatch(batch, session: session)
                if !self.pendingWordQueue.isEmpty { await Task.yield() }
            }
        }
    }

    @MainActor
    private func typeBatch(_ word: String, session: UInt64) async {
        guard !word.isEmpty else { return }
        guard verifyOriginFocusLocked() else {
            pendingWordQueue.insert(word, at: 0)
            transitionToHeld(reason: "pre_word_focus_check")
            return
        }

        let isContinuation = nextQueuedWordIsContinuation
        nextQueuedWordIsContinuation = false
        let needsLeadingSpace = !isContinuation && needsLeadingSpaceBefore(word)

        let eventSource = CGEventSource(stateID: .hidSystemState)
        let before = alreadyTypedText
        if shimmerEnabled, pendingWordQueue.isEmpty {
            // Snapshot only the in-process caret or cached screen frame. Remote AX
            // queries run after emission, off the typing path.
            locator.prepareWordAnchor(cachedOnly: true)
        }
        defer {
            if shimmerEnabled, pollTask != nil, sessionID == session, stateMachine.state == .live,
               pendingWordQueue.isEmpty, before != alreadyTypedText {
                scheduleShimmer(session: session, count: word.utf16.count)
            }
        }

        // Fast zero-emulation path: post word + boundary spacing as 1 atomic Unicode CGEvent chunk
        // whenever it fits within `maxUnicodeChunkUTF16Units` (16 UTF-16 units) — zero sleep!
        let combined = (needsLeadingSpace ? " " : "") + word + " "
        let combinedChunks = SyntheticUnicodeTyper.utf16Chunks(for: combined)

        if combinedChunks.count == 1 {
            if alreadyTypedText.isEmpty && needsLeadingSpace {
                didInsertLeadingSpace = true
            }
            SyntheticUnicodeTyper.postChunk(combinedChunks[0], source: eventSource)
            alreadyTypedText.append(combined)
            onWordLanded?()
            return
        }

        if needsLeadingSpace {
            if alreadyTypedText.isEmpty { didInsertLeadingSpace = true }
            SyntheticUnicodeTyper.postChunk(Array(" ".utf16), source: eventSource)
            alreadyTypedText.append(" ")
        }

        let wordChunks = SyntheticUnicodeTyper.utf16Chunks(for: word)
        let chunkDelay = SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: wordChunks.count)
        for (idx, chunk) in wordChunks.enumerated() {
            guard !Task.isCancelled, sessionID == session, stateMachine.state == .live else { return }
            if idx > 0, !verifyOriginFocusLocked() {
                let remaining = wordChunks[idx...].map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
                if !remaining.isEmpty {
                    pendingWordQueue.insert(remaining, at: 0)
                    nextQueuedWordIsContinuation = true
                }
                transitionToHeld(reason: "mid_word_focus_check")
                return
            }
            SyntheticUnicodeTyper.postChunk(chunk, source: eventSource)
            alreadyTypedText.append(String(utf16CodeUnits: chunk, count: chunk.count))
            if chunkDelay > 0, idx + 1 < wordChunks.count {
                try? await Task.sleep(nanoseconds: chunkDelay)
            }
        }

        guard !Task.isCancelled, sessionID == session, stateMachine.state == .live, verifyOriginFocusLocked() else {
            if sessionID == session, stateMachine.state == .live { transitionToHeld(reason: "pre_space_focus_check") }
            return
        }
        SyntheticUnicodeTyper.postChunk(Array(" ".utf16), source: eventSource)
        alreadyTypedText.append(" ")
        onWordLanded?()
    }

    /// The optional decoration follows output and never holds up a word or key-up.
    @MainActor
    private func scheduleShimmer(session: UInt64, count: Int) {
        let locator = self.locator
        let expected = alreadyTypedText
        shimmerTask?.cancel()
        shimmerTask = Task { @MainActor [weak self] in
            let measurement = await locator.resolveWordBounds(expectedCharCount: count, trailingSpace: true)
            guard !Task.isCancelled, let self, self.sessionID == session, self.pollTask != nil,
                  self.alreadyTypedText == expected, self.stateMachine.state == .live,
                  !measurement.scrolled, let rect = measurement.wordRectAppKit,
                  self.isOriginAppFrontmost() else { return }
            self.getOverlay().emitWordShimmer(rectAppKit: rect)
        }
    }

    /// Performs an instant single-word backspace-and-retype burst (e.g. `"US"` → `"UX"`).
    @MainActor
    private func applySingleWordReplacement(_ replacement: WordReplacement, session: UInt64) async -> Bool {
        guard !userTouched, stateMachine.state == .live else { return false }
        // If the old word is still sitting untyped at the tail of `pendingWordQueue`, swap in-place!
        if let lastQueued = pendingWordQueue.last,
           StablePrefixConsensus.normalizeToken(lastQueued) == StablePrefixConsensus.normalizeToken(replacement.oldWord)
        {
            pendingWordQueue[pendingWordQueue.count - 1] = replacement.newWord
            return true
        }
        guard pendingWordQueue.isEmpty, typingTask == nil, verifyOriginFocusLocked() else { return false }

        let oldWithSpace = replacement.oldWord + " "
        let hadTrailingSpace: Bool
        let deleteCount: Int
        if alreadyTypedText.hasSuffix(oldWithSpace) {
            hadTrailingSpace = true
            deleteCount = oldWithSpace.count
        } else if alreadyTypedText.hasSuffix(replacement.oldWord) {
            hadTrailingSpace = false
            deleteCount = replacement.oldWord.count
        } else {
            return false
        }

        guard deleteCount <= alreadyTypedText.count - frozenTypedOffset else { return false }
        let replacementStr = replacement.newWord + (hadTrailingSpace ? " " : "")
        let eventSource = CGEventSource(stateID: .hidSystemState)
        let bsDelay = SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: deleteCount)

        for idx in 0..<deleteCount {
            let focusOK = (idx % 8 == 0) ? verifyOriginFocusLocked() : isOriginAppFrontmost()
            guard !Task.isCancelled, sessionID == session, stateMachine.state == .live, !userTouched, focusOK else {
                return false
            }
            SyntheticUnicodeTyper.postBackspace(source: eventSource)
            if !alreadyTypedText.isEmpty {
                alreadyTypedText.removeLast()
                frozenTypedOffset = min(frozenTypedOffset, alreadyTypedText.count)
            }
            if bsDelay > 0, idx + 1 < deleteCount {
                try? await Task.sleep(nanoseconds: bsDelay)
            }
        }

        if !replacementStr.isEmpty {
            try? await Task.sleep(nanoseconds: SyntheticUnicodeTyper.postBackspaceBarrierNanoseconds)
        }

        let chunks = SyntheticUnicodeTyper.utf16Chunks(for: replacementStr)
        let chunkDelay = SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            guard !Task.isCancelled, sessionID == session, stateMachine.state == .live, !userTouched, verifyOriginFocusLocked() else {
                return false
            }
            SyntheticUnicodeTyper.postChunk(chunk, source: eventSource)
            alreadyTypedText.append(String(utf16CodeUnits: chunk, count: chunk.count))
            if chunkDelay > 0, idx + 1 < chunks.count {
                try? await Task.sleep(nanoseconds: chunkDelay)
            }
        }
        return true
    }

    /// Runs Pause Snap once per open sentence after `>= 0.45 s` silence, then freezes that sentence
    /// for the rest of the take so earlier sentences never flicker.
    @MainActor
    private func runPauseSnapIfEligible(session: UInt64) async {
        guard !userTouched, stateMachine.state == .live, pendingWordQueue.isEmpty, typingTask == nil else {
            return
        }
        let totalLen = alreadyTypedText.count
        guard totalLen > frozenTypedOffset else { return }

        let openStartIdx = alreadyTypedText.index(alreadyTypedText.startIndex, offsetBy: frozenTypedOffset)
        let openSpan = String(alreadyTypedText[openStartIdx...])

        guard let plan = PauseSnapEngine.computePlan(openSpan: openSpan, userTouched: userTouched) else {
            // Sentence is already clean — freeze it for the rest of the take!
            frozenTypedOffset = alreadyTypedText.count
            return
        }

        let eventSource = CGEventSource(stateID: .hidSystemState)
        let bsDelay = SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: plan.backspaceCount)

        for idx in 0..<plan.backspaceCount {
            let focusOK = (idx % 8 == 0) ? verifyOriginFocusLocked() : isOriginAppFrontmost()
            guard !Task.isCancelled, sessionID == session, stateMachine.state == .live, !userTouched, focusOK else {
                return
            }
            SyntheticUnicodeTyper.postBackspace(source: eventSource)
            if !alreadyTypedText.isEmpty {
                alreadyTypedText.removeLast()
                frozenTypedOffset = min(frozenTypedOffset, alreadyTypedText.count)
            }
            if bsDelay > 0, idx + 1 < plan.backspaceCount {
                try? await Task.sleep(nanoseconds: bsDelay)
            }
        }

        if !plan.replacementText.isEmpty {
            try? await Task.sleep(nanoseconds: SyntheticUnicodeTyper.postBackspaceBarrierNanoseconds)
        }

        let chunks = SyntheticUnicodeTyper.utf16Chunks(for: plan.replacementText)
        let chunkDelay = SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            guard !Task.isCancelled, sessionID == session, stateMachine.state == .live, !userTouched, verifyOriginFocusLocked() else {
                return
            }
            SyntheticUnicodeTyper.postChunk(chunk, source: eventSource)
            alreadyTypedText.append(String(utf16CodeUnits: chunk, count: chunk.count))
            if chunkDelay > 0, idx + 1 < chunks.count {
                try? await Task.sleep(nanoseconds: chunkDelay)
            }
        }

        consensus.syncAfterOpenSpanRepair(oldOpenSpan: openSpan, newOpenSpan: plan.repairedOpenSpan)
        frozenTypedOffset = alreadyTypedText.count
        Log.info("live typing: Pause Snap applied (\(plan.backspaceCount) bs, yapRepair=\(plan.usedYapRepair))")
    }

    private enum DraftRepair { case unavailable, landed, uncertain }

    /// A large edit must prove ownership at both ends. Once selection was attempted,
    /// a failed readback must never fall through to backspacing over that selection.
    @MainActor
    private func reconcileDraft(_ patch: KeyUpPatch, final: String, session: UInt64) async -> DraftRepair {
        let revision = inputRevision
        let strict = LiveDraftEdit.requiresVerifiedTail(targetBundleID)
        let unavailable = strict ? DraftRepair.uncertain : .unavailable
        guard strict || userTouched || patch.prefersVerifiedSelection(before: alreadyTypedText, final: final),
              !focusProof.isOpaqueTerminal, stateMachine.state == .live,
              let pid = targetPID, pid != getpid(), let element = targetElement,
              let start = initialCaretLocation, let prefix = initialTextBeforeCaret else { return unavailable }

        // A proven return can finish an exact edit. handleKeyUp still suppresses all post-actions
        // after any departure, including a temporary focus change in the same editor.
        let returned = stateMachine.everLeftLive
        func stillActive() -> Bool {
            !Task.isCancelled && sessionID == session && stateMachine.state == .live &&
                inputRevision == revision &&
                stateMachine.everLeftLive == returned && verifyOriginFocusLocked()
        }
        func failed(_ reason: String) -> DraftRepair {
            Log.info("live typing: final verification failed (\(reason))")
            return .uncertain
        }
        guard stillActive() else { return failed("focus") }
        var candidate: LiveDraftEdit?
        var observed: LiveDraftEdit.Field?
        for source in [LiveDraftEdit.Field.Source.value, .range] {
            guard let field = LiveDraftEdit.Field.read(element, source: source) else { continue }
            observed = field
            if strict && !field.caretAtEnd { return failed("caret before composer end") }
            if LiveDraftEdit.alreadyFinal(final, in: field, start: start, prefix: prefix) {
                guard stillActive() else { return failed("focus") }
                Log.info("live typing: final text already present (\(source))")
                return .landed
            }
            if let edit = LiveDraftEdit(field: field, start: start, prefix: prefix,
                                        typed: alreadyTypedText, final: final, allowCorrection: userTouched) {
                candidate = edit
                break
            }
        }
        guard let edit = candidate else {
            guard let observed else { return unavailable }
            if observed.selection.length != 0 { return failed("selection") }
            let delta = observed.selection.location - start - alreadyTypedText.utf16.count
            return failed(delta == 0 ? "content or prefix" : "caret delta=\(delta)")
        }
        func readBack() -> LiveDraftEdit.Field? {
            LiveDraftEdit.Field.read(element, source: edit.original.source)
        }
        guard LiveDraftEdit.Field.canSelect(in: element) else { return unavailable }
        guard stillActive(), LiveDraftEdit.Field.select(edit.range, in: element) else { return failed("select") }
        func verified() -> Bool {
            stillActive() && readBack().map(edit.selected) == true
        }
        if !verified() { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard verified() else { return failed("selection readback") }
        guard Inserter.pasteLiveSelection(final, pid: pid, verified: verified) else { return failed("paste") }
        // Retry only reads. Never send a second paste if the editor is slow.
        for delay: UInt64 in [12, 24, 48, 96, 140, 180] {
            try? await Task.sleep(nanoseconds: delay * 1_000_000)
            guard stillActive() else { return failed("focus after paste") }
            let other: LiveDraftEdit.Field.Source = edit.original.source == .value ? .range : .value
            for source in [edit.original.source, other] {
                if let result = LiveDraftEdit.Field.read(element, source: source), edit.landed(result) {
                    guard stillActive() else { return failed("focus after readback") }
                    Log.info("live typing: verified final draft replacement (\(source))")
                    return .landed
                }
            }
        }
        return failed("paste readback")
    }

    @MainActor
    private func applyFinalPatch(_ patch: KeyUpPatch, session: UInt64) async {
        func active() -> Bool {
            !userTouched && !Task.isCancelled && sessionID == session && (stateMachine.state == .live || isDrainingState)
        }
        guard active(), verifyOriginFocusLocked() else { return }
        guard !patch.isNoOp else { return }

        let eventSource = CGEventSource(stateID: .hidSystemState)
        if patch.backspaceCount > 0 {
            let bsDelay = SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: patch.backspaceCount)
            for idx in 0..<patch.backspaceCount {
                let focusOK = (idx % 8 == 0) ? verifyOriginFocusLocked() : isOriginAppFrontmost()
                guard active(), focusOK else { return }
                SyntheticUnicodeTyper.postBackspace(source: eventSource)
                if !alreadyTypedText.isEmpty {
                    alreadyTypedText.removeLast()
                }
                if bsDelay > 0, idx + 1 < patch.backspaceCount {
                    try? await Task.sleep(nanoseconds: bsDelay)
                }
            }
            if !patch.textToInsert.isEmpty {
                try? await Task.sleep(nanoseconds: SyntheticUnicodeTyper.postBackspaceBarrierNanoseconds)
            }
        }

        guard active(), !patch.textToInsert.isEmpty, verifyOriginFocusLocked() else { return }

        let chunks = SyntheticUnicodeTyper.utf16Chunks(for: patch.textToInsert)
        let chunkDelay = SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            guard active(), verifyOriginFocusLocked() else { return }
            SyntheticUnicodeTyper.postChunk(chunk, source: eventSource)
            alreadyTypedText.append(String(utf16CodeUnits: chunk, count: chunk.count))
            if chunkDelay > 0, idx + 1 < chunks.count {
                try? await Task.sleep(nanoseconds: chunkDelay)
            }
        }

    }

    // MARK: - Element-Level Focus Lock, AXObserver & Input Monitor

    /// Lightweight frontmost-PID check used between periodic full `CFEqual` checks inside tight
    /// backspace bursts so multi-character deletions stay instant without redundant AX IPC stalls.
    private func isOriginAppFrontmost() -> Bool {
        guard let targetPID else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
    }

    /// Verifies BOTH frontmost PID AND `CFEqual(currentFocusedElement, originElement)` for readable fields.
    private func verifyOriginFocusLocked() -> Bool {
        guard let targetPID else { return false }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
            return false
        }
        if focusProof.isOpaqueTerminal {
            return true
        }
        guard let originEl = targetElement else { return false }
        guard let currentEl = Inserter.captureFocusedElement(for: targetPID, timeout: 0.12) else {
            return false
        }
        return CFEqual(originEl, currentEl)
    }

    private func readCurrentOriginFieldText() -> String? {
        guard !focusProof.isOpaqueTerminal, let originEl = targetElement, let pid = targetPID else {
            return nil
        }
        return ScreenContext.readFieldText(of: originEl, pid: pid, timeout: 0.12)
    }

    private func installAXObserver(for pid: pid_t) {
        teardownAXObserver()
        guard AXIsProcessTrusted() else { return }

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let typer = Unmanaged<LiveDictationTyper>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async {
                typer.handleFocusedElementNotification()
            }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let observer = obs else { return }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let added = AXObserverAddNotification(
            observer,
            appElement,
            kAXFocusedUIElementChangedNotification as CFString,
            refcon
        )
        guard added == .success || added == .notificationAlreadyRegistered else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        axObserver = observer
        axObservedAppElement = appElement
    }

    private func teardownAXObserver() {
        if let observer = axObserver {
            if let appEl = axObservedAppElement {
                AXObserverRemoveNotification(observer, appEl, kAXFocusedUIElementChangedNotification as CFString)
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        axObservedAppElement = nil
    }

    private func installInputMonitor() {
        guard inputMonitorTap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let typer = Unmanaged<LiveDictationTyper>.fromOpaque(refcon).takeUnretainedValue()
            // The input tap is attached exclusively to CFRunLoopGetMain().
            MainActor.assumeIsolated { typer.handleObservedInputEvent(type: type, event: event) }
            return Unmanaged.passUnretained(event)
        }

        let created =
            CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .tailAppendEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            )
        guard let tap = created else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        inputMonitorTap = tap
        inputMonitorSource = source
    }

    private func teardownInputMonitor() {
        if let tap = inputMonitorTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = inputMonitorSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        inputMonitorTap = nil
        inputMonitorSource = nil
    }

    @MainActor
    private func handleObservedInputEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = inputMonitorTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard let targetPID else { return }
        let originFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID

        switch type {
        case .keyDown:
            let userData = event.getIntegerValueField(.eventSourceUserData)
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
                userData: userData,
                keyCode: keyCode,
                flags: event.flags,
                originAppIsFrontmost: originFrontmost
            ) {
                userTouched = true
                inputRevision &+= 1
                if keyCode == Int64(kVK_Return) || keyCode == Int64(kVK_ANSI_KeypadEnter) {
                    if parkedContext != nil {
                        cancel()
                    } else {
                        stateMachine.submitted()
                        notifyStateChange()
                    }
                }
            }
        case .leftMouseDown, .rightMouseDown:
            let now = ProcessInfo.processInfo.systemUptime
            let isReturnClick = now <= ignoreNextReturnClickUntil
            if isReturnClick {
                // Consume the single activating click on return; subsequent clicks DO mark userTouched.
                ignoreNextReturnClickUntil = 0
                return
            }
            let clickedInsideOrigin = originFrontmost && Self.isPointInAppWindow(event.location, pid: targetPID)
            if UserTouchClassifier.shouldMarkUserTouchedForMouseDown(
                originAppIsFrontmost: originFrontmost,
                isActivatingReturnClick: false,
                clickedInsideOriginApp: clickedInsideOrigin
            ) {
                userTouched = true
                inputRevision &+= 1
            }
        default:
            break
        }
    }

    /// Returns `true` when the topmost on-screen normal window at Quartz point `point` belongs to `pid`,
    /// so clicking a different app's window to switch away doesn't falsely mark `userTouched = true`.
    private static func isPointInAppWindow(_ point: CGPoint, pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return true
        }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.contains(point)
            else {
                continue
            }
            if let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t {
                return ownerPID == pid
            }
            return true
        }
        return false
    }

    @MainActor
    private func notifyStateChange() {
        onStateChange?(stateMachine.state, targetAppName, targetBundleID)
    }

    private func finishVisualsAndLocator(immediately: Bool) {
        if immediately {
            withOverlayIfCreated { $0.hideImmediately() }
        } else {
            withOverlayIfCreated { $0.endSession() }
        }
        if locatorSessionActive {
            locatorSessionActive = false
            locator.endSession()
        }
    }

    private func resetState() {
        teardownAXObserver()
        teardownInputMonitor()
        stateMachine.reset()
        focusProof = .unproven(reason: "idle")
        targetPID = nil
        targetBundleID = nil
        targetAppName = nil
        targetElement = nil
        activeConfig = nil
        shimmerEnabled = false
        shimmerTask?.cancel()
        shimmerTask = nil
        locatorSessionActive = false
        userTouched = false
        ignoreNextReturnClickUntil = 0
        alreadyTypedText = ""
        frozenTypedOffset = 0
        didPauseSnapCurrentPause = false
        initialTextBeforeCaret = nil
        initialCaretLocation = nil
        didInsertLeadingSpace = false
        nextQueuedWordIsContinuation = false
        pendingWordQueue.removeAll(keepingCapacity: false)
        heldBufferWords.removeAll(keepingCapacity: false)
        parkedContext = nil
        fetchPartialClosure = nil
        trailingSilenceClosure = nil
        consensus.reset()
        cadence.reset()
    }
}

/// Thread-safe watermark preventing redundant offline incremental ASR passes when no new speech
/// audio has accumulated since the previous poll tick.
actor LivePollWatermark {
    private var lastEndSeconds: Double = 0

    func shouldTranscribe(endSeconds: Double, minDelta: Double, speechEnd: Double? = nil) -> Bool {
        // Allow pause cleanup first. Keep a slow probe for quiet speech below the noise floor.
        // Derive the delay afresh so renewed speech bypasses the quiet interval immediately.
        let paused = speechEnd.map { $0 > 0 && lastEndSeconds >= $0 + 0.6 } ?? false
        guard endSeconds >= lastEndSeconds + (paused ? max(1, minDelta) : minDelta) else { return false }
        lastEndSeconds = endSeconds
        return true
    }
}
