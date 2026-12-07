import Foundation

/// Generates concise, topic-specific titles for saved meetings using the shared local
/// `LFM2.5-1.2B-Instruct` server (`SpeechRewriter.shared`). Falls back cleanly to keeping
/// the default timestamp title if `llama-server` is unavailable or the output fails validation.
enum MeetingTitleGenerator {
    static var isAvailable: Bool { SpeechRewriter.isLlamaServerInstalled }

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
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let label = doc.resolvedLabel(for: seg.speakerId)
            return "\(label): \(text)"
        }

        let notesWords = cleanNotes.split(whereSeparator: \.isWhitespace).count
        let transcriptWords = doc.segments.reduce(0) { partial, seg in
            partial + seg.text.split(whereSeparator: \.isWhitespace).count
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
            let full = lines.joined(separator: "\n")
            let body: String
            if full.count <= remaining {
                body = full
            } else {
                // Sample opening (~55%), middle (~22%), and closing (~23%) cleanly on line boundaries.
                let headBudget = Int(Double(remaining) * 0.55)
                let midBudget = Int(Double(remaining) * 0.22)
                let tailBudget = max(200, remaining - headBudget - midBudget - 16)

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
                body = chunks.joined(separator: "\n[...]\n")
            }
            sections.append("Transcript:\n\(body)")
        }

        let combined = sections.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? nil : combined
    }

    /// Cleans and validates a raw LLM title response, returning `nil` if empty, generic, or drift.
    static func sanitizeTitle(_ raw: String) -> String? {
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        guard !firstLine.isEmpty else { return nil }

        var s = firstLine
        // Strip leading markdown heading / bullet markers.
        while let first = s.first, "#*-•> ".contains(first) {
            s.removeFirst()
        }
        // Strip label prefixes like "Title:" / "Meeting Title:".
        let prefixes = ["meeting title:", "title:", "subject:", "topic:", "summary:"]
        let lowPrefix = s.lowercased()
        for p in prefixes where lowPrefix.hasPrefix(p) {
            s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        // Strip surrounding quotes / backticks / bold markers.
        let wrappers = CharacterSet(charactersIn: "\"'“”‘’`*")
        s = s.trimmingCharacters(in: wrappers).trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip trailing sentence punctuation.
        while let last = s.last, ".,:;!?".contains(last) {
            s.removeLast()
        }
        s = s.trimmingCharacters(in: wrappers).trimmingCharacters(in: .whitespacesAndNewlines)
        // Collapse repeated whitespace.
        s = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")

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
    static func generate(
        for doc: MeetingTranscriptDocument,
        notes: String = "",
        keepServerWarm: Bool = true,
        timeoutSeconds: Double = 8.0
    ) async -> String? {
        guard isAvailable else { return nil }
        guard let excerpt = buildContextExcerpt(doc: doc, notes: notes) else { return nil }

        let wasRunning = await SpeechRewriter.shared.isRunning
        guard await SpeechRewriter.shared.ensureReady() else { return nil }

        var messages: [[String: String]] = [["role": "system", "content": systemPrompt]]
        messages.append(contentsOf: fewShotMessages)
        messages.append(["role": "user", "content": excerpt])

        let raw = await SpeechRewriter.shared.complete(
            messages: messages,
            maxTokens: 24,
            temperature: 0.1,
            timeoutSeconds: timeoutSeconds
        )

        if !wasRunning && !keepServerWarm {
            await SpeechRewriter.shared.shutdown()
        }

        guard let raw else { return nil }
        return sanitizeTitle(raw)
    }
}
