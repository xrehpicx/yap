import Foundation

// The Meetings tab's library: the meetings recorded on this iPhone and the ones a paired
// Mac sent with its Vibes, as one list.
//
// A meeting recorded here is in two places. `YapMeetingSession` has its title, its notes
// and when it was recorded; Vibes lists the same meeting as `iphone-<uuid>` with its moods,
// its sounds and its colors. They are joined on that id, so a meeting recorded here gets
// both: the Vibes palette and mood timeline, and the transcript, marks and notes that only
// this iPhone has. A meeting from the Mac has what `GET /v1/vibes` says about it: summary,
// highlights and moods, without the transcript.

// MARK: - Annotations Kept On This iPhone

/// What the user did to a meeting after it was recorded, that the meeting itself has no
/// place for: the action items they ticked off, and a title or notes for a meeting that
/// came from the Mac. Kept in the shared container; never sent anywhere.
public struct YapMeetingAnnotations: Codable, Equatable, Sendable {
    /// Oldest first, so the oldest go when there are too many.
    public var completedActions: [String]
    /// A title given here to a meeting this iPhone did not record, by the meeting's id.
    public var titles: [String: String]
    /// Notes written here on a meeting this iPhone did not record, by the meeting's id.
    public var notes: [String: String]
    /// The cover the user picked for a meeting, by the meeting's id: another generated
    /// one, or a photo taken during it.
    public var covers: [String: YapMeetingCoverChoice]

    public static let completedActionLimit = 2000

    public init(
        completedActions: [String] = [],
        titles: [String: String] = [:],
        notes: [String: String] = [:],
        covers: [String: YapMeetingCoverChoice] = [:]
    ) {
        self.completedActions = completedActions
        self.titles = titles
        self.notes = notes
        self.covers = covers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        completedActions = (try? c.decodeIfPresent([String].self, forKey: .completedActions)) ?? []
        titles = (try? c.decodeIfPresent([String: String].self, forKey: .titles)) ?? [:]
        notes = (try? c.decodeIfPresent([String: String].self, forKey: .notes)) ?? [:]
        covers = (try? c.decodeIfPresent([String: YapMeetingCoverChoice].self, forKey: .covers)) ?? [:]
    }

    public var completedActionKeys: Set<String> {
        Set(completedActions)
    }

    public mutating func setCompleted(_ key: String, _ isCompleted: Bool) {
        completedActions.removeAll { $0 == key }
        guard isCompleted else { return }
        completedActions.append(key)
        if completedActions.count > Self.completedActionLimit {
            completedActions.removeFirst(completedActions.count - Self.completedActionLimit)
        }
    }
}

public extension YapSharedStore {
    func loadMeetingAnnotations() -> YapMeetingAnnotations {
        loadMeetingAnnotationRecord() ?? YapMeetingAnnotations()
    }

    /// The action items that were ticked off, by `YapMeetingLibrary.actionKey`.
    func completedActionKeys() -> Set<String> {
        loadMeetingAnnotations().completedActionKeys
    }

    @discardableResult
    func setActionCompleted(_ key: String, _ isCompleted: Bool) -> YapMeetingAnnotations {
        var annotations = loadMeetingAnnotations()
        annotations.setCompleted(key, isCompleted)
        saveMeetingAnnotationRecord(annotations)
        return annotations
    }

    /// Gives a meeting another title. One recorded here is renamed itself; one from the Mac
    /// keeps the Mac's title there and gets this one here. An empty title takes a title
    /// given here away again, and leaves a meeting recorded here as it is.
    @discardableResult
    func renameMeeting(id: String, to title: String) -> YapMeetingAnnotations {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var annotations = loadMeetingAnnotations()
        var sessions = loadMeetings()
        if let uuid = YapMeetingLibrary.sessionID(fromLocalID: id),
           let index = sessions.firstIndex(where: { $0.id == uuid }) {
            // The same words count too: somebody chose them, and a title that is being worked
            // out for this meeting must not replace them.
            guard !name.isEmpty else { return annotations }
            sessions[index].rename(to: name)
            saveMeetings(sessions)
            return annotations
        }
        annotations.titles[id] = name.isEmpty ? nil : name
        saveMeetingAnnotationRecord(annotations)
        return annotations
    }

