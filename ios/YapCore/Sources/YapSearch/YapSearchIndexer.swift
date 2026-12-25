import Foundation
import YapCore

/// Makes the rows of the index out of what Yap keeps.
///
/// Nothing that is locked or redacted becomes a row. Who calls this gives it nothing under Privacy
/// Lock, and the engine takes nothing then.
public enum YapSearchIndexer {
    // MARK: Names

    public static func uid(turn id: UUID) -> String { "at:\(id.uuidString)" }
    public static func uid(visual id: UUID) -> String { "vis:\(id.uuidString)" }
    public static func uid(bookmark id: UUID) -> String { "bm:\(id.uuidString)" }
    public static func uid(dictation id: UUID) -> String { "dic:\(id.uuidString)" }
    public static func uid(saved id: UUID) -> String { "sav:\(id.uuidString)" }
    public static func uid(note id: UUID) -> String { "note:\(id.uuidString)" }
    public static func uid(person id: String) -> String { "per:\(id)" }

    /// The mark a hit is about. Its `itemID` is the line it was made at, when there is one.
    public static func bookmarkID(of hit: YapSearchHit) -> UUID? {
        hit.kind == .bookmark ? UUID(uuidString: String(hit.uid.dropFirst(3))) : nil
    }

    // MARK: Ambient

    /// Every line of every day, a source a day: what is said now only changes today. A sentence the
    /// Mac and this iPhone both heard is in the days once.
    public static func ambient(
        days: [YapAmbientDay], macMoments entries: [YapMeetingLibraryEntry] = [], calendar: Calendar = .current
    ) -> [YapSearchSource] {
        let heard = days.map { day in
            YapSearchSource(key: "day:\(day.key)", records: day.episodes.flatMap { episode in
                episode.turns.map { turn in
                    YapSearchRecord(
                        uid: uid(turn: turn.id), kind: .ambientTurn, itemID: turn.id.uuidString,
                        day: day.key, date: turn.timestamp,
                        offsetSeconds: max(0, turn.timestamp.timeIntervalSince(episode.start)),
                        isFromMac: turn.origin == .mac, speaker: turn.speaker, body: turn.text)
                }
            })
        }
        let moments = entries.filter { $0.isAmbient && $0.source == .mac && !$0.isLocked }.map { entry in
            YapSearchRecord(
                uid: "mac:\(entry.id)", kind: .macMoment, sessionID: entry.id, itemID: entry.id,
                day: day(of: entry.startedAt, calendar), date: entry.startedAt, isFromMac: true,
                speaker: entry.speakers.joined(separator: ", "), title: entry.title, body: words(of: entry))
        }
        return heard + [YapSearchSource(key: "mac", records: moments)]
    }

    // MARK: Meetings

    /// A source a meeting. The one being recorded comes when it is finished.
    public static func meetings(_ entries: [YapMeetingLibraryEntry], calendar: Calendar = .current) -> [YapSearchSource] {
        entries.filter { !$0.isAmbient && !$0.isLocked && !$0.isRecording }.map { entry in
            let isFromMac = entry.source == .mac
            let about = YapSearchRecord(
                uid: "mm:\(entry.id)", kind: .meeting, sessionID: entry.id, itemID: entry.id,
                day: day(of: entry.startedAt, calendar), date: entry.startedAt, isFromMac: isFromMac,
                speaker: entry.speakers.joined(separator: ", "), title: entry.title, body: words(of: entry))
            let said = entry.turns.map { turn in
                YapSearchRecord(
                    uid: "mt:\(turn.id.uuidString)", kind: .meetingTurn, sessionID: entry.id,
                    itemID: turn.id.uuidString, day: day(of: turn.timestamp, calendar), date: turn.timestamp,
                    offsetSeconds: max(0, turn.timestamp.timeIntervalSince(entry.startedAt)), isFromMac: isFromMac,
                    speaker: turn.speaker, body: turn.text, context: entry.title)
            }
            return YapSearchSource(key: entry.id, records: [about] + said)
        }
    }

    private static func words(of entry: YapMeetingLibraryEntry) -> String {
        let brief = entry.brief
        // A brief read off the transcript here quotes it. Those lines have rows of their own.
        let quoted = entry.hasTranscript ? [] : (brief.decisions + brief.actions + brief.questions).map(\.text)
        var parts: [String?] = [brief.summary, entry.vibes?.caption]
        parts.append(contentsOf: brief.keyPoints)
        parts.append(contentsOf: quoted)
        if let highlights = entry.vibes?.highlights {
            parts.append(contentsOf: highlights)
        }
        parts.append(entry.notes)
        return joined(parts)
    }

    // MARK: Photos, Marks & What Was Shared

    /// What a photo from the locked camera is found by besides its own words.
    static let whileLockedWords = "Captured while locked · Taken on the lock screen · Lockscreen photo"

