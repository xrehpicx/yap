import Foundation

/// 5 / 10 / 15 minute Quick Catch-Up engine.
/// Filters Ambient + Meeting transcript turns within `[now - window, now]`,
/// deduplicates overlapping/repeated turns, adds what was written in the whiteboard and
/// slide photos taken in that time, respects Privacy Lock and caches results.
///
/// `summarize` quotes what was said, at once. `summarizeAsync` has a language model write it, when
/// the app has handed one over: there is none in here, since the keyboard and the widgets carry
/// this file.
public final class YapQuickRecapEngine: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let windowMinutes: Int
        let privacyLocked: Bool
        let fingerprint: Int
    }

    private let lock = NSLock()
    private var cache: [CacheKey: YapCatchUpSummary] = [:]
    /// Goes up with every `clearCache`: a summary begun before it is not kept.
    private var epoch = 0
    private let router: YapCatchUpRouter?
    /// What the user is called by the others, so that a question put to them by name is seen.
    private let listenerNames: @Sendable () -> [String]
    /// Where the photos taken in Yap come from when a caller does not hand them over. What
    /// was written on a whiteboard or a slide joins the summary (`YapVisualCatchUp`). Never
    /// asked while Privacy Lock is on.
    private let visualMomentSource: (@Sendable () -> [YapVisualMoment])?

    /// - Parameter models: the language models that may write a summary, the best first. The app's
    ///   only: an extension has none.
    public init(
        models: [any YapCatchUpEngine] = [],
        listenerNames: @escaping @Sendable () -> [String] = { [] },
        visualMomentSource: (@Sendable () -> [YapVisualMoment])? = nil
    ) {
        router = models.isEmpty ? nil : YapCatchUpRouter(engines: models)
        self.listenerNames = listenerNames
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
        epoch += 1
        lock.unlock()
        router?.clear()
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

    /// The summary by the first language model whose answer holds up, or the quotes of `summarize`
    /// with why there is nothing better (`digest.notice`). Quotes that only stand in for a model
    /// that was busy or not ready are not kept: the next time it is asked again.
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
        // Read once, so the quick summary and the written one are about the same photos.
        let visuals = recentVisualMoments(visualMoments, window: window, now: now)
        let base = summarize(
            turns: turns,
            window: window,
            now: now,
            privacyLockEnabled: false,
            visualMoments: visuals
        )
        // With nothing said there is nothing to write, and what a model has said already stands.
        guard let router, let digest = base.digest, digest.engine == .extractive, digest.notice == nil else {
            return base
        }
        let asked = currentEpoch
        let filtered = filterAndDeduplicate(turns: turns, window: window, now: now)
        let result = await router.run(
            request(filtered, window: window, now: now, quoteLimit: 4 - (base.photoBullets ?? []).count)
        )
        // How much, how long and which engine. Never a word of it, and nobody's name.
        // One field for each: the log writes no value with a space in it.
        func words(_ kind: YapCatchUpSpeaker.Kind) -> Int {
            result.digest.speakers.filter { $0.speaker.kind == kind }.reduce(0) { $0 + $1.words }
        }
        yapLog(.app, "catch_up", [
            "window": window.minutes, "turns": result.digest.turnCount, "words": result.digest.wordCount,
            "you": words(.you), "named": words(.named), "numbered": words(.numbered), "unidentified": words(.unidentified),
            "engine": result.digest.engine.rawValue, "why": result.digest.notice?.rawValue,
            "chunks": result.chunks, "tokens": result.promptTokens, "kept": result.kept, "dropped": result.dropped,
            "ms": result.milliseconds
        ])

        // Privacy Lock came on while the model was reading: the quotes from before it go too.
        guard !result.isWithdrawn else { return lockedSummary(window: window, now: now) }

        var written = base
        written.digest = result.digest
        if result.digest.engine != .extractive {
            written.generatedAt = now
            written.engineDescription = "Apple Intelligence (On-Device)"
            let photos = base.photoBullets ?? []
            written.bullets = result.digest.card.bullets(limit: max(1, 4 - photos.count), tagged: true) + photos
        }
        if result.isWorthKeeping, !Task.isCancelled {
            let key = CacheKey(
                windowMinutes: window.minutes, privacyLocked: false, fingerprint: makeFingerprint(filtered, visuals: visuals)
            )
            writeCache(key, value: written, epoch: asked)
        }
        return written
    }

    private func request(
        _ filtered: [YapTranscriptTurn], window: YapCatchUpWindow, now: Date, quoteLimit: Int
    ) -> YapCatchUpRequest {
        YapCatchUpRequest(
            windowMinutes: window.minutes, turns: filtered.map(Self.catchUpTurn), now: now, listenerNames: listenerNames(),
            quoteLimit: quoteLimit
        )
    }

    private static func catchUpTurn(_ turn: YapTranscriptTurn) -> YapCatchUpTurn {
        var hints: Set<YapCatchUpTurn.Hint> = []
        if turn.soundTags.contains(.decision) { hints.insert(.decision) }
        if turn.soundTags.contains(.actionItem) { hints.insert(.action) }
        if turn.soundTags.contains(.question) { hints.insert(.question) }
        if turn.soundTags.contains(.focus) { hints.insert(.focus) }
        // A turn only says when it began. People say about two and a half words a second.
        let seconds = max(1, Double(turn.text.split(whereSeparator: \.isWhitespace).count) / 2.5)
        return YapCatchUpTurn(
            id: turn.id.uuidString, speaker: .resolving(label: turn.speaker), text: turn.text, at: turn.timestamp,
            end: turn.timestamp.addingTimeInterval(seconds), hints: hints
        )
    }

    // MARK: - Filtering & Deduplication

    public func filterAndDeduplicate(
        turns: [YapTranscriptTurn],
        window: YapCatchUpWindow,
        now: Date = Date()
    ) -> [YapTranscriptTurn] {
        let cutoff = now.addingTimeInterval(-window.seconds)
        let inWindow = turns
            .withoutOneRoomDuplicates(from: cutoff, through: now.addingTimeInterval(2))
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

        let digest = YapCatchUpRouter.quick(request(filtered, window: window, now: now, quoteLimit: bulletLimit)).digest
        let speakers = digest.speakers.map(\.speaker.displayName)
        return YapCatchUpSummary(
            window: window,
            generatedAt: now,
            headline: buildHeadline(turnCount: filtered.count, speakerCount: digest.speakerCount, turns: filtered),
            bullets: digest.card.bullets(limit: max(1, bulletLimit), tagged: true),
            turnCount: filtered.count,
            // A voice nobody was matched to may be one of the others.
            speakerCount: digest.speakerCount,
            speakers: speakers,
            timeSpanDescription: formatTimeSpan(turns: filtered, window: window),
            engineDescription: engineDescription,
            isPrivacyLocked: false,
            digest: digest
        )
    }

    private func buildHeadline(turnCount: Int, speakerCount: Int, turns: [YapTranscriptTurn]) -> String {
        let hasMeeting = turns.contains { $0.source == .meeting }
        let context = hasMeeting ? "Meeting" : "Ambient"
        let speakerText = speakerCount == 1 ? "1 speaker" : "\(speakerCount) speakers"
        let turnText = turnCount == 1 ? "1 turn" : "\(turnCount) turns"
        return "\(context) · \(turnText) across \(speakerText)"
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

    private var currentEpoch: Int {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    private func writeCache(_ key: CacheKey, value: YapCatchUpSummary, epoch asked: Int? = nil) {
        lock.lock()
        if asked == nil || asked == epoch { cache[key] = value }
        lock.unlock()
    }
}
