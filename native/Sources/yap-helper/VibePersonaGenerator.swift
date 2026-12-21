import Foundation

// MARK: - On-device LLM Voice Persona

/// A short, personal vibe title + tagline written by the local LLM from your Voice DNA numbers.
struct VibePersona: Codable, Equatable, Sendable {
    let title: String
    let tagline: String
    /// `VibePersonaGenerator.fingerprint(for:)` of the report it was written from.
    let fingerprint: String
    let generatedAt: String
}

/// Writes a Voice Vibe persona with the shared loopback `llama-server` (`SpeechRewriter`), caches it
/// in `vibe-persona.json`, and reuses the cache until your Voice DNA fingerprint changes.
/// Everything stays on this Mac; when the model isn't available the UI keeps the deterministic archetype.
enum VibePersonaGenerator {
    typealias Completer = @Sendable (_ messages: [[String: String]]) async -> String?

    static var defaultCacheURL: URL { Paths.support.appendingPathComponent("vibe-persona.json") }
    static var speakerCacheURL: URL { Paths.support.appendingPathComponent("vibe-circle-personas.json") }

    /// Phrases a persona must never use.
    static let bannedPhrases = ["zen operator", "synergy", "passionate communicator", "ambient"]

    // MARK: Fingerprint

    /// Coarse buckets so tiny day-to-day changes don't churn the persona:
    /// schema v2, samples / 20, wpm / 10, peak hour, top phrase, chill / 5.
    static func fingerprint(for report: VibeAnalytics.Report) -> String {
        let dna = report.voiceDNA
        let sampleBucket = report.totalYourSamples / 20
        let wpmBucket = (dna.wordsPerMinute ?? 0) / 10
        let peak = dna.peakHour.map(String.init) ?? "-"
        let phrase = dna.signaturePhrases.first ?? "-"
        let chillBucket = report.yourChillScore / 5
        let airtime = dna.meetingTalkSharePercent.map { "|a\($0 / 5)|e\((dna.equalSharePercent ?? 0) / 5)" } ?? ""
        return "v2|s\(sampleBucket)|w\(wpmBucket)|h\(peak)|p\(phrase)|c\(chillBucket)\(airtime)"
    }

    // MARK: Cache