    /// Saves the notes of a meeting: on the meeting itself when it was recorded here.
    @discardableResult
    func setMeetingNotes(id: String, _ notes: String) -> YapMeetingAnnotations {
        var annotations = loadMeetingAnnotations()
        var sessions = loadMeetings()
        if let uuid = YapMeetingLibrary.sessionID(fromLocalID: id),
           let index = sessions.firstIndex(where: { $0.id == uuid }) {
            guard sessions[index].notes != notes else { return annotations }
            sessions[index].notes = notes
            saveMeetings(sessions)
            return annotations
        }
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        annotations.notes[id] = trimmed.isEmpty ? nil : notes
        saveMeetingAnnotationRecord(annotations)
        return annotations
    }
}

// MARK: - Library Entries

/// One line of a meeting's brief.
public struct YapBriefItem: Identifiable, Equatable, Hashable, Sendable {
    /// Stable for the same words in the same meeting: what a ticked action is remembered by.
    public var id: String
    public var text: String
    public var speaker: String?
    /// The turn it was read off, when the transcript is here.
    public var turnID: UUID?
}

public struct YapMeetingBrief: Equatable, Sendable {
    public var summary: String?
    /// What the Mac picked out that is not a decision, an action or a question.
    public var keyPoints: [String]
    public var decisions: [YapBriefItem]
    public var actions: [YapBriefItem]
    public var questions: [YapBriefItem]

    public var isEmpty: Bool {
        summary == nil && keyPoints.isEmpty && decisions.isEmpty && actions.isEmpty && questions.isEmpty
    }
}

/// A meeting or a moment, wherever it was recorded.
public struct YapMeetingLibraryEntry: Identifiable, Equatable, Sendable {
    public enum Source: String, Sendable {
        case iphone
        case mac
    }

    /// The id Vibes lists it under: `iphone-<uuid>` for one recorded here, the Mac's own
    /// id for one from the Mac.
    public var id: String
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double
    public var source: Source
    /// An Ambient moment. Not in the Meetings list; opened from Vibes.
    public var isAmbient: Bool
    public var isLocked: Bool
    /// Being recorded right now.
    public var isRecording: Bool
    /// The recording on this iPhone, when there is one.
    public var session: YapMeetingSession?
    /// What Vibes says about it, when Vibes has it.
    public var vibes: YapVibesMeeting?
    /// The transcript, oldest first. Empty for a meeting from the Mac, and for one recorded
    /// here so long ago that its turns have left the timeline.
    public var turns: [YapTranscriptTurn]
    /// In the order they first spoke. Empty when only how many is known.
    public var speakers: [String]
    public var speakerCount: Int
    public var wordCount: Int
    public var notes: String
    public var brief: YapMeetingBrief
    /// The cover it shows. Worked out by whoever keeps the library: it depends on the
    /// photos on this iPhone and on which covers have been made.
    public var cover = YapMeetingCover()

    /// Whether `typed`, submitted where this meeting's title is changed, is to be saved.
    ///
    /// The title it already has counts: somebody wants to keep it. Not for a meeting from the
    /// Mac, which keeps its own title there, and not for a title Yap made. That one is not
    /// replaced anyway, and with Privacy Lock on, what is shown for it is only the time.
    public func takesTitle(_ typed: String) -> Bool {
        guard typed.trimmingCharacters(in: .whitespacesAndNewlines) == title else { return true }
        return session.map { $0.titleOrigin != .generated } ?? false
    }

    /// Where the cover composed on this iPhone is, once it has been made.
    public var localCoverURL: URL? {
        cover.localCoverURL
    }

