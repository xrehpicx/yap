import Foundation

// Shared items on the Ambient timeline. `YapAmbientTimeline` makes the days out of what was
// said; here the shared items are put between them. A day with nothing said in it, because
// Ambient Listening was off, still has the items shared that day.

// MARK: - A Card

/// What was being said around the time something was shared.
public struct YapShareNearbyContext: Equatable, Sendable {
    /// The turn closest in time (`YapTranscriptTurn.id`).
    public let nearbyUtteranceID: UUID
    /// Who was being talked to, when Yap knows a name: the closest named speaker who is not
    /// the user.
    public let nearbySpeakerLabel: String?
    /// How long after the turn the item was saved. Negative when it was saved first.
    public let nearbyOffsetSeconds: TimeInterval
    /// What the turn says, on one line.
    public let snippet: String

    /// "Saved 2m after talking with Maya".
    public var label: String {
        let subject = nearbySpeakerLabel.map { "talking with \($0)" } ?? "a conversation"
        guard abs(nearbyOffsetSeconds) >= 60 else {
            return nearbySpeakerLabel == nil ? "Saved during a conversation" : "Saved while \(subject)"
        }
        let time = YapEditorialFormat.compactDuration(abs(nearbyOffsetSeconds))
        return "Saved \(time) \(nearbyOffsetSeconds > 0 ? "after" : "before") \(subject)"
    }
}

/// A shared item as the timeline shows it. Under Privacy Lock there is only its kind and when
/// it was saved.
public struct YapShareTimelineCard: Identifiable, Equatable, Sendable {
    public enum Placement: Equatable, Sendable {
        /// A "Saved Moment" of its own.
        case standalone
        /// Beside this turn, which was said while Yap was listening.
        case anchored(utteranceID: UUID)
    }

    /// `YapShareInboxItem.id`.
    public let id: UUID
    public let savedAt: Date
    public let mediaKind: YapSharedMediaKind
    public let isRedacted: Bool
    public internal(set) var placement = Placement.standalone
    public internal(set) var title = YapShareTimelineProjector.genericTitle
    public internal(set) var platform: YapShareSourcePlatform?
    public internal(set) var url: URL?
    /// What the user wrote, or else said, about why it was saved.
    public internal(set) var note: String?
    public internal(set) var voiceCaptionPath: String?
    public internal(set) var voiceCaptionDurationSeconds: Double?
    /// What was being said out loud as it was saved, as it was said.
    public internal(set) var spokenRationale: String?
    public internal(set) var quote: String?
    /// The whole of a shared text, or the caption that came with a post.
    public internal(set) var text: String?
    public internal(set) var voiceNoteTurns: [YapSharedVoiceNoteTurn] = []
    public internal(set) var mediaPath: String?
    public internal(set) var thumbnailPath: String?
    public internal(set) var enrichmentState: YapShareEnrichmentState?
    public internal(set) var nearby: YapShareNearbyContext?

    /// The card as it is under Privacy Lock: what kind of thing it is, and when it was saved.
    public var redacted: YapShareTimelineCard {
        YapShareTimelineCard(id: id, savedAt: savedAt, mediaKind: mediaKind, isRedacted: true)
    }

    /// A picture that was shared, as against a link, a text or a document.
    public var isPicture: Bool {
        mediaKind == .image || mediaKind == .screenshot
    }

    /// Whether `needle` is anywhere in what the card says. Never in a redacted one.
    func contains(_ needle: String) -> Bool {
        guard !isRedacted else { return false }
        return [title, note, spokenRationale, quote, text, url?.absoluteString].contains {
            $0?.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

// MARK: - The Timeline

/// The pill over the timeline: All · Spoken · Saved.
public enum YapAmbientTimelineFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case all
    case spoken
    case saved

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "All"
        case .spoken: return "Spoken"
        case .saved: return "Saved"
        }
    }
}

public enum YapShareTimelineEntry: Identifiable, Equatable, Sendable {
    case ambient(YapAmbientTimelineItem)
    case saved(YapShareTimelineCard)

    public var id: String {
        switch self {
        case .ambient(let item): return item.id
        case .saved(let card): return "saved-" + card.id.uuidString
        }
    }

