import Foundation

/// Bounded, ephemeral terms extracted in RAM from the frontmost window via Accessibility during
/// active speech. Never stores raw screen text, never logs, and is never persisted to disk.
struct EphemeralScreenTerms: Sendable, Equatable {
    static let maxTerms = 100
    static let maxIdentifiers = 40
    static let maxFilePaths = 40

    var terms: [String] = []
    var identifiers: [String] = []
    var filePaths: [String] = []

    var isEmpty: Bool {
        terms.isEmpty && identifiers.isEmpty && filePaths.isEmpty
    }

    /// Extracts only structured terms, ticket/issue identifiers, and file paths from `texts` and
    /// discards raw screen content immediately.
    mutating func merge(texts: [String]) {
        guard !texts.isEmpty else { return }
        let newTerms = Vocabulary.terms(in: texts)
        let newIds = Vocabulary.identifiers(in: texts)
        let newPaths = Vocabulary.filePaths(in: texts)

        var termSeen = Set(terms.map { $0.lowercased() })
        for t in newTerms where terms.count < Self.maxTerms {
            if termSeen.insert(t.lowercased()).inserted {
                terms.append(t)
            }
        }
        var idSeen = Set(identifiers.map { $0.lowercased() })
        for id in newIds where identifiers.count < Self.maxIdentifiers {
            if idSeen.insert(id.lowercased()).inserted {
                identifiers.append(id)
            }
        }
        var pathSeen = Set(filePaths.map { $0.lowercased() })
        for p in newPaths where filePaths.count < Self.maxFilePaths {
            if pathSeen.insert(p.lowercased()).inserted {
                filePaths.append(p)
            }
        }
    }
}

/// Rate-limited, off-main-thread Accessibility term sampler used during active speech in Manual
/// Meetings and Always-On Ambient mode. Zero polling during silence; cleared on episode/session end.
final class MeetingScreenContextCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected = EphemeralScreenTerms()
    private var lastSampleAt: Date = .distantPast
    private var isSampling = false
    private let minIntervalSeconds: TimeInterval

    init(minIntervalSeconds: TimeInterval = 15.0) {
        self.minIntervalSeconds = minIntervalSeconds
    }

    /// Triggers an asynchronous, rate-limited AX read on a `.utility` background queue if enough
    /// time has passed since the last sample. Safe to call from any thread (including audio callbacks).
    func sampleIfDue() {
        let now = Date()
        lock.lock()
        let due = !isSampling && now.timeIntervalSince(lastSampleAt) >= minIntervalSeconds
        if due {
            isSampling = true
            lastSampleAt = now
        }
        lock.unlock()
        guard due else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let texts = ScreenContext.visibleText()
            guard let self else { return }
            self.lock.lock()
            if !texts.isEmpty {
                self.collected.merge(texts: texts)
            }
            self.isSampling = false
            self.lock.unlock()
        }
    }

    func snapshot() -> EphemeralScreenTerms {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }

    func drain() -> EphemeralScreenTerms {
        lock.lock()
        defer { lock.unlock() }
        let out = collected
        collected = EphemeralScreenTerms()
        lastSampleAt = .distantPast
        return out
    }

    func clear() {
        lock.lock()
        collected = EphemeralScreenTerms()
        lastSampleAt = .distantPast
        lock.unlock()
    }
}

/// All deterministic vocabulary signals available for fast (~0.1–1 ms) post-transcription spelling
/// cleanup in Meetings and Always-On Ambient mode.
struct MeetingVocabularyContext: Sendable {
    var userVocabulary: [String]
    var replacements: [String: String]
    var learnedRules: LearnedRules
    var enrolledSpeakerNames: [String]
    var ephemeralScreen: EphemeralScreenTerms?