    /// The cover's own colors, whichever cover it is.
    public var coverPalette: YapVibesPalette? {
        cover.palette
    }

    /// How its speakers were told apart, for a meeting recorded here.
    public var speakerEngine: YapSpeakerEngine? {
        session?.speakerEngine
    }

    public var uuid: UUID? {
        session?.id ?? YapMeetingLibrary.sessionID(fromLocalID: id)
    }

    /// What every offset into it is counted from. A Mac's recording begins before its first word.
    public var clockStart: Date {
        session?.startedAt ?? (source == .mac ? startedAt : turns.first?.timestamp ?? startedAt)
    }

    public var hasTranscript: Bool {
        !turns.isEmpty
    }

    /// Whether there is something to move a playhead through: words, or sound without any. `hasSound`
    /// is for a recording on this iPhone, or one the Mac lets it have.
    public func canBePlayedBack(hasSound: Bool) -> Bool {
        !isRecording && !isLocked && (hasTranscript || hasSound)
    }

    public var vibeMood: YapVibeMood? {
        vibes?.vibeMood
    }

    /// "Maya, You", "You +2" when two of them have no name yet, or "3 speakers" when
    /// nobody was named.
    public var speakerLine: String? {
        if let names = YapEditorialFormat.namedSpeakers(speakers) {
            let unnamed = speakers.filter(YapSpeakerLabel.isGenerated).count
            return unnamed > 0 ? "\(names) +\(unnamed)" : names
        }
        return speakerCount > 0 ? YapEditorialFormat.count(speakerCount, "speaker") : nil
    }

    /// "2 actions · 1 decision", or `nil` when the brief has neither.
    public var briefBadge: String? {
        var parts: [String] = []
        if !brief.actions.isEmpty { parts.append(YapEditorialFormat.count(brief.actions.count, "action")) }
        if !brief.decisions.isEmpty { parts.append(YapEditorialFormat.count(brief.decisions.count, "decision")) }
        if !brief.questions.isEmpty { parts.append(YapEditorialFormat.count(brief.questions.count, "question")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The whole transcript, a line a turn.
    public var transcriptText: String {
        turns.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
    }

    /// The brief as plain text, for Copy and Share.
    public var shareableBrief: String {
        var lines = [title]
        if let summary = brief.summary { lines += ["", summary] }
        func section(_ name: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            lines += ["", name] + items.map { "• \($0)" }
        }
        section("Key Points", brief.keyPoints)
        section("Decisions", brief.decisions.map(\.text))
        section("Action Items", brief.actions.map(\.text))
        section("Open Questions", brief.questions.map(\.text))
        return lines.joined(separator: "\n")
    }
}

public enum YapMeetingLibraryFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case recordedHere = "Recorded Here"
    case fromMac = "From Mac"
    case hasActions = "Has Actions"

    public var id: String { rawValue }
}

/// The meetings of one day.
public struct YapMeetingLibraryDay: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public var key: String
    /// "Today", "Yesterday", "Mon, Dec 8".
    public var label: String
    /// Newest first.
    public var entries: [YapMeetingLibraryEntry]

    public var id: String { key }
}

public enum YapMeetingLibrary {
    public static let localPrefix = "iphone-"
    public static let briefItemLimit = 12

    /// `iphone-<uuid>`, as `YapLocalVibesBuilder` names a meeting recorded here.
    public static func localID(_ id: UUID) -> String {
        localPrefix + id.uuidString.lowercased()
    }

    public static func sessionID(fromLocalID id: String) -> UUID? {
        guard id.hasPrefix(localPrefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(localPrefix.count)))
    }

    /// What a ticked action item is remembered by: the meeting, and the words, however
    /// they are capitalized or punctuated.
    public static func actionKey(meetingID: String, text: String) -> String {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return "\(meetingID)#\(String(YapSpeakerPalette.hash(words), radix: 16))"
    }

