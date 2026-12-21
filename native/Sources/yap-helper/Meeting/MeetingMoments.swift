import Foundation

/// One timestamped moment in a meeting: a pure bookmark, or a bookmark with the user's own note.
/// Stored in the `moments.json` sidecar next to `notes.md`. `userNote` is only ever written by the
/// user; the AI fills `autoDraft` (live) and `finalSummary` (after finalization) instead.
struct MeetingMoment: Codable, Equatable, Identifiable, Sendable {
    var id: String
    /// Meeting clock (session seconds) the moment was pinned at.
    var timestampSeconds: Double
    /// Context window used to summarize the moment (`[t - 25 s, t + 10 s]`, extended by rapid re-taps).
    var windowStart: Double
    var windowEnd: Double
    /// The note the user typed or dictated. Never overwritten by AI.
    var userNote: String?
    /// One-line live draft from the provisional live transcript.
    var autoDraft: String?
    /// One-line note from the final diarized transcript.
    var finalSummary: String?
    /// Short transcript snippet around the timestamp.
    var sourceQuote: String?
    /// Speakers heard inside the window.
    var speakerNames: [String]
    /// Closest finalized transcript segment, for highlighting.
    var segmentId: String?
    /// ISO-8601 creation time.
    var createdAt: String

    static let fallbackNote = "Bookmarked moment"

    init(
        id: String = UUID().uuidString.lowercased(),
        timestampSeconds: Double,
        windowStart: Double? = nil,
        windowEnd: Double? = nil,
        userNote: String? = nil,
        autoDraft: String? = nil,
        finalSummary: String? = nil,
        sourceQuote: String? = nil,
        speakerNames: [String] = [],
        segmentId: String? = nil,
        createdAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        let t = max(0, timestampSeconds)
        self.id = id
        self.timestampSeconds = t
        self.windowStart = windowStart ?? max(0, t - MeetingStore.momentContextBefore)
        self.windowEnd = windowEnd ?? (t + MeetingStore.momentContextAfter)
        self.userNote = userNote
        self.autoDraft = autoDraft
        self.finalSummary = finalSummary
        self.sourceQuote = sourceQuote
        self.speakerNames = speakerNames
        self.segmentId = segmentId
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestampSeconds, windowStart, windowEnd, userNote, autoDraft, finalSummary
        case sourceQuote, speakerNames, segmentId, createdAt
    }

