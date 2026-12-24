import Foundation

// MARK: - What is searched

/// What one row of the search index is. The numbers are in the database: never reuse one.
enum YapSearchKind: Int, Sendable, CaseIterable {
    case ambientTurn = 0
    case meetingTurn = 1
    /// A meeting's or a moment's title and notes, and who was in it.
    case sessionMeta = 2
    case visual = 3
    /// Saved quotes, open loops and room cues.
    case bookmark = 4
    case dictation = 5
    case person = 7

    var isTurn: Bool { self == .ambientTurn || self == .meetingTurn }
}

/// The pills of the search overlay, and the headings of its results.
enum YapSearchScope: String, Sendable, CaseIterable, Identifiable {
    case all = "All"
    case ambient = "Ambient"
    case meetings = "Meetings"
    case visuals = "Visuals"
    case dictations = "Dictations"
    case people = "People"

    var id: String { rawValue }

    static func section(of kind: YapSearchKind, isAmbient: Bool) -> YapSearchScope {
        switch kind {
        case .visual: return .visuals
        case .dictation: return .dictations
        case .person: return .people
        case .ambientTurn, .meetingTurn, .sessionMeta, .bookmark: return isAmbient ? .ambient : .meetings
        }
    }
}

/// One row of the index.
struct YapSearchItem: Equatable, Sendable {
    /// Unique in the whole index, and the same every time the same thing is indexed.
    var uid: String
    var kind: YapSearchKind
    var isAmbient = false
    /// The meeting or moment it goes with: sealed, forgotten and deleted together.
    var sessionID: String?
    /// What to jump to: a turn, a picture (`DeckVisual.id`), a dictation or a person.
    var itemID: String
    var dayKey = ""
    var timestamp: Double
    /// Seconds on the transcript's own clock.
    var offset: Double = 0
    var speaker = ""
    var title = ""
    var subtitle = ""
    /// Shown with it and never searched: the title of the conversation a turn is from.
    var context = ""
    var body = ""
}

/// One thing that was found.
struct YapSearchHit: Identifiable, Equatable, Sendable {
    var uid: String
    var kind: YapSearchKind
    var isAmbient: Bool
    var sessionID: String?
    var itemID: String
    var dayKey: String
    var timestamp: Double
    var offset: Double
    var speaker: String
    var title: String
    var subtitle: String
    var context: String
    /// The words around the match, which stands between STX and ETX (`YapSnippetHighlight`).
    var bodySnippet: String
    var titleSnippet: String
    var speakerSnippet: String
    /// The whole text of a turn, to tell whether it still says that. Never drawn.
    var turnText = ""
    /// What had been withdrawn from the index when this was read (`YapGlobalSearchIndex.readable`).
    var asOf = 0

    var id: String { uid }
    var date: Date { Date(timeIntervalSince1970: timestamp) }
    var scope: YapSearchScope { .section(of: kind, isAmbient: isAmbient) }
}

struct YapSearchSection: Identifiable, Equatable, Sendable {
    var scope: YapSearchScope
    var hits: [YapSearchHit]
    /// How many there are, shown or not.
    var total: Int

    var id: YapSearchScope { scope }
}

struct YapSearchDay: Identifiable, Equatable, Sendable {
    var day: Date
    /// Newest first.
    var hits: [YapSearchHit]

    var id: Date { day }
}

// MARK: - The query

/// Turns what was typed into an FTS5 expression that cannot fail to parse, whatever was typed.
struct YapFTSQueryBuilder: Equatable, Sendable {
    /// One word or phrase, as FTS5 reads it.
    let clauses: [String]
    /// The whole query: every clause, wherever it is in the row.
    let match: String
    /// Only one letter so far: names and titles, and never every turn there is.
    let isOneLetter: Bool

    /// Whole pages get pasted into a search field. The first words of one say what it is, and each more
    /// costs a look at the index: SQLite takes no more than 500 in `sessionsSQL`.
    static let mostClauses = 32
    static let mostScalars = 2_048