    /// Every meeting and moment, newest first: this iPhone's recordings joined to their
    /// Vibes, then what Vibes has that was not recorded here.
    ///
    /// - Parameters:
    ///   - vibes: the meetings of the Vibes snapshot, the Mac's and this iPhone's own.
    ///   - recordingMeeting: the meeting being recorded now.
    ///   - privacyLockEnabled: nothing that was said is put into an entry: no transcript,
    ///     no brief, no notes, and no title but one somebody typed on this iPhone.
    public static func entries(
        sessions: [YapMeetingSession],
        vibes: [YapVibesMeeting],
        turns: [YapTranscriptTurn],
        annotations: YapMeetingAnnotations = YapMeetingAnnotations(),
        recordingMeeting: UUID? = nil,
        privacyLockEnabled: Bool = false,
        now: Date = Date()
    ) -> [YapMeetingLibraryEntry] {
        var bySession: [UUID: [YapTranscriptTurn]] = [:]
        var byFirstTurn: [String: [YapTranscriptTurn]] = [:]
        if !privacyLockEnabled {
            for moment in LocalVibes.moments(in: turns.filter { $0.origin != .mac }) {
                if let session = moment.sessionId {
                    bySession[session] = moment.turns
                } else if let first = moment.turns.first {
                    byFirstTurn[localID(first.id)] = moment.turns
                }
            }
        }
        var vibesByID: [String: YapVibesMeeting] = [:]
        // Sealed here as well: the lock may get here before the Vibes that were built for it.
        let vibes = privacyLockEnabled ? vibes.map(\.sealedIfAmbient) : vibes
        for meeting in vibes where vibesByID[meeting.id] == nil { vibesByID[meeting.id] = meeting }

        var entries: [YapMeetingLibraryEntry] = []
        var used = Set<String>()
        for session in sessions.hidingGeneratedTitles(privacyLockEnabled) {
            let id = localID(session.id)
            guard used.insert(id).inserted else { continue }
            let isRecording = session.id == recordingMeeting
            let ownTurns = bySession[session.id] ?? []
            let meeting = vibesByID[id]
            let wall = (session.endedAt ?? (isRecording ? now : session.startedAt)).timeIntervalSince(session.startedAt)
            let name = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(entry(
                id: id,
                title: name.isEmpty ? "Meeting" : name,
                startedAt: session.startedAt,
                // The time it was being recorded, which is longer than the time between
                // its first word and its last.
                duration: max(wall, meeting?.durationSeconds ?? 0),
                source: .iphone,
                isAmbient: false,
                isRecording: isRecording,
                session: session,
                vibes: meeting,
                turns: ownTurns,
                notes: privacyLockEnabled ? "" : session.notes,
                privacyLockEnabled: privacyLockEnabled
            ))
        }
        for meeting in vibes where used.insert(meeting.id).inserted {
            let isLocal = meeting.id.hasPrefix(localPrefix)
            let ownTurns = sessionID(fromLocalID: meeting.id).flatMap { bySession[$0] } ?? byFirstTurn[meeting.id] ?? []
            let given = annotations.titles[meeting.id]
            let shown = privacyLockEnabled ? meeting.neutralTitle : meeting.title
            entries.append(entry(
                id: meeting.id,
                title: meeting.isLocked ? shown : (given ?? shown),
                startedAt: meeting.createdDate ?? Date(timeIntervalSince1970: 0),
                duration: meeting.durationSeconds,
                source: isLocal ? .iphone : .mac,
                isAmbient: meeting.isAmbient,
                isRecording: false,
                session: nil,
                vibes: meeting,
                turns: meeting.isLocked ? [] : ownTurns,
                notes: privacyLockEnabled || meeting.isLocked ? "" : (annotations.notes[meeting.id] ?? ""),
                privacyLockEnabled: privacyLockEnabled
            ))
        }
        return entries.sorted { $0.startedAt != $1.startedAt ? $0.startedAt > $1.startedAt : $0.id < $1.id }
    }

