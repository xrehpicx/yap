import Foundation

/// Two-stage local detector that suggests marking an open loop as **Done** when a later ambient
/// conversation or meeting explicitly confirms it was resolved.
///
/// - **Stage 1 (zero-cost pure Swift, `< 1 ms`)**: checks each open loop against newer finalized
///   turns for BOTH topic/speaker overlap and a non-negated completion cue within a 2-turn window.
///   Unrelated chatter incurs 0 LLM calls.
/// - **Stage 2 (local MLX confirmation via `SpeechRewriter`)**: only called for Stage 1 candidates;
///   requires strict JSON `{done: true, confidence >= 0.75}` and fails closed if the local LLM is
///   unavailable.
actor OpenLoopCompletionDetector {
    static let shared = OpenLoopCompletionDetector()

    /// Minimum local LLM confidence required before auto-suggesting an open loop as done.
    static let minimumConfidence: Double = 0.75

    /// A Stage 1 match ready for Stage 2 local LLM verification.
    struct Candidate: Equatable, Sendable {
        let loop: AmbientOpenLoop
        let sessionId: String
        let sessionTitle: String
        let timestampSeconds: Double
        let resolvedAt: Date
        let excerptTurns: [String]
        let matchedText: String

        /// Stable fingerprint for deduplicating repeated checks of the same turn across slice commits.
        var signature: String {
            "\(sessionId)::\(Int(timestampSeconds.rounded()))::\(matchedText.lowercased())"
        }
    }

    typealias Confirm = @Sendable (_ candidate: Candidate) async -> SpeechRewriter.OpenLoopCompletionVerdict?

    private let url: URL
    private let isEngineAvailable: @Sendable () async -> Bool
    private let confirmCandidate: Confirm
    private var inFlight: Set<String> = []
    /// Remembers the last evaluated candidate signature per loop so unchanged slice re-commits
    /// don't repeatedly re-query the LLM after a `done: false` verdict.
    private var checkedSignatures: [String: String] = [:]

    init(
        url: URL = AmbientOpenLoopStore.defaultURL,
        isEngineAvailable: @escaping @Sendable () async -> Bool = OpenLoopCompletionDetector.isLocalModelReadyOrCached,
        confirm: @escaping Confirm = OpenLoopCompletionDetector.confirmWithModel
    ) {
        self.url = url
        self.isEngineAvailable = isEngineAvailable
        self.confirmCandidate = confirm
    }

    @Sendable static func isLocalModelReadyOrCached() async -> Bool {
        if await SpeechRewriter.shared.isRunning { return true }
        return SpeechRewriter.isModelCachedOnDisk
    }

    @Sendable static func confirmWithModel(_ candidate: Candidate) async -> SpeechRewriter.OpenLoopCompletionVerdict? {
        await SpeechRewriter.shared.confirmOpenLoopCompletion(
            loopText: candidate.loop.text,
            withSpeaker: candidate.loop.withSpeaker,
            sessionTitle: candidate.sessionTitle,
            excerptTurns: candidate.excerptTurns,
            allowStartingEngine: true
        )
    }

    // MARK: - Public Async Entry Points

    /// Non-blocking background check after a slice commit or meeting finalization.
    /// Invokes `onUpdate` on `@MainActor` only when at least one loop was marked suggested-done.
    nonisolated func enqueue(
        document: MeetingTranscriptDocument,
        openLoops: [AmbientOpenLoop],
        onUpdate: @escaping @MainActor @Sendable (_ allLoops: [AmbientOpenLoop], _ newlySuggested: [AmbientOpenLoop]) -> Void
    ) {
        let eligible = openLoops.filter { !$0.completed && !($0.rejectedDoneSessionIds ?? []).contains(document.id) }
        guard !eligible.isEmpty else { return }
        // Fast Stage 1 pre-filter runs synchronously or in a lightweight detached task; keep
        // main thread completely untouched by doing even Stage 1 off-main.
        Task.detached(priority: .utility) { [self] in
            if let result = await self.detect(document: document, openLoops: eligible) {
                await MainActor.run {
                    onUpdate(result.allLoops, result.newlySuggested)
                }
            }
        }
    }

    /// Runs Stage 1 + Stage 2 against `document` and persists confirmed auto-done suggestions.
    /// Returns `nil` when nothing was confirmed (no Stage 1 candidates, engine unavailable, or low confidence).
    func detect(
        document: MeetingTranscriptDocument,
        openLoops: [AmbientOpenLoop],
        now: Date = Date()
    ) async -> (allLoops: [AmbientOpenLoop], newlySuggested: [AmbientOpenLoop])? {
        let candidates = Self.findCandidates(openLoops: openLoops, in: document, now: now)
        guard !candidates.isEmpty else { return nil }

        var latestLoops: [AmbientOpenLoop]?
        var newlySuggested: [AmbientOpenLoop] = []

        for candidate in candidates {
            let loopId = candidate.loop.id
            guard !inFlight.contains(loopId) else { continue }
            if checkedSignatures[loopId] == candidate.signature { continue }
            // Fail closed when the local engine is unavailable.
            guard await isEngineAvailable() else { break }

            inFlight.insert(loopId)
            defer { inFlight.remove(loopId) }

            let verdict = await confirmCandidate(candidate)
            if verdict != nil {
                // Record signature only when the model actually returned a valid verdict;
                // transient timeouts / unavailability stay retryable on later commits.
                checkedSignatures[loopId] = candidate.signature
            }
            guard let verdict,
                  verdict.done,
                  verdict.confidence >= Self.minimumConfidence
            else { continue }

            let quote = verdict.evidence
                ?? AmbientOpenLoopStore.excerpt(candidate.matchedText, limit: 80)
            if let updated = AmbientOpenLoopStore.markSuggestedDone(
                id: loopId,
                sessionId: candidate.sessionId,
                timestampSeconds: candidate.timestampSeconds,
                quote: quote,
                at: candidate.resolvedAt,
                in: url
            ) {
                Log.info("open loops: auto-suggested done for loop \(loopId) (conf \(String(format: "%.2f", verdict.confidence)))")
                latestLoops = updated
                if let confirmedLoop = updated.first(where: { $0.id == loopId }) {
                    newlySuggested.append(confirmedLoop)
                }
            }
        }

        guard let latestLoops, !newlySuggested.isEmpty else { return nil }
        return (latestLoops, newlySuggested)
    }

    // MARK: - Stage 1: Fast Zero-Cost Pre-Filter

    struct TopicProfile: Equatable, Sendable {
        let distinctive: Set<String>
        let short: Set<String>
        let speakerTokens: Set<String>

        var isEmpty: Bool {
            distinctive.isEmpty && short.isEmpty && speakerTokens.isEmpty
        }
    }

    /// Scans finalized turns in `doc` and returns at most one (the latest) Stage 1 candidate per
    /// eligible open loop. Pure Swift, zero LLM calls.
    static func findCandidates(
        openLoops: [AmbientOpenLoop],
        in doc: MeetingTranscriptDocument,
        now: Date = Date()
    ) -> [Candidate] {
        let turns = AmbientOpenLoopStore.contextTurns(in: doc)
        guard !turns.isEmpty else { return [] }

        let iso = ISO8601DateFormatter()
        let docStart = iso.date(from: doc.createdAt)
        let cleanTitle = AmbientOpenLoop.isGenericTitle(doc.title) ? "" : doc.title.trimmingCharacters(in: .whitespacesAndNewlines)

        // Precompute per-turn analysis once across all open loops so Stage 1 stays sub-millisecond.
        let analyzedTurns = turns.map(AnalyzedTurn.init)

        var candidates: [Candidate] = []
        for loop in openLoops {
            guard !loop.completed else { continue }
            if (loop.rejectedDoneSessionIds ?? []).contains(doc.id) { continue }

            let profile = topicProfile(for: loop)
            guard !profile.isEmpty else { continue }

            let loopSpokenDate = loop.spokenAt ?? loop.createdDate
            let isSameSession = (doc.id == loop.sessionId)

            var bestMatchIndex: Int?
            var bestWindowIndices: [Int] = []

            for idx in analyzedTurns.indices {
                let turn = analyzedTurns[idx]
                guard isTemporallyAfter(
                    turnStart: turn.turn.start,
                    isSameSession: isSameSession,
                    loopTimestampSeconds: loop.timestampSeconds,
                    docStart: docStart,
                    loopSpokenDate: loopSpokenDate
                ) else { continue }

                let prevIsEligible: Bool = {
                    guard idx > 0 else { return false }
                    return isTemporallyAfter(
                        turnStart: analyzedTurns[idx - 1].turn.start,
                        isSameSession: isSameSession,
                        loopTimestampSeconds: loop.timestampSeconds,
                        docStart: docStart,
                        loopSpokenDate: loopSpokenDate
                    )
                }()

                let currentTopic = matchesTopic(profile, in: turn)
                if currentTopic && turn.hasPositiveCue {
                    bestMatchIndex = idx
                    bestWindowIndices = [idx]
                    continue
                }

                if prevIsEligible {
                    let prev = analyzedTurns[idx - 1]
                    let prevTopic = matchesTopic(profile, in: prev)
                    // Pattern B: previous turn introduces topic/question, current turn confirms done.
                    if prevTopic && turn.hasPositiveCue && !turn.hasOnlyNegationOrPending {
                        bestMatchIndex = idx
                        bestWindowIndices = [idx - 1, idx]
                        continue
                    }
                    // Pattern C: previous turn confirms done, current turn clarifies topic (without negating it).
                    if prev.hasPositiveCue && currentTopic && !turn.hasNegationOrPending {
                        bestMatchIndex = idx
                        bestWindowIndices = [idx - 1, idx]
                        continue
                    }
                }
            }

            guard let matchIndex = bestMatchIndex else { continue }
            let primaryTurn = turns[matchIndex]
            let resolvedAt = docStart.map { $0.addingTimeInterval(max(0, primaryTurn.start)) } ?? now

            let contextStart = max(0, (bestWindowIndices.first ?? matchIndex) - 1)
            let contextEnd = min(turns.count - 1, matchIndex + 1)
            let excerptTurns = (contextStart...contextEnd).map { i -> String in
                let t = turns[i]
                return "\(t.speaker): \(t.text)"
            }

            candidates.append(Candidate(
                loop: loop,
                sessionId: doc.id,
                sessionTitle: cleanTitle,
                timestampSeconds: primaryTurn.start,
                resolvedAt: resolvedAt,
                excerptTurns: excerptTurns,
                matchedText: primaryTurn.text
            ))
        }

        return candidates
    }

    private static func isTemporallyAfter(
        turnStart: Double,
        isSameSession: Bool,
        loopTimestampSeconds: Double,
        docStart: Date?,
        loopSpokenDate: Date?
    ) -> Bool {
        if isSameSession {
            // Strictly after the originating turn (guards against self-match and sub-2s slice echoes).
            return turnStart > loopTimestampSeconds + 2.0
        }
        if let docStart, let loopSpokenDate {
            let turnDate = docStart.addingTimeInterval(max(0, turnStart))
            return turnDate > loopSpokenDate
        }
        return true
    }

    // MARK: - Topic & Token Extraction

    /// Common task verbs, generic people words, and time-of-day words that shouldn't count on their
    /// own as a distinctive topic noun.
    private static let genericTopicStopwords: Set<String> = [
        "send", "share", "check", "email", "message", "ping", "text", "review", "update", "fix",
        "ship", "schedule", "book", "call", "follow", "look", "add", "push", "deploy", "create",
        "prepare", "write", "reply", "confirm", "order", "pay", "buy", "finish", "merge", "test",
        "clean", "reach", "remind", "talk", "speak", "tell", "ask", "give", "make", "take", "put",
        "set", "run", "work", "open", "close", "start", "stop", "keep", "find", "bring", "move",
        "guy", "guys", "person", "people", "someone", "somebody", "everyone", "anybody", "nobody",
        "today", "tomorrow", "yesterday", "morning", "afternoon", "evening", "tonight", "night",
        "lunch", "dinner", "breakfast", "monday", "tuesday", "wednesday", "thursday", "friday",
        "saturday", "sunday", "week", "weeks", "month", "months", "year", "before", "after",
        "still", "already", "sure", "okay", "good", "great", "nice", "fine", "ready", "done",
    ]

    static func topicProfile(for loop: AmbientOpenLoop) -> TopicProfile {
        var distinctive: Set<String> = []
        var short: Set<String> = []

        let sources = [loop.text, loop.originalText, loop.contextSummary].compactMap { $0 }
        for source in sources {
            for raw in AmbientOpenLoopStore.words(in: source) {
                let word = normalizeToken(raw)
                guard word.count >= 2 else { continue }
                guard !AmbientOpenLoopStore.fillerWords.contains(word),
                      !AmbientOpenLoopStore.vagueWords.contains(word),
                      !genericTopicStopwords.contains(word)
                else { continue }

                if word.count >= 4 || word.contains(where: \.isNumber) {
                    distinctive.insert(word)
                } else {
                    short.insert(word)
                }
            }
        }

        var speakerTokens: Set<String> = []
        if let speaker = loop.withSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines),
           !speaker.isEmpty,
           !VibeAnalytics.isUnlabeledSpeakerName(speaker)
        {
            for raw in AmbientOpenLoopStore.words(in: speaker) {
                let w = raw.lowercased()
                if w.count >= 3, !AmbientOpenLoopStore.vagueWords.contains(w) {
                    speakerTokens.insert(w)
                }
            }
        }

        return TopicProfile(distinctive: distinctive, short: short, speakerTokens: speakerTokens)
    }

    /// Lightweight singular/base normalization so plurals (`watches` -> `watch`, `invoices` -> `invoice`)
    /// match cleanly without over-stemming short tokens.
    static func normalizeToken(_ raw: String) -> String {
        let w = raw.lowercased()
        if w.count >= 6, w.hasSuffix("ies") {
            return String(w.dropLast(3)) + "y"
        }
        if w.count >= 5, w.hasSuffix("es"),
           w.hasSuffix("ches") || w.hasSuffix("shes") || w.hasSuffix("xes") || w.hasSuffix("zes")
        {
            return String(w.dropLast(2))
        }
        if w.count >= 5, w.hasSuffix("s"), !w.hasSuffix("ss"), !w.hasSuffix("us"), !w.hasSuffix("is") {
            return String(w.dropLast())
        }
        return w
    }

    private struct AnalyzedTurn {
        let turn: AmbientOpenLoopStore.ContextTurn
        let normalizedWords: Set<String>
        let rawWords: Set<String>
        let hasPositiveCue: Bool
        let hasNegationOrPending: Bool
        let hasOnlyNegationOrPending: Bool

        init(turn: AmbientOpenLoopStore.ContextTurn) {
            self.turn = turn
            let words = AmbientOpenLoopStore.words(in: turn.text)
            self.rawWords = Set(words)
            self.normalizedWords = Set(words.map(OpenLoopCompletionDetector.normalizeToken))
            let analysis = OpenLoopCompletionDetector.analyzeCues(in: turn.text)
            self.hasPositiveCue = analysis.hasPositiveCue
            self.hasNegationOrPending = analysis.hasNegationOrPending
            self.hasOnlyNegationOrPending = analysis.hasNegationOrPending && !analysis.hasPositiveCue
        }
    }

    private static func matchesTopic(_ profile: TopicProfile, in analyzed: AnalyzedTurn) -> Bool {
        if !profile.speakerTokens.isEmpty && !profile.speakerTokens.isDisjoint(with: analyzed.rawWords) {
            return true
        }
        if !profile.distinctive.isEmpty && !profile.distinctive.isDisjoint(with: analyzed.normalizedWords) {
            return true
        }
        let shortHits = profile.short.intersection(analyzed.normalizedWords).count
        if shortHits >= 2 { return true }
        if profile.distinctive.isEmpty && shortHits >= 1 { return true }
        return false
    }

    // MARK: - Resolution Cue & Negation Analysis

    struct CueAnalysis: Equatable {
        let hasPositiveCue: Bool
        let hasNegationOrPending: Bool
    }

    private static let completionCueRegex = try? NSRegularExpression(
        pattern: #"\b("#
            + #"done|finished|sorted|handled|taken\s+care\s+of|took\s+care(?:\s+of)?|already|"#
            + #"just\s+sent|just\s+checked|checked\s+with|checked\s+on|checked\s+the|talked\s+to|talked\s+with|"#
            + #"spoke\s+to|spoke\s+with|called|messaged|pinged|emailed|texted|replied|got\s+back|"#
            + #"confirmed|merged|shipped|fixed|booked|scheduled|ordered|paid|bought|resolved|"#
            + #"wrapped\s+up|all\s+set|good\s+to\s+go|all\s+done|sent|shared|pushed|deployed|"#
            + #"updated|reviewed|completed|settled|reached\s+out|wrote|written|prepared|tested|"#
            + #"cleaned\s+up|is\s+ready|it['’]s\s+ready|that['’]s\s+ready|crossed\s+off|checked\s+off"#
            + #")\b"#,
        options: [.caseInsensitive]
    )

    private static let negationOrPendingRegex = try? NSRegularExpression(
        pattern: #"\b("#
            + #"haven['’]t|have\s+not|hasn['’]t|has\s+not|hadn['’]t|had\s+not|"#
            + #"didn['’]t|did\s+not|don['’]t|do\s+not|doesn['’]t|does\s+not|"#
            + #"wasn['’]t|was\s+not|weren['’]t|were\s+not|isn['’]t|is\s+not|aren['’]t|are\s+not|"#
            + #"can['’]t|cannot|couldn['’]t|won['’]t|will\s+not|"#
            + #"not\s+(?:done|finished|sorted|handled|sent|fixed|merged|booked|ready|yet|checked|paid|resolved)|"#
            + #"never\s+(?:sent|called|checked|fixed|booked|paid|finished|talked|spoke|emailed|messaged|pinged)|"#
            + #"still\s+(?:need\s+to|have\s+to|gotta|haven['’]t|didn['’]t|not|pending|waiting|working\s+on)|"#
            + #"yet\s+to|forgot\s+to|remind\s+me\s+to|need\s+to|have\s+to|gotta|going\s+to|gonna|"#
            + #"i['’]ll|i\s+will|we['’]ll|we\s+will|let\s+me|should\s+still|supposed\s+to|plan\s+to|planning\s+to|about\s+to"#
            + #")\b"#,
        options: [.caseInsensitive]
    )

    /// Splits a turn into independent clauses on sentence boundaries or `, but ` / `, so ` so a
    /// contrast like `"I didn't reach him yesterday, but I talked to Bishal today and it's sorted"`
    /// still detects the positive resolution clause while `"I still haven't checked with Bishal"` is rejected.
    static func analyzeCues(in text: String) -> CueAnalysis {
        let clauses = splitClauses(text)
        var hasPositive = false
        var hasNegation = false

        for clause in clauses {
            let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Questions ("Did you check with Bishal?", "Is the watch ready?") are not confirmations.
            let isQuestion = trimmed.hasSuffix("?")
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            let clauseNegated = negationOrPendingRegex?.firstMatch(in: trimmed, range: range) != nil
            if clauseNegated { hasNegation = true }
            if !isQuestion, !clauseNegated,
               completionCueRegex?.firstMatch(in: trimmed, range: range) != nil
            {
                hasPositive = true
            }
        }
        return CueAnalysis(hasPositiveCue: hasPositive, hasNegationOrPending: hasNegation)
    }

    private static let contrastClauseRegex = try? NSRegularExpression(
        pattern: #",\s*(?:but|so|though|however)\b"#,
        options: [.caseInsensitive]
    )

    private static func splitClauses(_ text: String) -> [String] {
        // Keep trailing `?` attached to its clause so question detection works cleanly.
        var out: [String] = []
        var current = ""
        for ch in text {
            if ch == "." || ch == "!" || ch == ";" || ch == "\n" {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { out.append(trimmed) }
                current = ""
            } else if ch == "?" {
                current.append(ch)
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { out.append(trimmed) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { out.append(tail) }

        // Further split on contrast conjunctions `, but ` / `, so ` / `, though `.
        guard let contrastClauseRegex else { return out }
        var refined: [String] = []
        for piece in out {
            let ns = piece as NSString
            let matches = contrastClauseRegex.matches(in: piece, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else {
                refined.append(piece)
                continue
            }
            var start = 0
            for m in matches {
                if m.range.location > start {
                    refined.append(ns.substring(with: NSRange(location: start, length: m.range.location - start)))
                }
                start = m.range.location + m.range.length
            }
            if start < ns.length {
                refined.append(ns.substring(with: NSRange(location: start, length: ns.length - start)))
            }
        }
        return refined
    }
}