    public static func visuals(_ moments: [YapVisualMoment], calendar: Calendar = .current) -> [YapSearchSource] {
        one(moments.filter { !$0.isLocked }.map { moment in
            YapSearchRecord(
                uid: uid(visual: moment.id), kind: .visual, itemID: moment.id.uuidString,
                day: day(of: moment.capturedAt, calendar), date: moment.capturedAt,
                title: moment.trimmedCaption ?? "", body: moment.trimmedOCRText ?? "",
                subtitle: joined(
                    [moment.kind.displayLabel, moment.context?.topic] + (moment.context?.people ?? [])
                        + [moment.capturedWhileLocked ? whileLockedWords : nil]),
                context: moment.kind.displayLabel, capturedWhileLocked: moment.capturedWhileLocked)
        })
    }

    /// How far a mark in Ambient Listening may be from the line it is found by.
    static let reach: TimeInterval = 90

    /// Each mark with the line it was made at. A mark with nothing said near it has no words to find.
    public static func bookmarks(
        _ bookmarks: [YapMomentBookmark], turns: [YapTranscriptTurn], meetings: [YapMeetingSession],
        calendar: Calendar = .current
    ) -> [YapSearchSource] {
        guard !bookmarks.isEmpty else { return one([]) }
        let sorted = turns.sorted { $0.timestamp < $1.timestamp }
        let ambient = sorted.filter { $0.sessionId == nil }.withoutOneRoomDuplicates
        let bySession = Dictionary(grouping: sorted.filter { $0.sessionId != nil }) { $0.sessionId }
        let titles = Dictionary(meetings.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        return one(bookmarks.compactMap { bookmark in
            let near = bookmark.sessionId.flatMap { bySession[$0] }
                ?? ambient.filter { abs($0.timestamp.timeIntervalSince(bookmark.timestamp)) <= reach }
            guard let turn = YapMeetingLibrary.turn(for: bookmark, in: near) else { return nil }
            return YapSearchRecord(
                uid: uid(bookmark: bookmark.id), kind: .bookmark,
                sessionID: bookmark.sessionId.map(YapMeetingLibrary.localID), itemID: turn.id.uuidString,
                day: day(of: bookmark.timestamp, calendar), date: bookmark.timestamp,
                offsetSeconds: bookmark.offsetSeconds, speaker: turn.speaker, body: turn.text,
                context: bookmark.sessionId.flatMap { titles[$0] } ?? "")
        })
    }

    public static func saved(_ cards: [YapShareTimelineCard], calendar: Calendar = .current) -> [YapSearchSource] {
        one(cards.filter { !$0.isRedacted }.map { card in
            YapSearchRecord(
                uid: uid(saved: card.id), kind: .saved, itemID: card.id.uuidString,
                day: day(of: card.savedAt, calendar), date: card.savedAt, title: card.title,
                body: joined([card.note, card.spokenRationale, card.quote, card.text] + card.voiceNoteTurns.map(\.text)),
                subtitle: joined([card.mediaKind.displayLabel, card.url?.absoluteString]),
                context: card.mediaKind.displayLabel)
        })
    }

    public static func notes(_ notes: [YapNote], calendar: Calendar = .current) -> [YapSearchSource] {
        one(notes.compactMap { note in
            let lines = note.text.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            guard let first = lines.first else { return nil }
            let changed = Date(timeIntervalSince1970: Double(note.updatedAtMillis) / 1000)
            return YapSearchRecord(
                uid: uid(note: note.id), kind: .note, itemID: note.id.uuidString, day: day(of: changed, calendar),
                date: changed, title: String(first), body: lines.count > 1 ? String(lines[1]) : "", context: "Note")
        })
    }

    public static func dictations(_ items: [YapDictationItem], calendar: Calendar = .current) -> [YapSearchSource] {
        one(items.map { item in
            YapSearchRecord(
                uid: uid(dictation: item.id), kind: .dictation, itemID: item.id.uuidString,
                day: day(of: item.createdAt, calendar), date: item.createdAt, isFromMac: item.source == .mac,
                body: item.formattedText.isEmpty ? item.rawText : item.formattedText,
                context: item.source.displayLabel)
        })
    }

    public static func people(_ people: [YapPersonSummary], calendar: Calendar = .current) -> [YapSearchSource] {
        one(people.map { person in
            let heard = person.lastHeard ?? Date(timeIntervalSince1970: 0)
            return YapSearchRecord(
                uid: uid(person: person.id), kind: .person, itemID: person.id, day: day(of: heard, calendar),
                date: heard, title: person.name, body: joined(person.topics + person.conversations.prefix(20).map(\.title)),
                context: YapEditorialFormat.count(person.conversations.count, "conversation"))
        })
    }

    // MARK: -

    private static func one(_ records: [YapSearchRecord]) -> [YapSearchSource] {
        [YapSearchSource(key: "all", records: records)]
    }

    private static func day(of date: Date, _ calendar: Calendar) -> String {
        YapVibesDates.dayKey(for: date, calendar: calendar)
    }

    /// Each once, whatever is said in two places.
    private static func joined(_ parts: [String?]) -> String {
        var seen = Set<String>()
        return parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " · ")
    }
}