    private static func entry(
        id: String,
        title: String,
        startedAt: Date,
        duration: Double,
        source: YapMeetingLibraryEntry.Source,
        isAmbient: Bool,
        isRecording: Bool,
        session: YapMeetingSession?,
        vibes: YapVibesMeeting?,
        turns: [YapTranscriptTurn],
        notes: String,
        privacyLockEnabled: Bool
    ) -> YapMeetingLibraryEntry {
        var speakers: [String] = []
        var seen = Set<String>()
        var words = 0
        for turn in turns {
            if seen.insert(YapSpeakerPalette.normalized(turn.speaker)).inserted { speakers.append(turn.speaker) }
            words += YapLocalVibesBuilder.wordCount(turn.text)
        }
        let isLocked = vibes?.isLocked ?? false
        return YapMeetingLibraryEntry(
            id: id,
            title: title,
            startedAt: startedAt,
            durationSeconds: max(0, duration),
            source: source,
            isAmbient: isAmbient,
            isLocked: isLocked,
            isRecording: isRecording,
            session: session,
            vibes: vibes,
            turns: turns,
            speakers: speakers,
            speakerCount: max(speakers.count, vibes?.speakerCount ?? 0),
            wordCount: max(words, vibes?.wordCount ?? 0),
            notes: notes,
            brief: privacyLockEnabled || isLocked
                ? YapMeetingBrief(summary: nil, keyPoints: [], decisions: [], actions: [], questions: [])
                : brief(meetingID: id, vibes: vibes, turns: turns, duration: duration, speakers: speakers)
        )
    }

    // MARK: Brief

    /// Decisions, things to do and open questions. From the transcript when it is here;
    /// otherwise from the highlights the Mac sent.
    static func brief(
        meetingID: String,
        vibes: YapVibesMeeting?,
        turns: [YapTranscriptTurn],
        duration: Double,
        speakers: [String]
    ) -> YapMeetingBrief {
        var decisions: [YapBriefItem] = []
        var actions: [YapBriefItem] = []
        var questions: [YapBriefItem] = []
        var keyPoints: [String] = []
        var seen = Set<String>()
        func item(_ text: String, speaker: String?, turn: UUID?) -> YapBriefItem? {
            let line = YapTurnIntentReader.line(text, limit: YapLocalVibesBuilder.highlightLength)
            let key = actionKey(meetingID: meetingID, text: line)
            guard !line.isEmpty, seen.insert(key).inserted else { return nil }
            return YapBriefItem(id: key, text: line, speaker: speaker, turnID: turn)
        }

        if !turns.isEmpty {
            for turn in turns {
                let intents = YapTurnIntentReader.intents(of: turn)
                // One place each: a decision that is also a promise is listed as the decision.
                let kind: YapTurnIntent? = intents.contains(.decision) ? .decision
                    : intents.contains(.action) ? .action
                    : intents.contains(.question) ? .question : nil
                if let kind, let line = item(turn.text, speaker: turn.speaker, turn: turn.id) {
                    switch kind {
                    case .decision: decisions.append(line)
                    case .action: actions.append(line)
                    case .question: questions.append(line)
                    }
                } else if kind == nil, turn.soundTags.contains(.focus) {
                    keyPoints.append(YapLocalVibesBuilder.line(turn.text, limit: YapLocalVibesBuilder.highlightLength))
                }
            }
        } else {
            for highlight in vibes?.highlights ?? [] {
                let tagged = taggedHighlight(highlight)
                let kind: YapTurnIntent?
                if let tagged {
                    kind = tagged.kind
                } else {
                    let intents = YapTurnIntentReader.intents(text: highlight)
                    kind = intents.contains(.decision) ? .decision
                        : intents.contains(.action) ? .action
                        : intents.contains(.question) ? .question : nil
                }
                guard let kind else {
                    keyPoints.append(highlight)
                    continue
                }
                // The same line sent twice is listed once.
                guard let line = item(tagged?.body ?? highlight, speaker: tagged?.speaker, turn: nil) else { continue }
                switch kind {
                case .decision: decisions.append(line)
                case .action: actions.append(line)
                case .question: questions.append(line)
                }
            }
        }

        let summary = vibes?.summary ?? overview(turns: turns, duration: duration, speakers: speakers, counts: (
            decisions.count, actions.count, questions.count
        ))
        return YapMeetingBrief(
            summary: summary,
            keyPoints: Array(keyPoints.prefix(briefItemLimit)),
            decisions: Array(decisions.prefix(briefItemLimit)),
            actions: Array(actions.prefix(briefItemLimit)),
            questions: Array(questions.prefix(briefItemLimit))
        )
    }

