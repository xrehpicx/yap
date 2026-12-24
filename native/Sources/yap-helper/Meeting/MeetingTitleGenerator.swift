import Foundation

/// Where a session title came from. Precedence: `user > early/final (generated) > default`.
enum MeetingTitleSource: String, Codable, Sendable {
    case `default`
    case early
    case final
    case user
}

/// `title.generated` sidecar: an LLM title plus how much transcript it was generated from.
struct MeetingGeneratedTitle: Codable, Equatable, Sendable {
    static let fileName = "title.generated"

    var title: String
    var source: MeetingTitleSource
    var wordCount: Int
}

/// Pure rules for Ambient's early + final title generation.
enum AmbientTitlePolicy {
    /// Words an open episode needs before it gets an early title.
    static let earlyTitleMinWords = 40
    /// A close-time refinement runs only when the episode grew at least this much since the
    /// early title was generated.
    static let refineGrowthFactor = 3.0

    static func shouldRequestEarlyTitle(
        alreadyRequested: Bool, wordCount: Int, tier: AmbientResourceTier, dictating: Bool
    ) -> Bool {
        !alreadyRequested && wordCount >= earlyTitleMinWords && tier.allowsEarlyTitle && !dictating
    }

    /// Whether to (re)generate a title when an episode closes.
    static func shouldGenerateAtClose(
        userTitle: String?, generated: MeetingGeneratedTitle?, currentTitle: String, wordCount: Int
    ) -> Bool {
        if userTitle != nil { return false }
        guard let generated else { return MeetingTitleGenerator.isDefaultTitle(currentTitle) }
        return shouldRefineAtClose(source: generated.source, titledAtWords: generated.wordCount, currentWords: wordCount)
    }

    static func shouldRefineAtClose(source: MeetingTitleSource, titledAtWords: Int, currentWords: Int) -> Bool {
        guard source == .early else { return false }
        return Double(currentWords) >= Double(max(1, titledAtWords)) * refineGrowthFactor
    }

    /// `user > generated > current`; `current` counts as `.default` when it is a placeholder,
    /// otherwise it is a legacy title kept as-is (reported as `.user`).
    static func resolve(
        user: String?, generated: MeetingGeneratedTitle?, current: String
    ) -> (title: String, source: MeetingTitleSource) {
        if let user, !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (user, .user)
        }
        if let generated, !generated.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (generated.title, generated.source == .user ? .final : generated.source)
        }
        return (current, MeetingTitleGenerator.isDefaultTitle(current) ? .default : .user)
    }

    static func wordCount(of doc: MeetingTranscriptDocument) -> Int {
        doc.segments.reduce(0) { partial, seg in
            guard !seg.isPeerMuted else { return partial }
            return partial + seg.text.split(whereSeparator: \.isWhitespace).count
        }
    }
}

/// Reference-counts title generations sharing the local LLM server so one request finishing
/// never shuts the server down underneath another still in flight.
actor MeetingTitleServerLease {
    static let shared = MeetingTitleServerLease()

    private var active = 0
    /// The server was not running when the first concurrent lease started it.
    private var startedByLease = false
    /// Any lease in the current group asked to keep the server warm.
    private var keepWarm = false

    /// Returns false when the server can't be made ready (the lease is not held then).
    func acquire(
        keepServerWarm: Bool, maxWaitSeconds: Double? = nil, allowDownload: Bool = true
    ) async -> Bool {
        // Count the lease before any `await` so a concurrent acquire can't also see `active == 0`.
        active += 1
        keepWarm = keepWarm || keepServerWarm
        if active == 1 {
            let running = await SpeechRewriter.shared.isRunning
            startedByLease = startedByLease || !running
        }
        guard await SpeechRewriter.shared.ensureReady(maxWaitSeconds: maxWaitSeconds, allowDownload: allowDownload) else {
            await release()
            return false
        }
        return true
    }

    func release() async {
        active = max(0, active - 1)
        guard active == 0 else { return }
        let shouldShutdown = startedByLease && !keepWarm
        startedByLease = false
        keepWarm = false
        if shouldShutdown { await SpeechRewriter.shared.shutdown() }
    }

    var activeCount: Int { active }
}

/// Generates concise, topic-specific titles for saved meetings using the shared local
/// `LFM2.5-1.2B-Instruct` server (`SpeechRewriter.shared`). Falls back cleanly to keeping
/// the default timestamp title if `llama-server` is unavailable or the output fails validation.
enum MeetingTitleGenerator {
    static var isAvailable: Bool { SpeechRewriter.isEngineAvailable || ComputeServers.shared.hasServer }

    private static let minimumWordsForTitle = 12