    static func loadCached(from url: URL = defaultCacheURL) -> VibePersona? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(VibePersona.self, from: data)
        else { return nil }
        let cleanTagline = sanitizeSecondPersonTagline(decoded.tagline)
        if cleanTagline == decoded.tagline { return decoded }
        return VibePersona(
            title: decoded.title,
            tagline: cleanTagline,
            fingerprint: decoded.fingerprint,
            generatedAt: decoded.generatedAt
        )
    }

    static func save(_ persona: VibePersona, to url: URL = defaultCacheURL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(persona) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The cached persona when it was written for this exact report fingerprint.
    static func cachedPersona(for report: VibeAnalytics.Report, cacheURL: URL = defaultCacheURL) -> VibePersona? {
        guard let cached = loadCached(from: cacheURL), cached.fingerprint == fingerprint(for: report) else { return nil }
        return cached
    }

    // MARK: Circle Speaker Cache

    static func loadCachedSpeakers(from url: URL = speakerCacheURL) -> [String: VibePersona] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: VibePersona].self, from: data)) ?? [:]
    }

    static func saveSpeakerPersona(_ persona: VibePersona, for speakerID: String, to url: URL = speakerCacheURL) {
        var map = loadCachedSpeakers(from: url)
        map[speakerID] = persona
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(map) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func generateForSpeaker(
        speakerID: String,
        from report: VibeAnalytics.Report,
        force: Bool = false,
        cacheURL: URL = speakerCacheURL,
        completer: Completer? = nil,
        now: Date = Date()
    ) async -> VibePersona? {
        guard report.totalYourSamples > 0 || report.voiceDNA.turnCount > 0 else { return nil }
        let print = fingerprint(for: report)
        if !force, let cached = loadCachedSpeakers(from: cacheURL)[speakerID], cached.fingerprint == print {
            return cached
        }

        let complete = completer ?? { messages in await defaultCompleter(messages: messages, force: force) }
        guard let raw = await complete(messages(for: report)),
              let parsed = parse(raw, forbiddenName: report.subjectName, enforceSecondPerson: false)
        else { return nil }

        let persona = VibePersona(
            title: parsed.title,
            tagline: parsed.tagline,
            fingerprint: print,
            generatedAt: ISO8601DateFormatter().string(from: now)
        )
        saveSpeakerPersona(persona, for: speakerID, to: cacheURL)
        return persona
    }

    // MARK: Generate

    /// Returns the cached persona when the fingerprint matches (unless `force`), otherwise asks the
    /// local LLM. Without `force`, only uses the LLM if it's already warm, so opening Vibes never
    /// spins up a model. Returns nil on any failure so callers fall back to `report.archetype`.
    static func generate(
        from report: VibeAnalytics.Report,
        force: Bool = false,
        cacheURL: URL = defaultCacheURL,
        completer: Completer? = nil,
        now: Date = Date()
    ) async -> VibePersona? {
        guard report.totalYourSamples > 0 || report.voiceDNA.turnCount > 0 else { return nil }
        let print = fingerprint(for: report)
        if !force, let cached = loadCached(from: cacheURL), cached.fingerprint == print {
            return cached
        }

        let complete = completer ?? { messages in await defaultCompleter(messages: messages, force: force) }
        guard let raw = await complete(messages(for: report)),
              let parsed = parse(raw, forbiddenName: report.subjectName, enforceSecondPerson: !report.isPersonProfile)
        else { return nil }

        let persona = VibePersona(
            title: parsed.title,
            tagline: parsed.tagline,
            fingerprint: print,
            generatedAt: ISO8601DateFormatter().string(from: now)
        )
        save(persona, to: cacheURL)
        return persona
    }

    private static func defaultCompleter(messages: [[String: String]], force: Bool) async -> String? {
        let rewriter = SpeechRewriter.shared
        var ready = await rewriter.isRunning
        if !ready && force {
            ready = await rewriter.ensureReady(maxWaitSeconds: 20)
        }
        guard ready else { return nil }
        return await rewriter.completeInBackground(
            messages: messages, maxTokens: 90, temperature: 0.8, timeoutSeconds: 10, maxDeferSeconds: 60)
    }

    // MARK: Prompt

    static func messages(for report: VibeAnalytics.Report) -> [[String: String]] {
        let voiceRule = report.isPersonProfile
            ? "Describe this meeting participant's speaking style concisely and objectively."
            : "Write the tagline in direct 2nd-person voice addressing the user as 'You' (e.g., 'You speak quickly at 143 wpm...'), NEVER 3rd-person ('This speaker...', 'The speaker...', 'They speak...', or bare 'Speaks...')."
        let system = """
        You name a person's speaking style from their voice stats. Reply with ONLY strict JSON: \
        {"title":"<2-3 vivid words>","tagline":"<1 crisp punchy sentence, max 115 chars>"}. \
        The title is a fresh, specific speaking-style archetype in Title Case (describe HOW they talk: \
        pace, brevity, questions, cadence, composure — NEVER meeting topics or their proper name). \
        \(voiceRule) The tagline must cite one or two of the real numbers. \
        Describe observed speech only. Never infer mood, personality, attention or engagement from airtime. \
        Never use: Zen Operator, Ambient, AI, synergy, passionate communicator, quotes inside values, emojis, or hashtags.
        """
        return [
            ["role": "system", "content": system],
            ["role": "user", "content": userPrompt(for: report)],
        ]
    }

    static func userPrompt(for report: VibeAnalytics.Report) -> String {
        let dna = report.voiceDNA
        var lines: [String] = []
        if report.isPersonProfile {
            lines.append("Context: meeting participant (voice stats from meeting audio only)")
        }
        if let wpm = dna.wordsPerMinute { lines.append("Pace: \(wpm) words per minute") }
        if let n = dna.avgWordsPerTurn { lines.append("Words per turn: \(n)") }
        if let share = dna.meetingTalkSharePercent, let equal = dna.equalSharePercent, dna.airtimeCallCount >= 2 {
            lines.append("Meeting talk share: \(share)% across \(dna.airtimeCallCount) calls (equal split \(equal)%)")
        }
        if let q = dna.questionRatePercent { lines.append("Turns that are questions: \(q)%") }
        if let window = dna.peakWindowLabel {
            lines.append(dna.peakTimeLabel.map { "Peak time: \($0) (\(window))" } ?? "Peak time: \(window)")
        }
        lines.append("Calm score: \(report.yourChillScore)%")
        if !dna.signaturePhrases.isEmpty {
            lines.append("Signature phrases: " + dna.signaturePhrases.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", "))
        }
        let snippets = dna.sampleSnippets.prefix(4)
        if !snippets.isEmpty {
            lines.append("Things they said:")
            lines.append(contentsOf: snippets.map { "- \($0)" })
        }
        lines.append("JSON:")
        return lines.joined(separator: "\n")
    }

    // MARK: Second-Person Copy Sanitizer

    private static let thirdToSecondPersonVerbs: [String: String] = [
        "speaks": "speak",
        "delivers": "deliver",
        "keeps": "keep",
        "asks": "ask",
        "moves": "move",
        "leads": "lead",
        "brings": "bring",
        "stays": "stay",
        "prefers": "prefer",
        "uses": "use",
        "lands": "land",
        "cuts": "cut",
        "holds": "hold",
        "drives": "drive",
        "maintains": "maintain",
        "communicates": "communicate",
        "balances": "balance",
        "leans": "lean",
        "sets": "set",
        "pairs": "pair",
        "packs": "pack",
        "favors": "favor",
        "favours": "favour",
        "talks": "talk",
        "writes": "write",
        "ships": "ship",
        "steers": "steer",
        "builds": "build",
        "shares": "share",
        "weighs": "weigh",
        "lifts": "lift",
        "pushes": "push",
        "guides": "guide",
        "anchors": "anchor",
        "frames": "frame",
        "carries": "carry",
        "is": "are",
        "has": "have",
        "does": "do",
    ]

    /// Rewrites accidental 3rd-person prefixes (`"This speaker delivers..."`, `"The speaker speaks..."`,
    /// `"They speak..."`, or bare `"Speaks quickly..."`) into direct 2nd-person voice (`"You deliver..."`,
    /// `"You speak quickly..."`) while leaving metric-led and already 2nd-person taglines untouched.
    static func sanitizeSecondPersonTagline(_ raw: String) -> String {
        let trimmed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !trimmed.isEmpty else { return trimmed }

        let lower = trimmed.lowercased()
        let subjectPrefixes = ["this speaker ", "the speaker ", "this person ", "they "]
        for prefix in subjectPrefixes where lower.hasPrefix(prefix) {
            let remainder = String(trimmed.dropFirst(prefix.count))
            return "You " + conjugateFirstVerbToSecondPerson(remainder)
        }

        // Bare 3rd-person verb start (e.g. "Speaks quickly with minimal filler...").
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        if let first = parts.first,
           let baseVerb = thirdToSecondPersonVerbs[first.lowercased()]
        {
            if parts.count > 1 {
                return "You \(baseVerb) \(parts[1])"
            }
            return "You \(baseVerb)"
        }

        return trimmed
    }

    private static func conjugateFirstVerbToSecondPerson(_ clause: String) -> String {
        let parts = clause.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = parts.first else { return clause }
        let key = first.lowercased()
        if let mapped = thirdToSecondPersonVerbs[key] {
            return parts.count > 1 ? "\(mapped) \(parts[1])" : mapped
        }
        return clause
    }

    // MARK: Parse

    /// Extracts and validates `{"title","tagline"}` from a model reply (tolerates ``` fences and chatter).
    static func parse(
        _ raw: String,
        forbiddenName: String? = nil,
        enforceSecondPerson: Bool = true
    ) -> (title: String, tagline: String)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "")
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        let json = String(text[open...close])
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let rawTitle = obj["title"] as? String,
              let rawTagline = obj["tagline"] as? String
        else { return nil }

        let title = rawTitle.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
        let cleanedTagline = rawTagline.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let tagline = enforceSecondPerson ? sanitizeSecondPersonTagline(cleanedTagline) : cleanedTagline

        let titleWords = title.split(separator: " ").count
        guard (2...4).contains(titleWords), title.count <= 34 else { return nil }
        guard (12...140).contains(tagline.count) else { return nil }
        let quotes = CharacterSet(charactersIn: "\"\u{201C}\u{201D}`")
        guard title.rangeOfCharacter(from: quotes) == nil, tagline.rangeOfCharacter(from: CharacterSet(charactersIn: "`")) == nil else { return nil }

        let lowered = (title + " " + tagline).lowercased()
        if bannedPhrases.contains(where: { lowered.contains($0) }) { return nil }
        let words = Set(lowered.split { !$0.isLetter }.map(String.init))
        if words.contains("ai") { return nil }
        if let forbidden = forbiddenName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           forbidden.count >= 2
        {
            let titleTokens = Set(title.lowercased().split { !$0.isLetter }.map(String.init))
            if titleTokens.contains(forbidden) { return nil }
        }
        return (title, tagline)
    }
}