    /// A highlight as the Mac tags it: "Decision: Ship Friday", "Action (Maya): Send the
    /// deck", "Open Q: Who signs off?". `nil` for a highlight with no tag in front.
    static func taggedHighlight(_ highlight: String) -> (kind: YapTurnIntent, speaker: String?, body: String)? {
        let tags: [(label: String, kind: YapTurnIntent)] = [
            (YapWidgetBulletTag.decision.label, .decision),
            (YapWidgetBulletTag.action.label, .action),
            (YapWidgetBulletTag.openQuestion.label, .question),
        ]
        for tag in tags where highlight.hasPrefix(tag.label) {
            let rest = highlight.dropFirst(tag.label.count)
            if rest.hasPrefix(": ") {
                return (tag.kind, nil, String(rest.dropFirst(2)))
            }
            if rest.hasPrefix(" ("), let close = rest.range(of: "): ") {
                let speaker = rest[rest.index(rest.startIndex, offsetBy: 2)..<close.lowerBound]
                return (tag.kind, speaker.isEmpty ? nil : String(speaker), String(rest[close.upperBound...]))
            }
        }
        return nil
    }

    /// One plain sentence about a meeting that has no written summary: who, how long, and
    /// what came out of it. It counts; it does not paraphrase what anybody said.
    static func overview(
        turns: [YapTranscriptTurn],
        duration: Double,
        speakers: [String],
        counts: (decisions: Int, actions: Int, questions: Int)
    ) -> String? {
        guard !turns.isEmpty else { return nil }
        let who: String
        if let names = YapEditorialFormat.namedSpeakers(speakers, limit: 4) {
            // "You and 2 others": the ones told apart by their voices and not named yet.
            let unnamed = speakers.filter(YapSpeakerLabel.isGenerated).count
            who = unnamed > 0 ? "\(names) and \(YapEditorialFormat.count(unnamed, "other"))" : names
        } else {
            who = YapEditorialFormat.count(max(1, speakers.count), "speaker")
        }
        var sentence = "\(who) · \(YapEditorialFormat.compactDuration(duration)) · "
            + YapEditorialFormat.count(turns.count, "turn") + "."
        var outcomes: [String] = []
        if counts.decisions > 0 { outcomes.append(YapEditorialFormat.count(counts.decisions, "decision")) }
        if counts.actions > 0 { outcomes.append(YapEditorialFormat.count(counts.actions, "action item")) }
        if counts.questions > 0 { outcomes.append(YapEditorialFormat.count(counts.questions, "open question")) }
        if !outcomes.isEmpty {
            sentence += " It left " + list(outcomes) + "."
        }
        return sentence
    }