    init(
        userVocabulary: [String] = [],
        replacements: [String: String] = [:],
        learnedRules: LearnedRules = .empty,
        enrolledSpeakerNames: [String] = [],
        ephemeralScreen: EphemeralScreenTerms? = nil
    ) {
        self.userVocabulary = userVocabulary
        self.replacements = replacements
        self.learnedRules = learnedRules
        self.enrolledSpeakerNames = enrolledSpeakerNames
        self.ephemeralScreen = ephemeralScreen
    }

    var isEmpty: Bool {
        userVocabulary.isEmpty
            && replacements.isEmpty
            && learnedRules.isEmpty
            && enrolledSpeakerNames.isEmpty
            && (ephemeralScreen?.isEmpty ?? true)
    }

    static func from(
        config: Config,
        learned: LearnedStore,
        enrolledSpeakers: [SpeakerVoiceprintStore.Entry],
        ephemeralScreen: EphemeralScreenTerms? = nil
    ) -> MeetingVocabularyContext {
        let names = enrolledSpeakers
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { Self.isEligibleSpeakerName($0) }
        return MeetingVocabularyContext(
            userVocabulary: config.vocabulary,
            replacements: config.replacements,
            learnedRules: LearnedRules(entries: learned.entries),
            enrolledSpeakerNames: names,
            ephemeralScreen: ephemeralScreen
        )
    }

    static func loadFromDisk(ephemeralScreen: EphemeralScreenTerms? = nil) -> MeetingVocabularyContext {
        let config = Config.load()
        let learned = LearnedStore.load()
        let speakers = SpeakerVoiceprintStore.load()
        return from(config: config, learned: learned, enrolledSpeakers: speakers, ephemeralScreen: ephemeralScreen)
    }

    /// Excludes generic/placeholder labels and short everyday words so speaker names never cause
    /// false-positive replacements in prose.
    static func isEligibleSpeakerName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }
        let lower = trimmed.lowercased()
        if lower == "you" || lower == "me" || lower == "host" || lower == "guest" || lower == "unknown" {
            return false
        }
        if lower.hasPrefix("speaker ") || lower.hasPrefix("speaker_") || lower.hasPrefix("person ") {
            return false
        }
        return true
    }
}