    public var start: Date {
        switch self {
        case .ambient(let item): return item.start
        case .saved(let card): return card.savedAt
        }
    }

    public var end: Date {
        switch self {
        case .ambient(let item): return item.end
        case .saved(let card): return card.savedAt
        }
    }
}

public struct YapShareTimelineDay: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public let key: String
    /// Newest first.
    public let entries: [YapShareTimelineEntry]

    public var id: String { key }
}

public enum YapShareTimelineProjector {
    public static let genericTitle = "Saved Moment"
    /// Something said this close to an item, before or after, is what it was saved around.
    public static let nearbyWindow: TimeInterval = 10 * 60

    // MARK: Cards

    /// A card for each item, newest first, whether or not Yap was listening when it was shared.
    ///
    /// - Parameter rationales: what was being said as each was saved, by the item's id.
    public static func cards(
        for items: [YapShareInboxItem], turns: [YapTranscriptTurn], rationales: [UUID: String] = [:], isPrivacyLocked: Bool
    ) -> [YapShareTimelineCard] {
        // Under the lock the turns are not looked at.
        let spoken = isPrivacyLocked ? [] : turns.filter { $0.text.contains { !$0.isWhitespace } }
        return items
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString }
            .map { card(for: $0, spoken: spoken, rationale: rationales[$0.id], isPrivacyLocked: isPrivacyLocked) }
    }

    private static func card(
        for item: YapShareInboxItem, spoken: [YapTranscriptTurn], rationale: String?, isPrivacyLocked: Bool
    ) -> YapShareTimelineCard {
        var card = YapShareTimelineCard(
            id: item.id, savedAt: item.createdAt, mediaKind: item.mediaKind, isRedacted: isPrivacyLocked
        )
        // Everything that says what it is comes after this line, so that a field added later is
        // hidden unless somebody shows it.
        guard !isPrivacyLocked else { return card }
        card.title = item.title ?? genericTitle
        card.platform = item.platform
        card.url = item.canonicalURL
        card.note = item.optionalNote ?? item.voiceCaptionTranscript
        card.voiceCaptionPath = item.voiceCaptionRelativeAudioPath
        card.voiceCaptionDurationSeconds = item.voiceCaptionDurationSeconds
        card.spokenRationale = rationale
        card.text = item.transcriptText
        card.quote = item.highlightQuote ?? item.audioTranscriptText.flatMap(YapShareQuoteExtractor.quote(from:))
        card.voiceNoteTurns = item.voiceNoteTurns
        card.mediaPath = item.localRelativeMediaPath
        card.thumbnailPath = item.localRelativeThumbnailPath
        card.enrichmentState = item.enrichmentState
        card.nearby = nearbyContext(for: item, turns: spoken)
        if item.ambientWasRunning, let nearby = card.nearby {
            card.placement = .anchored(utteranceID: nearby.nearbyUtteranceID)
        }
        return card
    }

    private static func nearbyContext(for item: YapShareInboxItem, turns: [YapTranscriptTurn]) -> YapShareNearbyContext? {
        func distance(_ turn: YapTranscriptTurn) -> TimeInterval {
            abs(item.createdAt.timeIntervalSince(turn.timestamp))
        }
        var near = turns.filter { distance($0) <= nearbyWindow }
        // Shared during a meeting, it belongs to that meeting and not to one just before it.
        let inSession = near.filter { $0.sessionId != nil && $0.sessionId == item.ambientSessionID }
        if !inSession.isEmpty { near = inSession }
        // Of two as close, the one said before it was shared.
        near.sort { (distance($0), $0.timestamp) < (distance($1), $1.timestamp) }
        guard let closest = near.first else { return nil }
        let person = near.first { turn in
            !YapEditorialFormat.isGenericSpeaker(turn.speaker) && YapSpeakerPalette.normalized(turn.speaker) != "you"
        }
        return YapShareNearbyContext(
            nearbyUtteranceID: closest.id,
            nearbySpeakerLabel: person?.speaker,
            nearbyOffsetSeconds: item.createdAt.timeIntervalSince(closest.timestamp),
            snippet: YapLocalVibesBuilder.line(closest.text, limit: 120)
        )
    }

    /// A shared voice note as turns, for whatever takes turns: who said what, and when,
    /// counted from when it was shared. Empty under Privacy Lock.
    public static func transcriptTurns(
        ofVoiceNoteIn item: YapShareInboxItem, isPrivacyLocked: Bool
    ) -> [YapTranscriptTurn] {
        guard !isPrivacyLocked else { return [] }
        return item.voiceNoteTurns.map { turn in
            YapTranscriptTurn(
                id: turn.id,
                speaker: turn.speakerLabel,
                text: turn.text,
                timestamp: item.createdAt.addingTimeInterval(turn.startSeconds),
                source: .ambient,
                sessionId: item.ambientSessionID
            )
        }
    }

    // MARK: Days

    /// The days of the timeline with the shared items in them, newest first.
    ///
    /// Under Privacy Lock only the redacted cards are in it: the moments, meetings and photos
    /// in `days` carry words, and a gap between two cards would say it was quiet.
    public static func timeline(
        days: [YapAmbientDay],
        items: [YapShareInboxItem],
        turns: [YapTranscriptTurn],
        filter: YapAmbientTimelineFilter = .all,
        isPrivacyLocked: Bool,
        calendar: Calendar = .current
    ) -> [YapShareTimelineDay] {
        var byDay: [String: [YapShareTimelineEntry]] = [:]
        if !isPrivacyLocked {
            // The quiet gaps are worked out again: one that says "nothing saved" may have an
            // item in it now.
            for day in days { byDay[day.key] = day.items.filter { !$0.isQuiet }.map(YapShareTimelineEntry.ambient) }
        }
        for card in cards(for: items, turns: turns, isPrivacyLocked: isPrivacyLocked) {
            byDay[YapVibesDates.dayKey(for: card.savedAt, calendar: calendar), default: []].append(.saved(card))
        }
        return byDay.keys.sorted(by: >).compactMap { key in
            let entries = (byDay[key] ?? []).sorted { $0.start != $1.start ? $0.start > $1.start : $0.id < $1.id }
            let shown = filtered(isPrivacyLocked ? entries : withQuietGaps(entries), by: filter)
            return shown.isEmpty ? nil : YapShareTimelineDay(key: key, entries: shown)
        }
    }

    /// Quiet gaps are only in the whole day: between what a filter leaves, something may have
    /// been said or saved. Photos taken in Yap are neither spoken nor shared, and in All.
    public static func filtered(
        _ entries: [YapShareTimelineEntry], by filter: YapAmbientTimelineFilter
    ) -> [YapShareTimelineEntry] {
        guard filter != .all else { return entries }
        return entries.filter { entry in
            switch entry {
            case .saved, .ambient(.saved): return filter == .saved
            case .ambient(.episode), .ambient(.meeting), .ambient(.bookmark): return filter == .spoken
            case .ambient(.visual), .ambient(.quiet): return false
            }
        }
    }

    /// - Parameter entries: newest first.
    private static func withQuietGaps(_ entries: [YapShareTimelineEntry]) -> [YapShareTimelineEntry] {
        var oldestFirst: [YapShareTimelineEntry] = []
        // The latest end so far, and not the last one's: an item saved in the middle of a long
        // conversation ends before the conversation does.
        var busyUntil: Date?
        for entry in entries.reversed() {
            if let busyUntil, entry.start.timeIntervalSince(busyUntil) >= YapAmbientTimeline.quietGap {
                oldestFirst.append(.ambient(.quiet(YapAmbientQuietGap(start: busyUntil, end: entry.start))))
            }
            oldestFirst.append(entry)
            busyUntil = max(busyUntil ?? entry.end, entry.end)
        }
        return oldestFirst.reversed()
    }

    // MARK: Search

    /// The items with `query` anywhere in their words, what is said in a reel included. None
    /// under Privacy Lock: that there is a match says what is in it.
    public static func search(
        _ items: [YapShareInboxItem], for query: String, isPrivacyLocked: Bool
    ) -> [YapShareInboxItem] {
        guard !isPrivacyLocked else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        return items.filter { item in
            let texts = [
                item.title, item.optionalNote, item.voiceCaptionTranscript, item.ocrText, item.transcriptText,
                item.audioTranscriptText, item.canonicalURL?.absoluteString,
            ].compactMap { $0 } + item.voiceNoteTurns.flatMap { [$0.speakerLabel, $0.text] }
            return texts.contains { $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    // MARK: Heard

    /// Names in an item that Yap may listen out for: from its title, the headings in its
    /// picture, and the name of a place. Never from the note, the link or what is said in it.
    ///
    /// Empty under Privacy Lock and with Heard indexing off, whatever the item has already.
    public static func heardTerms(
        in item: YapShareInboxItem, isPrivacyLocked: Bool, heardIndexingEnabled: Bool
    ) -> [String] {
        guard !isPrivacyLocked, heardIndexingEnabled else { return [] }
        var terms = item.heardTerms
        if let title = item.title {
            // A place is called what it is called, in any script and with small letters in it.
            if item.mediaKind == .place, YapSpokenText.wordCount(title) <= 6 {
                terms.append(title)
            } else {
                terms += names(in: title)
            }
        }
        for line in headings(in: item.ocrText ?? "") { terms += names(in: line) }
        var seen = Set<String>()
        return Array(terms.filter { isUsable($0) && seen.insert($0.lowercased()).inserted }
            .prefix(YapShareInboxItem.heardTermLimit))
    }

    /// The short lines at the top of a flyer, a slide or a whiteboard.
    private static func headings(in text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return Array(lines.filter { !$0.isEmpty && $0.count <= 60 && YapSpokenText.wordCount($0) <= 7 }.prefix(6))
    }

    /// Runs of capitalized words that are not the everyday ones: "How To Cook With Claire
    /// Saffitz" gives "Cook" and "Claire Saffitz".
    private static func names(in line: String) -> [String] {
        var found: [String] = []
        for part in line.components(separatedBy: CharacterSet(charactersIn: "|·•:,;!?()[]\"“”—–/\n")) {
            let words = part.split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".'’‘-*")) }
                .filter { !$0.isEmpty }
            var run: [String] = []
            func close() {
                if !run.isEmpty, run.count <= 4 { found.append(run.joined(separator: " ")) }
                run = []
            }
            for (index, word) in words.enumerated() {
                let isCapital = word.first?.isUppercase == true || word.dropFirst().contains(where: \.isUppercase)
                // The first word of a sentence has a capital whatever it is.
                let startsSentence = index == 0 && words.count > 1
                    && words[1].first?.isLowercase == true && !word.dropFirst().contains(where: \.isUppercase)
                if isCapital, !startsSentence, !everydayWords.contains(word.lowercased()) {
                    run.append(word)
                } else {
                    close()
                }
            }
            close()
        }
        return found
    }

    /// Not a code, a number, a handle or an address.
    private static func isUsable(_ term: String) -> Bool {
        (2...48).contains(term.count) && term.contains(where: \.isLetter)
            && !term.contains { "@#/\\".contains($0) } && term.filter(\.isNumber).count <= 3
    }

    private static let everydayWords: Set<String> = [
        "a", "about", "after", "all", "am", "an", "and", "are", "as", "at", "be", "before", "best", "but", "by", "can",
        "day", "do", "does", "don't", "don’t", "episode", "every", "first", "for", "free", "from", "full", "get", "had",
        "has", "have", "he", "her", "here", "his", "how", "i", "if", "i'm", "i’m", "in", "into", "is", "it", "its",
        "it's", "it’s", "just", "last", "like", "live", "made", "make", "me", "more", "most", "my", "new", "next", "no",
        "not", "now", "of", "off", "official", "on", "one", "open", "or", "our", "out", "over", "part", "pm", "she",
        "should", "so", "than", "that", "the", "their", "them", "then", "there", "these", "they", "this", "those",
        "to", "today", "tomorrow", "tonight", "top", "up", "us", "video", "vs", "was", "watch", "we", "were", "what",
        "when", "where", "which", "who", "why", "will", "with", "without", "you", "your",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]
}

extension YapShareNearbyContext: YapPrivateDescription {}
extension YapShareTimelineCard: YapPrivateDescription {}
extension YapShareTimelineEntry: YapPrivateDescription {}
extension YapShareTimelineDay: YapPrivateDescription {}