    // Tolerant decoding: only `timestampSeconds` is required, so hand edits or older/newer files
    // never drop the whole sidecar.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let t = max(0, try c.decode(Double.self, forKey: .timestampSeconds))
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString.lowercased()
        timestampSeconds = t
        windowStart = (try? c.decodeIfPresent(Double.self, forKey: .windowStart)) ?? max(0, t - MeetingStore.momentContextBefore)
        windowEnd = (try? c.decodeIfPresent(Double.self, forKey: .windowEnd)) ?? (t + MeetingStore.momentContextAfter)
        userNote = try? c.decodeIfPresent(String.self, forKey: .userNote)
        autoDraft = try? c.decodeIfPresent(String.self, forKey: .autoDraft)
        finalSummary = try? c.decodeIfPresent(String.self, forKey: .finalSummary)
        sourceQuote = try? c.decodeIfPresent(String.self, forKey: .sourceQuote)
        speakerNames = (try? c.decodeIfPresent([String].self, forKey: .speakerNames)) ?? []
        segmentId = try? c.decodeIfPresent(String.self, forKey: .segmentId)
        createdAt = (try? c.decodeIfPresent(String.self, forKey: .createdAt)) ?? ""
    }

    /// The best one-line text for this moment: the user's note, then the final summary, the live
    /// draft, the source quote, and finally a plain placeholder.
    var displayNote: String {
        for candidate in [userNote, finalSummary, autoDraft, sourceQuote] {
            let clean = MeetingStore.oneLine(candidate ?? "")
            if !clean.isEmpty { return clean }
        }
        return Self.fallbackNote
    }

    /// True when the user did not write anything, so the AI may (re)draft its note.
    var isBookmarkOnly: Bool {
        (userNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `14:22`-style meeting clock label.
    var clockLabel: String { MeetingFormatting.clock(timestampSeconds) }

    /// True while only the provisional live draft exists (no final summary yet).
    var isLiveDraft: Bool {
        isBookmarkOnly && (finalSummary ?? "").isEmpty && !(autoDraft ?? "").isEmpty
    }
}

/// A request to jump the review transcript to a moment (seek audio, scroll and highlight the turn).
/// `nonce` makes clicking the same moment twice fire again.
struct MeetingMomentJump: Equatable {
    var meetingId: String
    var timestampSeconds: Double
    var segmentId: String?
    var nonce = UUID()
}

extension MeetingStore {
    /// Seconds of speech before a moment used as context.
    static let momentContextBefore: Double = 25
    /// Seconds of speech after a moment used as context.
    static let momentContextAfter: Double = 10
    /// Re-tapping a pure bookmark within this many seconds extends it instead of adding a pin.
    static let momentMergeWindow: Double = 15
    /// Longest text written onto one `notes.md` moment line.
    static let momentLineMaxChars = 160

    static func momentsURL(for sessionDir: URL) -> URL {
        sessionDir.appendingPathComponent("moments.json")
    }

    /// Loads `moments.json`, sorted by time. Missing or unreadable files yield `[]`.
    static func loadMoments(in sessionDir: URL) -> [MeetingMoment] {
        guard let data = try? Data(contentsOf: momentsURL(for: sessionDir)),
            let moments = try? JSONDecoder().decode([MeetingMoment].self, from: data)
        else { return [] }
        return moments.sorted { $0.timestampSeconds < $1.timestampSeconds }
    }

    /// Atomically writes `moments.json` with mode `0600`. An empty list removes the file.
    static func saveMoments(_ moments: [MeetingMoment], in sessionDir: URL) {
        let fm = FileManager.default
        let url = momentsURL(for: sessionDir)
        guard !moments.isEmpty else {
            try? fm.removeItem(at: url)
            refreshSummary(in: sessionDir)
            return
        }
        if !fm.fileExists(atPath: sessionDir.path) {
            try? fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sorted = moments.sorted { $0.timestampSeconds < $1.timestampSeconds }
        guard let data = try? encoder.encode(sorted) else { return }
        let temp = sessionDir.appendingPathComponent(".moments.json.\(UUID().uuidString.prefix(8)).tmp")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temp.path, url.path) != 0 {
            try? fm.removeItem(at: temp)
        }
        refreshSummary(in: sessionDir)
    }

    /// Adds a moment at `timestamp`. A pure bookmark tapped again within `momentMergeWindow` of the
    /// previous pure bookmark's last tap extends that bookmark's window instead of adding a pin.
    @discardableResult
    static func mergeOrAppendMoment(
        timestamp: Double,
        userNote: String?,
        into moments: inout [MeetingMoment]
    ) -> (moment: MeetingMoment, merged: Bool) {
        let t = max(0, timestamp)
        let note = userNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = !(note ?? "").isEmpty
        if !hasNote,
            let idx = moments.indices
                .filter({ moments[$0].isBookmarkOnly && moments[$0].timestampSeconds <= t })
                .max(by: { moments[$0].timestampSeconds < moments[$1].timestampSeconds })
        {
            // windowEnd is always `last tap + momentContextAfter`, so this measures from the last tap.
            let lastTap = moments[idx].windowEnd - momentContextAfter
            if t - lastTap <= momentMergeWindow {
                moments[idx].windowEnd = max(moments[idx].windowEnd, t + momentContextAfter)
                return (moments[idx], true)
            }
        }
        let moment = MeetingMoment(timestampSeconds: t, userNote: hasNote ? note : nil)
        moments.append(moment)
        moments.sort { $0.timestampSeconds < $1.timestampSeconds }
        return (moment, false)
    }

    /// Bookmarks (or un-bookmarks) one transcript turn as a saved moment. Dedupes by `segmentId`
    /// (else by start time within 0.5 s) without `mergeOrAppendMoment`'s 15 s collapse window, so
    /// two adjacent quotes stay two moments. Updates `moments.json`, `summary.json`
    /// (`momentCount`) and the search index. Any moment protects the session's audio.
    @discardableResult
    static func toggleTurnBookmark(
        segmentId: String?,
        start: Double,
        end: Double,
        quote: String,
        speakerNames: [String],
        in sessionDir: URL
    ) -> (moments: [MeetingMoment], isBookmarked: Bool) {
        var moments = loadMoments(in: sessionDir)
        let existing = moments.firstIndex { m in
            if let segmentId, let mid = m.segmentId { return mid == segmentId }
            return abs(m.timestampSeconds - max(0, start)) < 0.5
        }
        let bookmarked: Bool
        if let existing {
            moments.remove(at: existing)
            bookmarked = false
        } else {
            let t = max(0, start)
            let clean = oneLine(quote)
            moments.append(MeetingMoment(
                timestampSeconds: t,
                windowStart: t,
                windowEnd: max(t, end),
                sourceQuote: clean.isEmpty ? nil : clean,
                speakerNames: speakerNames,
                segmentId: segmentId))
            bookmarked = true
        }
        saveMoments(moments, in: sessionDir)
        return (loadMoments(in: sessionDir), bookmarked)
    }

    typealias MomentContextSegment = (id: String?, start: Double, end: Double, speaker: String, text: String)

    /// Slices `[timestamp - before, timestamp + after]` out of `segments`: a short speaker-attributed
    /// quote (centered on the segment nearest `timestamp`), the speakers heard, and the closest segment.
    static func extractContextWindow(
        timestamp: Double,
        before: Double = momentContextBefore,
        after: Double = momentContextAfter,
        from segments: [MomentContextSegment],
        maxChars: Int = 280
    ) -> (quote: String, speakers: [String], segmentId: String?) {
        let lo = timestamp - before
        let hi = timestamp + after
        let inWindow = segments
            .filter { $0.end >= lo && $0.start <= hi && !oneLine($0.text).isEmpty }
            .sorted { $0.start < $1.start }
        guard !inWindow.isEmpty else { return ("", [], nil) }

        func distance(_ seg: MomentContextSegment) -> Double {
            if seg.start <= timestamp && timestamp <= seg.end { return 0 }
            return min(abs(seg.start - timestamp), abs(seg.end - timestamp))
        }
        let closestIdx = inWindow.indices.min { distance(inWindow[$0]) < distance(inWindow[$1]) } ?? 0

        var speakers: [String] = []
        for seg in inWindow {
            let name = cleanSpeakerName(seg.speaker)
            if !name.isEmpty && !speakers.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                speakers.append(name)
            }
        }

        // Grow outward from the closest segment while the quote fits.
        func part(_ seg: MomentContextSegment) -> String {
            let name = cleanSpeakerName(seg.speaker)
            let text = oneLine(seg.text)
            return name.isEmpty ? text : "\(name): \(text)"
        }
        var chosen: [Int] = [closestIdx]
        var length = part(inWindow[closestIdx]).count
        var left = closestIdx - 1
        var right = closestIdx + 1
        while left >= 0 || right < inWindow.count {
            var grew = false
            for idx in [left, right] where idx >= 0 && idx < inWindow.count {
                let extra = part(inWindow[idx]).count + 3
                if length + extra <= maxChars {
                    chosen.append(idx)
                    length += extra
                    grew = true
                }
            }
            left -= 1
            right += 1
            if !grew && length >= maxChars { break }
        }
        chosen.sort()
        var quote = chosen.map { part(inWindow[$0]) }.joined(separator: " · ")
        if quote.count > maxChars {
            quote = String(quote.prefix(maxChars - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return (quote, speakers, inWindow[closestIdx].id)
    }

    /// Context window input from a finalized transcript, with resolved speaker names.
    static func momentContextSegments(from doc: MeetingTranscriptDocument) -> [MomentContextSegment] {
        doc.segments.map { seg in
            (id: seg.id, start: seg.start, end: seg.end, speaker: doc.resolvedLabel(for: seg.speakerId), text: seg.text)
        }
    }

    /// Context window input from provisional live preview segments (no stable segment IDs).
    static func momentContextSegments(fromLive segments: [MeetingSegment]) -> [MomentContextSegment] {
        segments.map { seg in
            (id: nil, start: seg.start, end: seg.end, speaker: seg.speakerLabel, text: seg.text)
        }
    }

    private static func cleanSpeakerName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix(" (live)") { name = String(name.dropLast(" (live)".count)) }
        return name
    }

    /// Collapses whitespace/newlines to single spaces.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - notes.md sync

    /// Starts a new `- [14:22] ` line at the end of `notes`, so typing continues on a stamped bullet.
    /// An empty stamped line already at the end is reused instead of adding another.
    static func appendingTimestampLine(clock: String, to notes: String) -> String {
        let stamp = "- [\(clock)] "
        var body = notes
        while body.hasSuffix("\n\n") { body.removeLast() }
        if let lastLine = body.split(separator: "\n", omittingEmptySubsequences: false).last,
            let parsed = parseMomentLine(String(lastLine)), parsed.text.isEmpty
        {
            body.removeLast(lastLine.count)
            return body + stamp
        }
        if body.isEmpty { return stamp }
        if !body.hasSuffix("\n") { body += "\n" }
        return body + stamp
    }

    /// Moments to show in review: everything in `moments.json`, plus any `- [14:22] note` line the
    /// user typed straight into `notes.md` (shown as a user note), so typed stamps are clickable too.
    static func reviewMoments(moments: [MeetingMoment], notes: String) -> [MeetingMoment] {
        var result = moments
        var claimedClocks: [String: Int] = [:]
        for moment in moments { claimedClocks[moment.clockLabel, default: 0] += 1 }
        for (idx, line) in notes.components(separatedBy: "\n").enumerated() {
            guard let parsed = parseMomentLine(line), let t = parseClock(parsed.clock) else { continue }
            if let count = claimedClocks[parsed.clock], count > 0 {
                claimedClocks[parsed.clock] = count - 1
                continue
            }
            let text = oneLine(parsed.text)
            guard !text.isEmpty else { continue }
            result.append(MeetingMoment(id: "notes-line-\(idx)", timestampSeconds: t, userNote: text, createdAt: ""))
        }
        return result.sorted { $0.timestampSeconds < $1.timestampSeconds }
    }

    /// The text written after `- [14:22] ` for a moment in `notes.md`.
    static func momentMarkdownText(_ text: String) -> String {
        let clean = oneLine(text)
        guard clean.count > momentLineMaxChars else { return clean }
        return String(clean.prefix(momentLineMaxChars - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Texts Yap itself may have written for a moment line; anything else on that line is the
    /// user's own edit and is left alone.
    private static func machineLineTexts(for moment: MeetingMoment) -> Set<String> {
        var texts: Set<String> = [MeetingMoment.fallbackNote]
        for candidate in [moment.finalSummary, moment.autoDraft, moment.sourceQuote] {
            if let candidate, !oneLine(candidate).isEmpty { texts.insert(momentMarkdownText(candidate)) }
        }
        return texts
    }

    /// Parses `- [14:22] text` / `* [1:02:03] text` lines. Returns the clock label and text.
    static func parseMomentLine(_ line: String) -> (clock: String, text: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("- [") || trimmed.hasPrefix("* [") else { return nil }
        let afterBracket = trimmed.dropFirst(3)
        guard let close = afterBracket.firstIndex(of: "]") else { return nil }
        let clock = String(afterBracket[afterBracket.startIndex..<close])
        guard parseClock(clock) != nil else { return nil }
        let text = afterBracket[afterBracket.index(after: close)...].trimmingCharacters(in: .whitespaces)
        return (clock, text)
    }

    /// `14:22` → 862, `1:02:03` → 3723.
    static func parseClock(_ clock: String) -> Double? {
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard !part.isEmpty, part.count <= 2 || part == parts.first, let value = Int(part), value >= 0 else {
                return nil
            }
            total = total * 60 + Double(value)
        }
        return total
    }

    /// Renders/updates one `- [14:22] …` line per moment in `notes.md`, keeping every other line
    /// (freeform notes the user typed) exactly as written.
    ///
    /// - A moment whose line exists keeps it; the line is refreshed to the newest `displayNote`
    ///   (e.g. live draft → final summary, or → the note typed in the composer) only while it still
    ///   holds text Yap wrote. A user's own edit on the line is never replaced.
    /// - A missing line is inserted in time order among the other stamped lines, but only for
    ///   moments in `insertingIds` (nil = all), so a line the user deleted is not resurrected.
    static func syncMomentsToNotesMarkdown(
        moments: [MeetingMoment],
        existingNotes: String,
        insertingIds: Set<String>? = nil,
        extraMachineTexts: [String: Set<String>] = [:]
    ) -> String {
        var lines = existingNotes.isEmpty ? [] : existingNotes.components(separatedBy: "\n")
        // Drop the trailing empty element from a final newline; re-added at the end.
        let hadTrailingNewline = existingNotes.hasSuffix("\n")
        if hadTrailingNewline, lines.last == "" { lines.removeLast() }

        var claimed = Set<Int>()
        for moment in moments.sorted(by: { $0.timestampSeconds < $1.timestampSeconds }) {
            let clock = moment.clockLabel
            let rendered = momentMarkdownText(moment.displayNote)
            let machineTexts = machineLineTexts(for: moment).union(extraMachineTexts[moment.id] ?? [])

            // Prefer an unclaimed line with this clock whose text matches this moment.
            let candidates = lines.indices.filter { idx in
                !claimed.contains(idx) && parseMomentLine(lines[idx])?.clock == clock
            }
            let ownText = machineTexts.union([rendered])
            let match = candidates.first { idx in
                ownText.contains(parseMomentLine(lines[idx])?.text ?? "")
            } ?? candidates.first

            if let idx = match {
                claimed.insert(idx)
                // Refresh only text Yap wrote (or an empty stamp); a user's edit on the line stays.
                if let current = parseMomentLine(lines[idx]),
                    machineTexts.contains(current.text) || current.text.isEmpty, current.text != rendered
                {
                    let indent = String(lines[idx].prefix { $0 == " " || $0 == "\t" })
                    lines[idx] = "\(indent)- [\(clock)] \(rendered)"
                }
                continue
            }

            guard insertingIds?.contains(moment.id) ?? true else { continue }
            let newLine = "- [\(clock)] \(rendered)"
            // Insert after the last stamped line at or before this time; otherwise before the first
            // later stamped line; otherwise append.
            var insertAt: Int?
            var firstLater: Int?
            for (idx, line) in lines.enumerated() {
                guard let parsed = parseMomentLine(line), let t = parseClock(parsed.clock) else { continue }
                if t <= moment.timestampSeconds.rounded(.down) {
                    insertAt = idx + 1
                } else if firstLater == nil {
                    firstLater = idx
                }
            }
            let position = insertAt ?? firstLater ?? lines.count
            if insertAt == nil, firstLater == nil, let last = lines.last,
                !last.trimmingCharacters(in: .whitespaces).isEmpty,
                !last.trimmingCharacters(in: .whitespaces).hasPrefix("-"),
                !last.trimmingCharacters(in: .whitespaces).hasPrefix("*")
            {
                // Separate a paragraph of freeform prose from the first stamped bullet.
                lines.append("")
                lines.append(newLine)
                claimed.insert(lines.count - 1)
            } else {
                lines.insert(newLine, at: position)
                claimed = Set(claimed.map { $0 >= position ? $0 + 1 : $0 })
                claimed.insert(position)
            }
        }
        var result = lines.joined(separator: "\n")
        if hadTrailingNewline || existingNotes.isEmpty, !result.isEmpty { result += "\n" }
        return result
    }
}

/// Turns a moment's context into one crisp line with the local LFM2.5 server, falling back to the
/// trimmed quote. Never starts the server during a live meeting.
enum MeetingMomentSummarizer {
    static let systemPrompt =
        "Summarize this short meeting excerpt into one crisp bullet under 18 words capturing the key point, decision, or action. Output ONLY the bullet text, no markdown prefix."

    /// Cleans a raw LLM line: first non-empty line, no bullet/quote wrappers, at most ~24 words.
    static func sanitize(_ raw: String) -> String? {
        guard
            var line = raw.split(whereSeparator: \.isNewline)
                .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty })
        else { return nil }
        while let first = line.first, "-*•#> ".contains(first) { line.removeFirst() }
        for prefix in ["bullet:", "summary:", "note:"] where line.lowercased().hasPrefix(prefix) {
            line = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`*")).trimmingCharacters(in: .whitespaces)
        let words = line.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2 else { return nil }
        if words.count > 24 { line = words.prefix(24).joined(separator: " ") + "…" }
        return line
    }

    /// Asks LFM2.5 for a one-line summary of `quote`. `startServerIfNeeded` is false live so a
    /// meeting never spins up the model; returns nil when unavailable or on any failure.
    static func summarize(
        quote: String,
        userNote: String? = nil,
        startServerIfNeeded: Bool,
        timeoutSeconds: Double = 4.0
    ) async -> String? {
        let clean = MeetingStore.oneLine(quote)
        guard clean.split(whereSeparator: \.isWhitespace).count >= 4 else { return nil }
        guard SpeechRewriter.isEngineAvailable else { return nil }
        if startServerIfNeeded {
            guard await SpeechRewriter.shared.ensureReady() else { return nil }
        } else {
            guard await SpeechRewriter.shared.isRunning else { return nil }
        }
        var user = "Excerpt:\n\(clean)"
        if let userNote, !userNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            user += "\n\nThe listener noted: \(userNote)"
        }
        let raw = await SpeechRewriter.shared.completeInBackground(
            messages: [["role": "system", "content": systemPrompt], ["role": "user", "content": user]],
            maxTokens: 64,
            temperature: 0.1,
            timeoutSeconds: timeoutSeconds,
            // A finished meeting's summary is permanent and worth waiting for; a live draft is not.
            maxDeferSeconds: startServerIfNeeded ? 120 : 10)
        return raw.flatMap(sanitize)
    }

    /// Stage 2: upgrades every moment from the final diarized transcript. Re-extracts each window
    /// with resolved speaker names and the closest `segmentId`; pure bookmarks get a fresh
    /// `finalSummary` (LFM2.5 when available, else the speaker-attributed quote). `userNote` is
    /// never touched.
    static func upgradeFromFinalTranscript(
        _ moments: [MeetingMoment],
        doc: MeetingTranscriptDocument,
        summarize: (String) async -> String?
    ) async -> [MeetingMoment] {
        let segments = MeetingStore.momentContextSegments(from: doc)
        var upgraded: [MeetingMoment] = []
        for var moment in moments {
            let before = max(0, moment.timestampSeconds - moment.windowStart)
            let after = max(0, moment.windowEnd - moment.timestampSeconds)
            let ctx = MeetingStore.extractContextWindow(
                timestamp: moment.timestampSeconds, before: before, after: after, from: segments)
            if !ctx.quote.isEmpty {
                moment.sourceQuote = ctx.quote
                moment.speakerNames = ctx.speakers
                moment.segmentId = ctx.segmentId
                if moment.isBookmarkOnly {
                    moment.finalSummary = await summarize(ctx.quote) ?? MeetingStore.momentMarkdownText(ctx.quote)
                }
            }
            upgraded.append(moment)
        }
        return upgraded
    }
}