/// Ultra-fast (~0.1–1 ms), purely deterministic post-transcription spelling & term corrector for
/// Meetings and Always-On Ambient mode. Combines user vocabulary, learned edit corrections,
/// enrolled speaker names, configured replacements, and optional ephemeral AX screen terms.
enum MeetingVocabularyCorrector {
    private static let wordRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9]*(?:['’][A-Za-z]+)?"#)

    static func apply(to doc: inout MeetingTranscriptDocument, context: MeetingVocabularyContext) {
        guard !doc.segments.isEmpty, !context.isEmpty else { return }
        apply(to: &doc.segments, context: context)
    }

    static func apply(to segments: inout [MeetingSegment], context: MeetingVocabularyContext) {
        guard !segments.isEmpty, !context.isEmpty else { return }
        let prepared = PreparedContext(context)
        for i in segments.indices {
            let original = segments[i].text
            guard !original.isEmpty else { continue }
            let updated = correctText(original, prepared: prepared)
            if updated != original {
                segments[i].text = updated
                if !segments[i].words.isEmpty {
                    segments[i].words = reconcileWords(segments[i].words, updatedText: updated)
                }
            }
        }
    }

    static func correctText(_ text: String, context: MeetingVocabularyContext) -> String {
        guard !text.isEmpty, !context.isEmpty else { return text }
        return correctText(text, prepared: PreparedContext(context))
    }

    private struct PreparedContext {
        let alwaysTerms: [String]
        let alwaysSet: Set<String>
        let allSnapTerms: [String]
        let explicitNearMissTargets: [String]
        let filePaths: [String]
        let learnedRules: LearnedRules
        let screenVocab: ScreenVocabulary?
        let replacementRegexes: [(regex: NSRegularExpression, template: String)]

        init(_ ctx: MeetingVocabularyContext) {
            var always: [String] = []
            var seenLower: Set<String> = []
            func appendAlways(_ raw: String) {
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { return }
                if seenLower.insert(t.lowercased()).inserted {
                    always.append(t)
                }
            }

            var explicitTargets: [String] = []
            var explicitSeen: Set<String> = []
            func appendExplicit(_ raw: String) {
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard t.count >= 4 else { return }
                if explicitSeen.insert(t.lowercased()).inserted {
                    explicitTargets.append(t)
                }
            }

            for v in ctx.userVocabulary {
                appendAlways(v)
                appendExplicit(v)
            }
            for n in ctx.enrolledSpeakerNames where MeetingVocabularyContext.isEligibleSpeakerName(n) {
                appendAlways(n)
                // Also register individual first/last name tokens >= 4 chars (e.g. "Pooja" from "Pooja Sharma")
                // when they are not everyday English words.
                appendExplicit(n)
                for part in n.split(whereSeparator: \.isWhitespace).map(String.init)
                    where part.count >= 4 && !Vocabulary.isEveryday(part)
                {
                    appendAlways(part)
                    appendExplicit(part)
                }
            }
            for t in ctx.learnedRules.alwaysTerms {
                appendAlways(t)
            }

            self.alwaysTerms = always
            self.alwaysSet = Set(always)
            self.explicitNearMissTargets = explicitTargets

            let screenIds = ctx.ephemeralScreen?.identifiers ?? []
            let screenTerms = ctx.ephemeralScreen?.terms ?? []
            self.filePaths = ctx.ephemeralScreen?.filePaths ?? []

            var allSnap: [String] = []
            var allSnapSeen: Set<String> = []
            for t in screenIds + always + screenTerms {
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if allSnapSeen.insert(trimmed.lowercased()).inserted {
                    allSnap.append(trimmed)
                }
            }
            self.allSnapTerms = allSnap
            self.learnedRules = ctx.learnedRules

            // Build lightweight ScreenVocabulary so LearnedRules Class B rules get screen-presence boost
            // when a learned term is visible in the ephemeral AX snapshot.
            if let screen = ctx.ephemeralScreen, !screen.isEmpty {
                let synthTexts = [
                    (screen.terms + screen.identifiers + screen.filePaths).joined(separator: " ")
                ]
                self.screenVocab = ScreenVocabulary(texts: synthTexts, always: always, supportsInlineCode: false)
            } else {
                self.screenVocab = nil
            }

            let ordered = ctx.replacements
                .filter { !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { $0.key.count > $1.key.count }
            self.replacementRegexes = ordered.compactMap { phrase, replacement in
                let pattern = "\\b" + NSRegularExpression.escapedPattern(for: phrase) + "\\b"
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
                return (regex, NSRegularExpression.escapedTemplate(for: replacement))
            }
        }
    }

    private static func correctText(_ text: String, prepared: PreparedContext) -> String {
        var out = text

        // 1) Snap spoken file paths / code filenames seen on screen.
        if !prepared.filePaths.isEmpty {
            out = Vocabulary.snapPaths(out, to: prepared.filePaths)
        }

        // 2) Exact letter+digit snapping ("Fluid Audio" → "FluidAudio", "Re 727" → "RE-727").
        if !prepared.allSnapTerms.isEmpty {
            out = Vocabulary.snap(out, to: prepared.allSnapTerms, always: prepared.alwaysSet)
        }

        // 3) Conservative phonetic/near-miss snapping for explicit user vocabulary & enrolled
        //    speaker names ONLY (never alters everyday English words — those stay governed by
        //    LearnedRules' Class A/B context engine or explicit replacements).
        if !prepared.explicitNearMissTargets.isEmpty {
            out = snapExplicitNearMisses(out, targets: prepared.explicitNearMissTargets)
        }

        // 4) Learned corrections from the user's own past edits (`learned.json`).
        if !prepared.learnedRules.isEmpty {
            let outcome = prepared.learnedRules.apply(
                to: out, screen: prepared.screenVocab, bundleID: nil, acoustic: [:])
            out = outcome.text
        }

        // 5) Explicit user find-and-replace dictionary (`config.replacements`).
        if !prepared.replacementRegexes.isEmpty {
            for entry in prepared.replacementRegexes {
                out = entry.regex.stringByReplacingMatches(
                    in: out,
                    range: NSRange(out.startIndex..., in: out),
                    withTemplate: entry.template)
            }
        }

        return out
    }

    /// Snaps unusual/misspelled single-word tokens (e.g. `"Puja"` → `"Pooja"`, `"Kubernetis"` →
    /// `"Kubernetes"`, `"Superbase"` → `"Supabase"`) against explicit user vocabulary and enrolled
    /// speaker names. Never modifies everyday English words or text inside emails/URLs.
    private static func snapExplicitNearMisses(_ text: String, targets: [String]) -> String {
        let singleTargets = targets.filter { !$0.contains(where: \.isWhitespace) && $0.count >= 4 }
        guard !singleTargets.isEmpty else { return text }

        let targetNorms: [(term: String, lower: String, norm: [UInt8])] = singleTargets.map { term in
            let lower = term.lowercased()
            let bytes = lower.utf8.filter { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) }
            return (term, lower, Array(bytes))
        }.filter { $0.norm.count >= 4 }
        guard !targetNorms.isEmpty else { return text }

        let matches = wordRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }

        var scratch = Vocabulary.DistanceScratch()
        var out = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            if Vocabulary.isInsideEmailOrURL(range, in: out) { continue }
            let surface = String(out[range])
            let (stem, possessive): (String, String)
            if surface.lowercased().hasSuffix("'s") || surface.lowercased().hasSuffix("’s") {
                stem = String(surface.dropLast(2))
                possessive = String(surface.suffix(2))
            } else {
                stem = surface
                possessive = ""
            }
            guard stem.count >= 3 else { continue }
            let stemLower = stem.lowercased()

            // Exact case-insensitive match to an explicit target with custom casing (e.g. "pooja" → "Pooja",
            // "fluidaudio" → "FluidAudio", "trpc" → "tRPC"): normalize casing when non-everyday or inner-capital.
            if let exact = targetNorms.first(where: { $0.lower == stemLower }) {
                let hasDistinctCasing = exact.term != stem
                let isSpecialCase = exact.term.dropFirst().contains(where: \.isUppercase)
                    || exact.term.allSatisfy({ $0.isUppercase || $0.isNumber })
                    || !Vocabulary.isEveryday(stem)
                if hasDistinctCasing && isSpecialCase {
                    out.replaceSubrange(range, with: exact.term + possessive)
                }
                continue
            }

            // Never touch everyday English words without explicit LearnedRules / replacements.
            guard !Vocabulary.isEveryday(stem) else { continue }

            let stemNorm = Array(stemLower.utf8.filter { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) })
            guard stemNorm.count >= 3 else { continue }

            var best: (term: String, score: Double)?
            for target in targetNorms {
                guard Vocabulary.looksLikeMishearing(stem, of: target.term, scratch: &scratch) else { continue }
                let sim = Vocabulary.similarity(stemNorm, target.norm, scratch: &scratch)
                if sim > (best?.score ?? 0) {
                    best = (target.term, sim)
                }
            }
            if let best {
                out.replaceSubrange(range, with: best.term + possessive)
            }
        }
        return out
    }

    // MARK: - Word Timestamp Reconciliation

    /// Updates `words` to reflect `updatedText` while keeping exact start/end timestamps on
    /// unchanged words, merging timestamps when multi-word spans collapse (e.g. `"Fluid"` +
    /// `"Audio"` → `"FluidAudio"`), and subdividing proportionally when 1 word expands into 2+.
    static func reconcileWords(_ words: [MeetingWord], updatedText: String) -> [MeetingWord] {
        guard !words.isEmpty else { return words }
        let newTokens = updatedText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !newTokens.isEmpty else { return [] }

        if newTokens.count == words.count {
            return zip(words, newTokens).map { w, tok in
                var copy = w
                copy.text = tok
                // One pair joined and another word split leaves the count and moves the words between.
                if normalizeTokenKey(tok) != normalizeTokenKey(w.text) { copy.isTimed = nil }
                return copy
            }
        }

        // LCS anchor alignment on lowercased stripped tokens (segments are short, typically < 60 words).
        let oldKeys = words.map { normalizeTokenKey($0.text) }
        let newKeys = newTokens.map { normalizeTokenKey($0) }
        let m = oldKeys.count
        let n = newKeys.count
        // Guard against pathological multi-thousand-word segments: fall back to uniform timing.
        if m * n > 25_000 {
            let t0 = words.first!.start
            let t1 = max(t0, words.last!.end)
            return distribute(tokens: newTokens, start: t0, end: t1, template: words[0])
        }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if oldKeys[i] == newKeys[j] && !oldKeys[i].isEmpty {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        var anchors: [(old: Int, new: Int)] = []
        var i = 0
        var j = 0
        while i < m && j < n {
            if oldKeys[i] == newKeys[j] && !oldKeys[i].isEmpty {
                anchors.append((i, j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        anchors.append((m, n))

        var result: [MeetingWord] = []
        result.reserveCapacity(n)
        var oldCursor = 0
        var newCursor = 0

        for anchor in anchors {
            let oldGap = oldCursor..<anchor.old
            let newGap = newCursor..<anchor.new
            if !newGap.isEmpty {
                let gapTokens = Array(newTokens[newGap])
                if !oldGap.isEmpty {
                    let first = words[oldGap.lowerBound]
                    let last = words[oldGap.upperBound - 1]
                    result.append(contentsOf: distribute(
                        tokens: gapTokens,
                        start: first.start,
                        end: max(first.start, last.end),
                        template: first))
                } else {
                    // Pure insertion: anchor at boundary timestamp.
                    let template = words[min(oldCursor, m - 1)]
                    let boundary = oldCursor > 0 ? words[oldCursor - 1].end : template.start
                    result.append(contentsOf: distribute(
                        tokens: gapTokens,
                        start: boundary,
                        end: boundary,
                        template: template))
                }
            }
            if anchor.old < m && anchor.new < n {
                var kept = words[anchor.old]
                kept.text = newTokens[anchor.new]
                result.append(kept)
            }
            oldCursor = anchor.old + 1
            newCursor = anchor.new + 1
        }
        return result
    }

    private static func distribute(
        tokens: [String],
        start: Double,
        end: Double,
        template: MeetingWord
    ) -> [MeetingWord] {
        guard !tokens.isEmpty else { return [] }
        if tokens.count == 1 {
            return [MeetingWord(
                text: tokens[0],
                start: start,
                end: max(start, end),
                confidence: template.confidence,
                speakerId: template.speakerId,
                channel: template.channel,
                isOverlap: template.isOverlap,
                language: template.language,
                overlapWith: template.overlapWith
            )]
        }
        let span = max(0, end - start)
        let weights = tokens.map { Double(max(1, $0.count)) }
        let totalWeight = weights.reduce(0, +)
        var cursor = start
        var out: [MeetingWord] = []
        out.reserveCapacity(tokens.count)
        for (idx, tok) in tokens.enumerated() {
            let next: Double = (idx == tokens.count - 1)
                ? max(cursor, end)
                : (cursor + span * (weights[idx] / totalWeight))
            out.append(MeetingWord(
                text: tok,
                start: cursor,
                end: max(cursor, next),
                confidence: template.confidence,
                speakerId: template.speakerId,
                channel: template.channel,
                isOverlap: template.isOverlap,
                language: template.language,
                overlapWith: template.overlapWith
            ))
            cursor = next
        }
        return out
    }

    private static func normalizeTokenKey(_ token: String) -> String {
        token.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }
}