    private static func list(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        case 2: return "\(parts[0]) and \(parts[1])"
        default: return parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
        }
    }

    // MARK: Filter, Search, Days

    /// The Meetings list: no Ambient moments, the filter applied, and the search.
    public static func filtered(
        _ entries: [YapMeetingLibraryEntry],
        filter: YapMeetingLibraryFilter = .all,
        query: String = "",
        tags: (String) -> [String] = { _ in [] }
    ) -> [YapMeetingLibraryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            guard !entry.isAmbient else { return false }
            switch filter {
            case .all: break
            case .recordedHere: guard entry.source == .iphone else { return false }
            case .fromMac: guard entry.source == .mac else { return false }
            case .hasActions: guard !entry.brief.actions.isEmpty else { return false }
            }
            return needle.isEmpty || matches(entry, needle) || (!entry.isLocked && tagged(tags(entry.id), needle) != nil)
        }
    }

    /// Title, summary, highlights, speakers, notes and every turn of the transcript.
    public static func matches(_ entry: YapMeetingLibraryEntry, _ needle: String) -> Bool {
        func has(_ text: String?) -> Bool {
            text?.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        if has(entry.title) { return true }
        // A locked meeting is found by its title and nothing else.
        guard !entry.isLocked else { return false }
        if has(entry.brief.summary) || has(entry.notes) { return true }
        if (entry.vibes?.highlights ?? []).contains(where: has) { return true }
        if entry.speakers.contains(where: has) { return true }
        return entry.turns.contains { has($0.text) }
    }

    /// The first of a meeting's tags (`YapShelfTags.words`) that has what is searched for.
    public static func tagged(_ tags: [String], _ query: String) -> String? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        return tags.first { $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// The first line of what matched, when it was not the title: shown under the row.
    public static func snippet(_ entry: YapMeetingLibraryEntry, for query: String) -> String? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !entry.isLocked else { return nil }
        func has(_ text: String) -> Bool {
            text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        if has(entry.title) { return nil }
        if let turn = entry.turns.first(where: { has($0.text) }) {
            return YapLocalVibesBuilder.line("\(turn.speaker): \(turn.text)", limit: 140)
        }
        if let highlight = (entry.vibes?.highlights ?? []).first(where: has) {
            return YapLocalVibesBuilder.line(highlight, limit: 140)
        }
        if let summary = entry.brief.summary, has(summary) {
            return YapLocalVibesBuilder.line(summary, limit: 140)
        }
        if has(entry.notes) {
            return YapLocalVibesBuilder.line(entry.notes, limit: 140)
        }
        return nil
    }

    /// Entries grouped by the day they started, newest day first.
    public static func days(
        _ entries: [YapMeetingLibraryEntry],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [YapMeetingLibraryDay] {
        var order: [String] = []
        var groups: [String: [YapMeetingLibraryEntry]] = [:]
        for entry in entries {
            let key = YapVibesDates.dayKey(for: entry.startedAt, calendar: calendar)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(entry)
        }
        return order.map { key in
            YapMeetingLibraryDay(key: key, label: dayLabel(key, now: now, calendar: calendar), entries: groups[key] ?? [])
        }
    }

    /// "Today", "Yesterday", or "Mon, Dec 8".
    public static func dayLabel(_ key: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        if key == YapVibesDates.dayKey(for: now, calendar: calendar) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           key == YapVibesDates.dayKey(for: yesterday, calendar: calendar) {
            return "Yesterday"
        }
        guard let date = YapVibesDates.date(fromDayKey: key, calendar: calendar) else { return key }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE, MMM d"
        return formatter.string(from: date)
    }

    /// The turn a mark points at: the last one that had started by then.
    ///
    /// A mark made while somebody was talking sits at the start of their turn, worked out
    /// before the turn was written down. The two can differ by a buffer of audio, and both
    /// are stored in whole seconds, so it is given the turn that starts nearest to it.
    public static func turn(for bookmark: YapMomentBookmark, in turns: [YapTranscriptTurn]) -> YapTranscriptTurn? {
        if bookmark.isSnapped {
            func distance(_ turn: YapTranscriptTurn) -> TimeInterval {
                abs(turn.timestamp.timeIntervalSince(bookmark.timestamp))
            }
            if let nearest = turns.min(by: { distance($0) < distance($1) }), distance(nearest) <= 1 {
                return nearest
            }
        }
        return turns.last { $0.timestamp <= bookmark.timestamp } ?? turns.first
    }
}
