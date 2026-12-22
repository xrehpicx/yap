import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// 5 / 10 / 15 minute Quick Catch-Up engine.
/// Filters Ambient + Meeting transcript turns within `[now - window, now]`,
/// deduplicates overlapping/repeated turns, adds what was written in the whiteboard and
/// slide photos taken in that time, respects Privacy Lock, caches results,
/// and produces crisp 2–4 bullet summaries locally (using Apple FoundationModels when
/// available on iOS 26+ with a fast deterministic extractive fallback everywhere).
public final class YapQuickRecapEngine: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let windowMinutes: Int
        let privacyLocked: Bool
        let fingerprint: Int
    }

    private let lock = NSLock()
    private var cache: [CacheKey: YapCatchUpSummary] = [:]
    /// Where the photos taken in Yap come from when a caller does not hand them over. What
    /// was written on a whiteboard or a slide joins the summary (`YapVisualCatchUp`). Never
    /// asked while Privacy Lock is on.
    private let visualMomentSource: (@Sendable () -> [YapVisualMoment])?

    public init(visualMomentSource: (@Sendable () -> [YapVisualMoment])? = nil) {
        self.visualMomentSource = visualMomentSource
    }

    /// The photos in the window that have something to read. Only reached with Privacy
    /// Lock off.
    private func recentVisualMoments(
        _ given: [YapVisualMoment]?,
        window: YapCatchUpWindow,
        now: Date
    ) -> [YapVisualMoment] {
        YapVisualCatchUp.recent(given ?? visualMomentSource?() ?? [], window: window, now: now)
    }

    public func clearCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// Synchronous fast deterministic summary (ideal for instant UI updates & Keyboard Extension).
    public func summarize(
        turns: [YapTranscriptTurn],
        window: YapCatchUpWindow,
        now: Date = Date(),
        privacyLockEnabled: Bool = false,
        visualMoments: [YapVisualMoment]? = nil
    ) -> YapCatchUpSummary {
        if privacyLockEnabled {
            return lockedSummary(window: window, now: now)
        }

        let filtered = filterAndDeduplicate(turns: turns, window: window, now: now)
        let visuals = recentVisualMoments(visualMoments, window: window, now: now)
        let fingerprint = makeFingerprint(filtered, visuals: visuals)
        let key = CacheKey(windowMinutes: window.minutes, privacyLocked: false, fingerprint: fingerprint)

        if let cached = readCache(key) {
            return cached
        }

        let summary = buildDeterministicSummary(
            filtered: filtered,
            visuals: visuals,
            window: window,
            now: now,
            engineDescription: "On-device extractive"
        )
        writeCache(key, value: summary)
        return summary
    }

    /// The extractive summary alone: what was said, picked and quoted, never a rewrite by
    /// the on-device language model that `summarizeAsync` may have left in the cache.
    ///
    /// For a surface that is updated in the background as turns come in, such as the Live
    /// Activity. There the same turns must always read the same, and a bullet that changes
    /// its wording between two updates is worse than a plain quote.
    public func summarizeExtractive(
        turns: [YapTranscriptTurn],
        window: YapCatchUpWindow,
        now: Date = Date(),
        privacyLockEnabled: Bool = false,
        visualMoments: [YapVisualMoment]? = nil
    ) -> YapCatchUpSummary {
        if privacyLockEnabled {
            return lockedSummary(window: window, now: now)
        }
        return buildDeterministicSummary(
            filtered: filterAndDeduplicate(turns: turns, window: window, now: now),
            visuals: recentVisualMoments(visualMoments, window: window, now: now),
            window: window,
            now: now,
            engineDescription: "On-device extractive"
        )
    }

    /// With Privacy Lock on nothing is read from the turns at all, and the photos are not
    /// even asked for.
    private func lockedSummary(window: YapCatchUpWindow, now: Date) -> YapCatchUpSummary {
        YapCatchUpSummary(
            window: window,
            generatedAt: now,
            headline: "Privacy Lock active",
            bullets: [],
            turnCount: 0,
            speakerCount: 0,
            speakers: [],
            timeSpanDescription: "Last \(window.shortLabel) · Locked",
            engineDescription: "Protected locally",
            isPrivacyLocked: true
        )
    }

    /// Asynchronous summary that tries Apple on-device FoundationModels when supported,
    /// falling back immediately to the deterministic extractive summarizer.
    public func summarizeAsync(
        turns: [YapTranscriptTurn],
        window: YapCatchUpWindow,
        now: Date = Date(),
        privacyLockEnabled: Bool = false,
        visualMoments: [YapVisualMoment]? = nil
    ) async -> YapCatchUpSummary {
        if privacyLockEnabled {
            return lockedSummary(window: window, now: now)
        }
        // Read once, so the quick summary and the rewritten one are about the same photos.
        let visuals = recentVisualMoments(visualMoments, window: window, now: now)
        let base = summarize(
            turns: turns,
            window: window,
            now: now,
            privacyLockEnabled: false,
            visualMoments: visuals
        )
        let filtered = filterAndDeduplicate(turns: turns, window: window, now: now)
        // The model rewrites what was said. With nothing said there is nothing for it to do.
        guard !base.isEmpty, !filtered.isEmpty else {
            return base
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            if let fmBullets = await tryFoundationModelsBullets(turns: filtered, window: window),
               !fmBullets.isEmpty {
                let fingerprint = makeFingerprint(filtered, visuals: visuals)
                let key = CacheKey(windowMinutes: window.minutes, privacyLocked: false, fingerprint: fingerprint)
                // The spoken bullets are the model's; the photos' are quoted as they are.
                var enhanced = buildDeterministicSummary(
                    filtered: filtered,
                    visuals: [],
                    window: window,
                    now: now,
                    engineDescription: "Apple Foundation Models (On-Device)"
                )
                enhanced.bullets = Array(fmBullets.prefix(4))
                enhanced = YapVisualCatchUp.folding(visuals, into: enhanced)
                writeCache(key, value: enhanced)
                return enhanced
            }
        }
        #endif

        return base
    }

    // MARK: - Filtering & Deduplication

    public func filterAndDeduplicate(
        turns: [YapTranscriptTurn],
        window: YapCatchUpWindow,
        now: Date = Date()
    ) -> [YapTranscriptTurn] {
        let cutoff = now.addingTimeInterval(-window.seconds)
        let inWindow = turns.withoutOneRoomDuplicates
            .filter { $0.timestamp >= cutoff && $0.timestamp <= now.addingTimeInterval(2) }
            .sorted { $0.timestamp < $1.timestamp }

        var result: [YapTranscriptTurn] = []
        var seenNormalized: [(speaker: String, normalized: String, timestamp: Date)] = []

        for turn in inWindow {
            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = normalizeForDedup(trimmed)
            guard !normalized.isEmpty else { continue }

            // Drop exact duplicates or near-duplicates from the same speaker within 45 seconds.
            let isDuplicate = seenNormalized.contains { prev in
                if prev.normalized == normalized {
                    return true
                }
                if prev.speaker.caseInsensitiveCompare(turn.speaker) == .orderedSame &&
                    abs(prev.timestamp.timeIntervalSince(turn.timestamp)) <= 45 {
                    if prev.normalized.contains(normalized) || normalized.contains(prev.normalized) {
                        return true
                    }
                }
                return false
            }

            if isDuplicate {
                // If the newer turn is a longer superset of the previous one from same speaker, replace it.
                if let lastIdx = result.lastIndex(where: {
                    $0.speaker.caseInsensitiveCompare(turn.speaker) == .orderedSame &&
                    abs($0.timestamp.timeIntervalSince(turn.timestamp)) <= 45 &&
                    normalized.contains(normalizeForDedup($0.text)) &&
                    normalized.count > normalizeForDedup($0.text).count
                }) {
                    result[lastIdx] = turn
                    seenNormalized.append((turn.speaker, normalized, turn.timestamp))
                }
                continue
            }

            result.append(turn)
            seenNormalized.append((turn.speaker, normalized, turn.timestamp))
        }

        return result
    }

    // MARK: - Deterministic Extractive Summarizer

    /// The summary of the turns, with the photos' bullets added. The photos take up to
    /// `YapVisualCatchUp.maxBullets` of the four, and the turns give up their weakest.
    private func buildDeterministicSummary(
        filtered: [YapTranscriptTurn],
        visuals: [YapVisualMoment],
        window: YapCatchUpWindow,
        now: Date,
        engineDescription: String
    ) -> YapCatchUpSummary {
        let reserved = YapVisualCatchUp.featured(visuals).count
        let spoken = buildSpokenSummary(
            filtered: filtered,
            bulletLimit: 4 - reserved,
            window: window,
            now: now,
            engineDescription: engineDescription
        )
        return YapVisualCatchUp.folding(visuals, into: spoken)
    }

    private func buildSpokenSummary(
        filtered: [YapTranscriptTurn],
        bulletLimit: Int,
        window: YapCatchUpWindow,
        now: Date,
        engineDescription: String
    ) -> YapCatchUpSummary {
        guard !filtered.isEmpty else {
            return YapCatchUpSummary(
                window: window,
                generatedAt: now,
                headline: "Quiet last \(window.displayTitle)",
                bullets: [],
                turnCount: 0,
                speakerCount: 0,
                speakers: [],
                timeSpanDescription: "Last \(window.shortLabel) · No activity",
                engineDescription: engineDescription,
                isPrivacyLocked: false
            )
        }

        var speakersOrdered: [String] = []
        for turn in filtered {
            if !speakersOrdered.contains(where: { $0.caseInsensitiveCompare(turn.speaker) == .orderedSame }) {
                speakersOrdered.append(turn.speaker)
            }
        }

        let timeSpan = formatTimeSpan(turns: filtered, window: window)
        let headline = buildHeadline(turnCount: filtered.count, speakers: speakersOrdered, turns: filtered)

        // Score turns by information density, recency, and decision/action/question signals.
        struct ScoredTurn {
            let index: Int
            let turn: YapTranscriptTurn
            let score: Double
        }

        let total = max(1, filtered.count)
        let scored: [ScoredTurn] = filtered.enumerated().map { idx, turn in
            var score = 1.0
            let lower = turn.text.lowercased()

            // Tag boosts
            if turn.soundTags.contains(.decision) { score += 4.0 }
            if turn.soundTags.contains(.actionItem) { score += 3.8 }
            if turn.soundTags.contains(.question) { score += 2.6 }
            if turn.soundTags.contains(.focus) { score += 2.0 }

            // Keyword boosts
            let highSignalKeywords = [
                "decided", "agreed", "ship", "launch", "deadline", "tomorrow", "friday",
                "action", "next step", "todo", "will ", "need to", "let's", "follow up",
                "blocker", "budget", "confirm", "update", "review", "parakeet", "keyboard"
            ]
            for kw in highSignalKeywords where lower.contains(kw) {
                score += 1.4
            }

            if turn.text.contains("?") {
                score += 1.5
            }
            if turn.text.rangeOfCharacter(from: .decimalDigits) != nil {
                score += 0.9
            }

            // Favor substantive turns over one-word acknowledgments.
            let wordCount = turn.text.split(whereSeparator: { $0.isWhitespace }).count
            if wordCount < 4 {
                score -= 2.5
            } else if wordCount >= 7 && wordCount <= 28 {
                score += 1.2
            }

            // Slight recency boost so the freshest context stays prominent.
            let recency = Double(idx + 1) / Double(total)
            score += recency * 1.1

            return ScoredTurn(index: idx, turn: turn, score: score)
        }

        let wanted = min(4, max(2, filtered.count == 1 ? 1 : min(4, (filtered.count + 1) / 2 + 1)))
        let targetBulletCount = min(wanted, max(1, bulletLimit))
        let selected = scored
            .sorted {
                if $0.score == $1.score { return $0.index > $1.index }
                return $0.score > $1.score
            }
            .prefix(targetBulletCount)
            .sorted { $0.index < $1.index }

        let bullets: [String] = selected.map { item in
            formatBullet(for: item.turn)
        }

        return YapCatchUpSummary(
            window: window,
            generatedAt: now,
            headline: headline,
            bullets: bullets,
            turnCount: filtered.count,
            speakerCount: speakersOrdered.count,
            speakers: speakersOrdered,
            timeSpanDescription: timeSpan,
            engineDescription: engineDescription,
            isPrivacyLocked: false
        )
    }

    private func buildHeadline(turnCount: Int, speakers: [String], turns: [YapTranscriptTurn]) -> String {
        let hasMeeting = turns.contains { $0.source == .meeting }
        let context = hasMeeting ? "Meeting" : "Ambient"
        let speakerText = speakers.count == 1 ? "1 speaker" : "\(speakers.count) speakers"
        let turnText = turnCount == 1 ? "1 turn" : "\(turnCount) turns"
        return "\(context) · \(turnText) across \(speakerText)"
    }

    private func formatBullet(for turn: YapTranscriptTurn) -> String {
        let clean = turn.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")

        let shortened: String
        if clean.count > 135 {
            let cut = clean.prefix(132)
            if let lastSpace = cut.lastIndex(of: " ") {
                shortened = String(cut[..<lastSpace]) + "…"
            } else {
                shortened = String(cut) + "…"
            }
        } else {
            shortened = clean
        }

        if turn.soundTags.contains(.decision) {
            return "Decision (\(turn.speaker)): \(shortened)"
        }
        if turn.soundTags.contains(.actionItem) {
            return "Action (\(turn.speaker)): \(shortened)"
        }
        if turn.soundTags.contains(.question) || shortened.hasSuffix("?") {
            return "Open Q (\(turn.speaker)): \(shortened)"
        }
        return "\(turn.speaker): \(shortened)"
    }

    private func formatTimeSpan(turns: [YapTranscriptTurn], window: YapCatchUpWindow) -> String {
        guard let first = turns.first?.timestamp, let last = turns.last?.timestamp else {
            return "Last \(window.shortLabel)"
        }
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        fmt.dateStyle = .none
        let startStr = fmt.string(from: first)
        let endStr = fmt.string(from: last)
        if startStr == endStr {
            return "Last \(window.shortLabel) · \(endStr)"
        }
        return "Last \(window.shortLabel) · \(startStr) – \(endStr)"
    }

    private func normalizeForDedup(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func makeFingerprint(_ turns: [YapTranscriptTurn], visuals: [YapVisualMoment]) -> Int {
        var hasher = Hasher()
        YapVisualCatchUp.hash(visuals, into: &hasher)
        hasher.combine(turns.count)
        for turn in turns {
            hasher.combine(turn.id)
            hasher.combine(turn.speaker)
            hasher.combine(turn.text)
            hasher.combine(Int(turn.timestamp.timeIntervalSince1970))
        }
        return hasher.finalize()
    }

    private func readCache(_ key: CacheKey) -> YapCatchUpSummary? {
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    private func writeCache(_ key: CacheKey, value: YapCatchUpSummary) {
        lock.lock()
        cache[key] = value
        lock.unlock()
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private func tryFoundationModelsBullets(
        turns: [YapTranscriptTurn],
        window: YapCatchUpWindow
    ) async -> [String]? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            return nil
        }

        let transcript = turns.suffix(18).map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        let prompt = """
        Summarize the last \(window.displayTitle) of conversation into 2 to 4 crisp bullet points (one line each, max 16 words per bullet). Highlight decisions, action items, and open questions. Return only the bullet lines prefixed with "- ".

        Transcript:
        \(transcript)
        """

        do {
            let session = LanguageModelSession()
            let response = try await session.respond(to: prompt)
            let lines = response.content
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { line -> String in
                    var s = line
                    for prefix in ["- ", "• ", "* "] {
                        if s.hasPrefix(prefix) {
                            s.removeFirst(prefix.count)
                            break
                        }
                    }
                    return s.trimmingCharacters(in: .whitespaces)
                }
                .filter { !$0.isEmpty }
            return lines.isEmpty ? nil : Array(lines.prefix(4))
        } catch {
            return nil
        }
    }
    #endif
}