    /// Nil when there is nothing to look for.
    init?(_ raw: String) {
        let raw = String(String.UnicodeScalarView(
            raw.unicodeScalars.drop { $0.properties.isWhitespace }.prefix(Self.mostScalars)))
        var clauses: [String] = []
        var bare: [String] = []
        var seen = Set<String>()
        /// Said twice it is looked for once.
        func add(_ clause: String) -> Bool {
            guard clauses.count < Self.mostClauses, seen.insert(clause.lowercased()).inserted else { return false }
            clauses.append(clause)
            return true
        }
        let parts = raw.components(separatedBy: "\"")
        for (index, part) in parts.enumerated() {
            let words = part.split(whereSeparator: \.isWhitespace).compactMap(Self.word)
            guard !words.isEmpty else { continue }
            if index.isMultiple(of: 2) {
                bare += words.filter { add("\"\($0)\"*") }
            } else {
                // The quote is not closed yet: the last word may still be being typed.
                let isOpen = index == parts.count - 1
                _ = add("\"\(words.joined(separator: " "))\"" + (isOpen ? "*" : ""))
            }
        }
        guard !clauses.isEmpty else { return nil }
        self.clauses = clauses
        isOneLetter = clauses.count == 1 && bare.count == 1 && bare[0].utf8.count == 1
        // A kind, an app or a date alone names too much: those count beside another word.
        let columns = isOneLetter ? "{title speaker} : " : clauses.count == 1 ? "{title speaker body} : " : ""
        match = columns + clauses.joined(separator: " ")
    }

    /// `text` without what FTS5 or a snippet would read as more than text, or nil when there is no
    /// letter or number in it. Marks stay: they are half of a word in Devanagari.
    private static func word(_ text: Substring) -> String? {
        let kept = text.unicodeScalars.map { scalar -> Character in
            isWordScalar(scalar) ? Character(scalar) : " "
        }
        let words = String(kept).split(separator: " ").joined(separator: " ")
        guard words.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return words
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
}

// MARK: - From Yap's own things to rows

enum YapSearchItems {
    static func sessionSource(_ id: String) -> String { "session:\(id)" }
    static let history = "history"
    static let photos = "photos"
    static let attachments = "attachments"
    static let cues = "cues"
    static let loops = "loops"
    static let people = "people"

    /// One line, without the two characters that mark a match and the one that ends a C string.
    static func clean(_ text: String) -> String {
        text.split { $0.isWhitespace || $0 == "\0" || $0 == YapSnippetHighlight.start || $0 == YapSnippetHighlight.end }
            .joined(separator: " ")
    }