    private static let systemPrompt =
        "Write a short, specific title for this meeting based on its notes and transcript. "
        + "Use 3 to 7 words in Title Case capturing the main topic, project, or decision. "
        + "Never wrap in quotes, never include dates or timestamps, never add prefixes like \"Title:\", "
        + "never end with a period, and never output generic labels like \"Meeting Summary\" or \"Team Discussion\". "
        + "Output ONLY the title."

    private static let fewShotMessages: [[String: String]] = [
        [
            "role": "user",
            "content":
                "Transcript:\nSyed: I was working on some things for the desktop app and got the build working.\nYou: Nice, let's fix the crash in the bleed gate and cut a new release today.",
        ],
        [
            "role": "assistant",
            "content": "Desktop App Crash Fix & Release",
        ],
        [
            "role": "user",
            "content":
                "Notes:\n- Finalize Q3 budget deck\n- Send revised pricing sheet to Sarah by Friday\n\nTranscript:\nYou: Can you send the updated Q3 budget deck before Friday?\nSarah: Yes, I'll add the new pricing tier numbers tonight.",
        ],
        [
            "role": "assistant",
            "content": "Q3 Budget Deck & Pricing Review",
        ],
        [
            "role": "user",
            "content":
                "Transcript:\nSpeaker 1: Let's simplify the onboarding flow so new users pick their microphone in one step.\nSpeaker 2: Agreed, we can drop the second permissions screen.",
        ],
        [
            "role": "assistant",
            "content": "Microphone Onboarding Flow Simplification",
        ],
    ]

    private static let genericTitles: Set<String> = [
        "meeting", "meeting notes", "meeting summary", "meeting transcript",
        "meeting recap", "meeting discussion", "team meeting", "team discussion",
        "general discussion", "call summary", "call notes", "transcript",
        "summary", "notes", "discussion", "conversation", "untitled", "untitled meeting",
    ]

    private static let rejectedSubstrings = [
        "i cannot", "i can't", "here is", "here's", "as an ai",
        "please provide", "sure,", "certainly", "no transcript",
    ]