    static func dayKey(_ timestamp: Double, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: timestamp))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// `Dec 12 December 2026`: what a session is found by with a date and nothing else about it.
    private static func dateWords(_ timestamp: Double, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: timestamp))
        guard let month = parts.month, (1...12).contains(month) else { return "" }
        return "\(calendar.shortMonthSymbols[month - 1]) \(parts.day ?? 0) \(calendar.monthSymbols[month - 1]) \(parts.year ?? 0)"
    }

    /// Whether a turn may be found: nobody muted it, it is finished, and Yap was not paused.
    static func isSearchable(_ segment: MeetingSegment, in doc: MeetingTranscriptDocument) -> Bool {
        !segment.isPeerMuted && !segment.isProvisional && !doc.pauseEvents.contains {
            segment.end > $0.pausedAtSessionSeconds && segment.start < ($0.resumedAtSessionSeconds ?? .infinity)
        }
    }

    /// Every turn of a session, its title and notes, and what was saved in it.
    static func session(
        _ doc: MeetingTranscriptDocument, id: String, notes: String, moments: [MeetingMoment],
        calendar: Calendar = .current
    ) -> [YapSearchItem] {
        let start = PageLoading.parseISO8601Date(doc.createdAt)?.timeIntervalSince1970 ?? 0
        let clock = doc.isAmbient ? AmbientMomentClock(doc: doc, fallbackDuration: doc.metrics.durationSeconds) : nil
        func wall(_ offset: Double) -> Double { start + (clock?.display(offset) ?? max(0, offset)) }
        let title = doc.isAmbient && AmbientOpenLoop.isGenericTitle(doc.title) ? "" : clean(doc.title)

        var labels: [String: String] = [:]
        func speaker(_ segment: MeetingSegment) -> String {
            if let known = labels[segment.speakerId] { return known }
            let resolved = doc.resolvedLabel(for: segment.speakerId)
            let label = clean(resolved == segment.speakerId ? segment.speakerLabel : resolved)
            labels[segment.speakerId] = label
            return label
        }

        var items: [YapSearchItem] = []
        items.reserveCapacity(doc.segments.count + moments.count + 1)
        var seen = Set<String>()
        for segment in doc.segments where isSearchable(segment, in: doc) {
            let body = clean(segment.text)
            guard !body.isEmpty, seen.insert(segment.id).inserted else { continue }
            let at = wall(segment.start)
            items.append(YapSearchItem(
                uid: "\(doc.isAmbient ? "at" : "mt"):\(id):\(segment.id)",
                kind: doc.isAmbient ? .ambientTurn : .meetingTurn, isAmbient: doc.isAmbient, sessionID: id,
                itemID: segment.id, dayKey: dayKey(at, calendar: calendar), timestamp: at, offset: segment.start,
                speaker: speaker(segment), context: title, body: body))
        }
        for moment in moments where seen.insert("bm:\(moment.id)").inserted {
            let isPaused = doc.pauseEvents.contains {
                moment.timestampSeconds >= $0.pausedAtSessionSeconds
                    && moment.timestampSeconds < ($0.resumedAtSessionSeconds ?? .infinity)
            }
            let texts = [moment.userNote, moment.finalSummary, isPaused ? nil : moment.sourceQuote]
            let body = texts.compactMap { $0.map(clean) }.filter { !$0.isEmpty }.joined(separator: " — ")
            guard !body.isEmpty else { continue }
            let at = wall(moment.timestampSeconds)
            items.append(YapSearchItem(
                uid: "bm:\(id):\(moment.id)", kind: .bookmark, isAmbient: doc.isAmbient, sessionID: id,
                itemID: moment.id, dayKey: dayKey(at, calendar: calendar), timestamp: at,
                offset: moment.timestampSeconds, speaker: clean(moment.speakerNames.joined(separator: ", ")),
                subtitle: "Saved", context: title, body: body))
        }
        let sounds = doc.soundEvents.reduce(into: [String]()) { if !$0.contains($1.label) { $0.append($1.label) } }
        // Who spoke is on every turn of a moment already.
        let speakers = doc.isAmbient ? "" : doc.speakers.filter { $0.id != AmbientDiarizationGuard.unknownSpeakerId }
            .map { doc.resolvedLabel(for: $0.id) }.joined(separator: ", ")
        items.append(meta(
            id: id, title: title, isAmbient: doc.isAmbient, start: start, speakers: speakers,
            body: [notes, sounds.joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: " "), calendar: calendar))
        return items
    }

    /// A session only its record is known of: a recording that was cut short, or an older caller.
    static func session(_ record: MeetingSessionRecord, body: String, calendar: Calendar = .current) -> [YapSearchItem] {
        let start = record.createdDate?.timeIntervalSince1970 ?? 0
        let title = record.isAmbient && AmbientOpenLoop.isGenericTitle(record.title) ? "" : clean(record.title)
        return [meta(
            id: record.id, title: title, isAmbient: record.isAmbient, start: start,
            speakers: record.speakerNames.joined(separator: ", "),
            body: [body, record.soundLabels.joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: " "),
            calendar: calendar)]
    }

    private static func meta(
        id: String, title: String, isAmbient: Bool, start: Double, speakers: String, body: String, calendar: Calendar
    ) -> YapSearchItem {
        YapSearchItem(
            uid: "mm:\(id)", kind: .sessionMeta, isAmbient: isAmbient, sessionID: id, itemID: id,
            dayKey: dayKey(start, calendar: calendar), timestamp: start, speaker: clean(speakers), title: title,
            subtitle: dateWords(start, calendar: calendar), body: clean(body))
    }

    static func dictation(_ entry: HistoryEntry, calendar: Calendar = .current) -> YapSearchItem? {
        let text = clean(entry.text)
        guard !text.isEmpty else { return nil }
        let raw = clean(entry.raw ?? "")
        let at = entry.date?.timeIntervalSince1970 ?? 0
        let source = entry.syncId == nil ? "Mac" : entry.syncSource == "keyboard" ? "iPhone keyboard" : "iPhone"
        return YapSearchItem(
            uid: dictationUID(entry), kind: .dictation, itemID: entry.id, dayKey: dayKey(at, calendar: calendar),
            timestamp: at, speaker: entry.isByMe ? "" : clean(entry.speaker ?? ""), subtitle: source,
            body: raw.isEmpty || raw == text ? text : "\(text) — \(raw)")
    }

    static func cueUID(_ id: String) -> String { "cue:\(id)" }
    static func loopUID(_ id: String) -> String { "loop:\(id)" }
    static func dictationUID(_ entry: HistoryEntry) -> String { "dic:\(entry.id)" }

    /// Pictures a paired iPhone took. `ambient` and `meetings` are what the pages may show; a picture
    /// of both is Ambient's. None of a sealed moment, unlocked or not, and none that is locked itself. `isClosed` says whether a
    /// session is sealed or gone.
    static func photos(
        ambient: [AmbientSyncedPhoto], meetings: [AmbientSyncedPhoto], moments: [AmbientTimelineMoment],
        isClosed: (String) -> Bool, calendar: Calendar = .current
    ) -> [YapSearchItem] {
        let visible = AmbientTimelineStore.visiblePhotos(ambient, moments: moments, unlockedSessionId: nil)
        var seen = Set(ambient.map(\.id))
        let ambients = visible.map { ($0, true) }
        let others = meetings.filter { seen.insert($0.id).inserted }.map { ($0, $0.kind == .ambientPhoto) }
        return (ambients + others).compactMap { photo, isAmbient in
            guard !MediaMomentFiles(id: photo.id, media: photo.imageURL).isLocked,
                  ![photo.sessionId, photo.meetingId].contains(where: { $0.map(isClosed) ?? false })
            else { return nil }
            let at = photo.capturedAt.timeIntervalSince1970
            return YapSearchItem(
                uid: "vis:p-\(photo.id)", kind: .visual, isAmbient: isAmbient,
                sessionID: isAmbient ? photo.sessionId : photo.meetingId, itemID: "p-\(photo.id)",
                dayKey: dayKey(at, calendar: calendar), timestamp: at, title: clean(photo.caption ?? ""),
                subtitle: photo.kindLabel, body: labelled(photo.ocrText, photo.kindLabel))
        }
    }

    /// Files, snaps and slides kept on this Mac, by the rule the pages follow with nothing unlocked.
    static func attachments(
        _ attachments: [AmbientLocalAttachment], privacy: AmbientLocalAttachmentPrivacy,
        isClosed: (String) -> Bool, calendar: Calendar = .current
    ) -> [YapSearchItem] {
        attachments.compactMap { attachment in
            let owner = attachment.meetingId ?? attachment.sessionId
            guard privacy.allows(attachment, isSealed: isClosed), !(owner.map(isClosed) ?? false),
                  !MediaMomentFiles(id: attachment.id, media: attachment.fileURL).isLocked
            else { return nil }
            let at = attachment.capturedAt.timeIntervalSince1970
            return YapSearchItem(
                uid: "vis:a-\(attachment.id)", kind: .visual, isAmbient: !attachment.isMeetings, sessionID: owner,
                itemID: "a-\(attachment.id)", dayKey: dayKey(at, calendar: calendar), timestamp: at,
                offset: attachment.timestampSeconds ?? 0, title: clean(attachment.displayName),
                subtitle: attachment.kindLabel, body: labelled(attachment.slideText, attachment.kindLabel))
        }
    }

    /// What was read in a picture, and after it what kind it is: `whiteboard` finds the whiteboards.
    private static func labelled(_ text: String?, _ kind: String) -> String {
        [clean(text ?? ""), kind].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Room cues, as far as `moments` lets them be shown with nothing unlocked.
    static func cues(
        _ cues: [AmbientTimelineCue], moments: [AmbientTimelineMoment], isClosed: (String) -> Bool,
        calendar: Calendar = .current
    ) -> [YapSearchItem] {
        AmbientTimelineStore.visibleCues(cues, moments: moments, unlockedSessionId: nil).compactMap { cue in
            guard !(cue.sessionId.map(isClosed) ?? false) else { return nil }
            let at = cue.at.timeIntervalSince1970
            return YapSearchItem(
                uid: cueUID(cue.id), kind: .bookmark, isAmbient: true, sessionID: cue.sessionId, itemID: "c-\(cue.id)",
                dayKey: dayKey(at, calendar: calendar), timestamp: at, offset: cue.timestampSeconds ?? 0,
                title: clean(cue.title), subtitle: "Heard", body: clean(cue.detail))
        }
    }

    static func loops(
        _ loops: [AmbientOpenLoop], isAmbient: (String) -> Bool, isClosed: (String) -> Bool, calendar: Calendar = .current
    ) -> [YapSearchItem] {
        loops.compactMap { loop in
            guard loop.isVisibleOnStrip, !isClosed(loop.sessionId) else { return nil }
            let at = loop.spokenAt?.timeIntervalSince1970 ?? 0
            return YapSearchItem(
                uid: loopUID(loop.id), kind: .bookmark, isAmbient: isAmbient(loop.sessionId), sessionID: loop.sessionId,
                itemID: "l-\(loop.id)", dayKey: dayKey(at, calendar: calendar), timestamp: at,
                offset: loop.timestampSeconds, speaker: clean(loop.withSpeaker ?? ""), subtitle: "Open loop",
                context: clean(loop.sessionTitle), body: clean(loop.text))
        }
    }

    static func people(_ profiles: [SpeakerVoiceprintStore.Entry], meetings: [String: Int]) -> [YapSearchItem] {
        profiles.map { person in
            let count = meetings[person.name.lowercased()] ?? 0
            let about = [person.role, person.notes].compactMap { $0.map(clean) }.filter { !$0.isEmpty }
            return YapSearchItem(
                uid: "per:\(person.id)", kind: .person, itemID: person.id,
                timestamp: PageLoading.parseISO8601Date(person.updatedAt)?.timeIntervalSince1970 ?? 0,
                title: clean(person.name),
                subtitle: count == 0 ? "" : count == 1 ? "1 conversation" : "\(count) conversations",
                body: about.joined(separator: " — "))
        }
    }
}