    /// Returns `true` if `title` is still Yap's automatic timestamp placeholder rather than a
    /// user-entered or already-generated topic title.
    static func isDefaultTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed == "Meeting"
            || trimmed.hasPrefix("Meeting — ")
            || trimmed.hasPrefix("Meeting - ")
            || trimmed == "Ambient"
            || trimmed == "Conversation"
            || trimmed.hasPrefix("Ambient — ")
            || trimmed.hasPrefix("Ambient - ")
            || trimmed.hasPrefix("Conversation — ")
            || trimmed.hasPrefix("Conversation - ")
    }

    /// Builds a bounded notes + transcript excerpt sized cleanly for `LFM2.5-1.2B`'s 4K context.
    /// For long meetings, samples the opening, middle, and closing segments so late decisions
    /// and agenda items both inform the title.
    static func buildContextExcerpt(
        doc: MeetingTranscriptDocument,
        notes: String = "",
        maxChars: Int = 3_200
    ) -> String? {
        let cleanNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines: [String] = doc.segments.compactMap { seg in
            guard !seg.isPeerMuted else { return nil }
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let label = doc.resolvedLabel(for: seg.speakerId)
            return "\(label): \(text)"
        }

        let notesWords = cleanNotes.split(whereSeparator: \.isWhitespace).count
        let transcriptWords = doc.segments.reduce(0) { partial, seg in
            guard !seg.isPeerMuted else { return partial }
            return partial + seg.text.split(whereSeparator: \.isWhitespace).count
        }
        guard (notesWords + transcriptWords) >= minimumWordsForTitle else {
            return nil
        }

        var sections: [String] = []
        var remaining = maxChars

        if !cleanNotes.isEmpty {
            let notesBudget = min(900, maxChars / 3)
            let clippedNotes = cleanNotes.count > notesBudget
                ? String(cleanNotes.prefix(notesBudget)) + "…"
                : cleanNotes
            let block = "Notes:\n\(clippedNotes)"
            sections.append(block)
            remaining = max(400, remaining - block.count - 2)
        }

        if !lines.isEmpty {
            let body = sampledLines(lines, budget: remaining)
            sections.append("Transcript:\n\(body)")
        }

        let combined = sections.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? nil : combined
    }

    /// `lines` whole when they fit `budget` characters, otherwise the opening, the middle and the
    /// end of them, cut between lines.
    private static func sampledLines(_ lines: [String], budget: Int) -> String {
        let full = lines.joined(separator: "\n")
        guard full.count > budget else { return full }
        // Sample opening (~55%), middle (~22%), and closing (~23%) cleanly on line boundaries.
        let headBudget = Int(Double(budget) * 0.55)
        let midBudget = Int(Double(budget) * 0.22)
        let tailBudget = max(200, budget - headBudget - midBudget - 16)

        var headParts: [String] = []
        var headLen = 0
        var headEndIdx = 0
        for (i, line) in lines.enumerated() {
            if headLen + line.count + 1 > headBudget && !headParts.isEmpty { break }
            headParts.append(String(line.prefix(headBudget)))
            headLen += min(line.count, headBudget) + 1
            headEndIdx = i + 1
        }

        var tailParts: [String] = []
        var tailLen = 0
        var tailStartIdx = lines.count
        for i in stride(from: lines.count - 1, through: headEndIdx, by: -1) {
            let line = lines[i]
            if tailLen + line.count + 1 > tailBudget && !tailParts.isEmpty { break }
            tailParts.append(String(line.prefix(tailBudget)))
            tailLen += min(line.count, tailBudget) + 1
            tailStartIdx = i
        }
        tailParts.reverse()

        var midParts: [String] = []
        if tailStartIdx > headEndIdx {
            let midCenter = (headEndIdx + tailStartIdx) / 2
            var midLen = 0
            for i in midCenter..<tailStartIdx {
                let line = lines[i]
                if midLen + line.count + 1 > midBudget && !midParts.isEmpty { break }
                midParts.append(String(line.prefix(midBudget)))
                midLen += min(line.count, midBudget) + 1
            }
        }

        var chunks = [headParts.joined(separator: "\n")]
        if !midParts.isEmpty { chunks.append(midParts.joined(separator: "\n")) }
        if !tailParts.isEmpty { chunks.append(tailParts.joined(separator: "\n")) }
        return chunks.joined(separator: "\n[...]\n")
    }

    /// The fewest words an iPhone's meeting needs. Lower than `minimumWordsForTitle`: the iPhone
    /// has already left out recordings in which nothing much was said.
    static let minimumTranscriptWords = 4

    /// The same excerpt, made of a transcript an iPhone sent as `Speaker: text` lines. Nil when
    /// there is too little in it to name.
    static func buildContextExcerpt(transcript: String, maxChars: Int = 3_200) -> String? {
        let lines = transcript.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let text = oneLine(String(line))
            return text.isEmpty ? nil : text
        }
        let words = lines.reduce(0) { $0 + $1.split(separator: " ").count }
        guard words >= minimumTranscriptWords else { return nil }
        return "Transcript:\n\(sampledLines(lines, budget: maxChars))"
    }

    // MARK: - Characters and Markdown (the same in Yap for iPhone and Yap for Mac)

    // `YapMeetingTitle` on iPhone and `MeetingTitleGenerator` on the Mac both have this part,
    // word for word, up to its end mark. A test on each side compares the two.

    /// One line, with every kind of space as one plain space. Control characters and those
    /// that cannot be seen (zero-width ones, and marks that change the direction of the text)
    /// count as spaces.
    private static func oneLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        })).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `line` without quotation marks and Markdown, wherever in it they are: a link becomes its
    /// label. An apostrophe stays ("Don't", "O'Brien's", "Users' Feedback"), and so does what
    /// only looks like Markdown ("user_id", "Issue #42", "C#").
    private static func withoutMarkup(_ line: String) -> String {
        var text = line
        for (pattern, replacement) in marks {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        // No title is longer, and what is left to do takes more time on a long line.
        text = String(withoutLinks(text).prefix(500))
        for (pattern, replacement) in pairedMarks {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return oneLine(text)
    }

    private static let marks: [(pattern: String, replacement: String)] = [
        // A backslash is no part of a title. One that stood between two words leaves a space.
        (#"(?<=[\p{L}\p{N}])\\+(?=[\p{L}\p{N}])"#, " "),
        (#"["“”„‟«»＂`*\\]|~~|__"#, ""),
    ]

    private static let pairedMarks: [(pattern: String, replacement: String)] = [
        // _emphasis_, and not the "_" in a name.
        (#"(?<![\p{L}\p{N}_])_([^_]+)_(?![\p{L}\p{N}_])"#, "$1"),
        // 'Quoted', and not the apostrophes of "Rock 'n' Roll" or "the '90s".
        (#"(?<![\p{L}\p{N}'‘’])['‘]+(?!n['’]|\d0s)((?:[^'‘’]|(?<=\p{L})['’](?=\p{L}))+)['’]+(?![\p{L}\p{N}'’])"#, "$1"),
        // The "##" that may close a heading.
        (#"\s#+\s*$"#, ""),
    ]

    /// `[label](url)` and `![label](url)` as their label, however deep the brackets in the
    /// label and the parentheses in the address go. An address that was cut off before its ")"
    /// goes up to the end. Brackets that are no link stay.
    ///
    /// Every character is looked at twice at most, whatever a model wrote.
    private static func withoutLinks(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var closing: [Int: Int] = [:]
        var parentheses: [Int] = []
        for (index, scalar) in scalars.enumerated() {
            if scalar == "(" {
                parentheses.append(index)
            } else if scalar == ")", let start = parentheses.popLast() {
                closing[start] = index
            }
        }

        // What is taken out again becomes nil, so that nothing has to move up.
        var kept: [Unicode.Scalar?] = []
        var brackets: [Int] = []
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "[" {
                brackets.append(kept.count)
            } else if scalar == "]", let start = brackets.popLast(), index + 1 < scalars.count, scalars[index + 1] == "(" {
                kept[start] = nil
                if start > 0, kept[start - 1] == "!" { kept[start - 1] = nil }
                guard let end = closing[index + 1] else { break }
                index = end + 1
                continue
            }
            kept.append(scalar)
            index += 1
        }
        return String(String.UnicodeScalarView(kept.compactMap { $0 }))
    }

    /// Without what is left of headings, lists, quotes and sentences at either end.
    private static func trimmed(_ text: String) -> String {
        var text = Substring(text)
        while let first = text.first, "#*-–—•>_\"'“”‘’` ".contains(first) { text.removeFirst() }
        while let last = text.last, "*_\"'“”‘’`.,:;!? ".contains(last) { text.removeLast() }
        return String(text)
    }

    // MARK: End of what is the same

    /// Cleans and validates a raw LLM title response, returning `nil` if empty, generic, or drift.
    static func sanitizeTitle(_ raw: String) -> String? {
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map { oneLine(String($0)) }
            .first { !$0.isEmpty } ?? ""
        guard !firstLine.isEmpty else { return nil }

        // Quotes and markdown go wherever they are, not only round the title.
        var s = trimmed(withoutMarkup(firstLine))
        // Strip label prefixes like "Title:" / "Meeting Title:".
        let prefixes = ["meeting title:", "title:", "subject:", "topic:", "summary:"]
        let lowPrefix = s.lowercased()
        for p in prefixes where lowPrefix.hasPrefix(p) {
            s = trimmed(String(s.dropFirst(p.count)))
            break
        }

        guard s.count >= 3, s.count <= 72 else { return nil }
        let words = s.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2, words.count <= 10 else { return nil }

        let lowered = s.lowercased()
        if genericTitles.contains(lowered) { return nil }
        if isDefaultTitle(s) { return nil }
        if rejectedSubstrings.contains(where: { lowered.contains($0) }) { return nil }
        return s
    }

    /// Generates a concise meeting title using the shared local `LFM2.5-1.2B-Instruct` server.
    /// If `keepServerWarm` is `false` and the server was started just for this call, shuts it
    /// down afterward so idle RAM stays low for users who have `localPolish` disabled.
    ///
    /// - Parameter mayAskServer: a paired Linux server may be asked first. Only for a meeting of this
    ///   Mac's own: what an iPhone sent here to be named is not passed on.
    static func generate(
        for doc: MeetingTranscriptDocument,
        notes: String = "",
        keepServerWarm: Bool = true,
        timeoutSeconds: Double = 8.0,
        mayAskServer: Bool = false
    ) async -> String? {
        guard isAvailable else { return nil }
        guard let excerpt = buildContextExcerpt(doc: doc, notes: notes) else { return nil }
        // Privacy Lock has its say in there. Never for what Ambient heard.
        if mayAskServer, !doc.isAmbient,
           let raw = await ComputeServers.shared.complete(
               messages: messages(for: excerpt), maxTokens: 24, temperature: 0.1, timeout: timeoutSeconds),
           let title = sanitizeTitle(raw) { return title }
        guard SpeechRewriter.isEngineAvailable else { return nil }
        return await generate(excerpt: excerpt, keepServerWarm: keepServerWarm, timeoutSeconds: timeoutSeconds)
    }

    private static func messages(for excerpt: String) -> [[String: String]] {
        [["role": "system", "content": systemPrompt]] + fewShotMessages + [["role": "user", "content": excerpt]]
    }

    /// The same prompt and the same checks for an excerpt that is already built.
    ///
    /// - Parameters:
    ///   - maxWaitSeconds: how long a cold server may take to start. Nil waits until it has.
    ///   - allowDownload: false never fetches a model that is not on this Mac yet.
    static func generate(
        excerpt: String,
        keepServerWarm: Bool,
        timeoutSeconds: Double,
        maxWaitSeconds: Double? = nil,
        allowDownload: Bool = true,
        priority: String? = nil
    ) async -> String? {
        guard await MeetingTitleServerLease.shared.acquire(
            keepServerWarm: keepServerWarm, maxWaitSeconds: maxWaitSeconds, allowDownload: allowDownload)
        else { return nil }

        let raw = await SpeechRewriter.shared.complete(
            messages: messages(for: excerpt),
            maxTokens: 24,
            temperature: 0.1,
            timeoutSeconds: timeoutSeconds,
            priority: priority
        )

        await MeetingTitleServerLease.shared.release()

        guard let raw else { return nil }
        return sanitizeTitle(raw)
    }
}
