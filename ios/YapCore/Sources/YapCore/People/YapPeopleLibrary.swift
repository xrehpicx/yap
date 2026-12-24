import Foundation

/// A person as People & Voices shows them.
public struct YapPersonSummary: Equatable, Identifiable, Sendable, YapPrivateContent {
    public struct Conversation: Equatable, Identifiable, Sendable {
        public var id: UUID
        public var title: String
        public var at: Date
        /// Their share of the words, 0 to 1.
        public var talkShare: Double
        public var turnCount: Int
    }

    /// The voiceprint's id, or "name:" and a number made from the name of somebody known by name
    /// only. It does not say who they are: it is kept in places that outlast a lock.
    public var id: String
    public var name: String
    public var isYou: Bool
    public var strength: YapVoiceStrength
    /// Newest first.
    public var conversations: [Conversation]
    public var record: YapRecognitionRecord
    /// What they were heard talking about, from their voiceprint.
    public var topics: [String]
    /// The contact they are, when the user said so.
    public var linkedYapperID: String?

    public var profileID: String? { id.hasPrefix(YapPeopleLibrary.nameOnlyPrefix) ? nil : id }
    public var lastHeard: Date? { conversations.first?.at }
}

/// What a card shows of one voice.
public struct YapVoiceDetail: Equatable, Sendable, YapPrivateContent {
    public var id: String
    public var conversationID: UUID
    public var conversationTitle: String
    public var heardAt: Date
    /// The longest turns first: which one to play, and what to read when there is no audio.
    public var turnIDs: [UUID]
    public var quotes: [String]
}

/// People & Voices as it is now.
public struct YapPeopleContents: Equatable, Sendable, YapPrivateContent {
    public var you: YapPersonSummary?
    public var people: [YapPersonSummary] = []
    public var cards: [YapVoiceGroup] = []
    public var details: [String: YapVoiceDetail] = [:]
    public var recentUnnamedTurns = 0
    public var reminder = YapSortReminderState()
    /// The user has asked Yap to remember voices.
    public var remembersVoices = false

    public init() {}

    public var choices: [YapVoiceCandidate] { people.map { YapVoiceCandidate(personID: $0.id, name: $0.name, score: 0) } }

    public func details(of card: YapVoiceGroup) -> [YapVoiceDetail] { card.voices.compactMap { details[$0.id] } }
}

public enum YapPeopleError: Error, Equatable, Sendable {
    /// Privacy Lock is on. Nothing was read or changed.
    case locked
    case emptyName
    /// The voice has a name by now, or its meeting is gone.
    case changed
}

/// How an answer is taken back.
public struct YapSortReceipt: Equatable, Sendable, YapPrivateContent {
    struct Lesson: Equatable, Sendable {
        var before: YapVoiceprintProfile?
        var after: YapVoiceprintProfile
    }

    /// What each turn was called before.
    var labels: [UUID: String] = [:]
    var given: String?
    var verdicts: [String: YapVoiceVerdict?] = [:]
    var answers: [String: YapRecognitionAnswer?] = [:]
    /// None or one: a card names one person.
    var lessons: [Lesson] = []
    var taught: [Set<UUID>] = []
}

/// The people and voices of the meetings recorded on this iPhone, put together from the turns, the
/// voiceprints and `YapPeopleStore`. While Privacy Lock is on it reads nothing and changes nothing.
///
/// Turns are read and written in one step each: call it where the app writes its turns, the main
/// thread.
public final class YapPeopleLibrary {
    static let nameOnlyPrefix = "name:"
    /// What the user is called in a transcript.
    public static let selfName = "You"

    private let store: YapSharedStore
    public let voiceprints: YapVoiceprintStore
    public let memory: YapPeopleStore
    private let isLocked: () -> Bool
    /// Voices of meetings that ended while the iPhone was locked, when no file of voices can be
    /// opened. Kept in memory only, until it is unlocked.
    private var waiting: [YapHeardVoice] = []
    private static let waitingLimit = 60

    public init(
        store: YapSharedStore, voiceprints: YapVoiceprintStore, memory: YapPeopleStore, isLocked: @escaping () -> Bool
    ) {
        self.store = store
        self.voiceprints = voiceprints
        self.memory = memory
        self.isLocked = isLocked
    }

    /// `<meeting>:<speaker 2>`.
    static func voiceID(_ meeting: UUID, _ label: String) -> String {
        "\(meeting.uuidString.lowercased()):\(YapSpeakerPalette.normalized(label))"
    }

    private static func conversation(of voiceID: String) -> UUID? { UUID(uuidString: String(voiceID.prefix(36))) }

    /// Forgets what was read into memory.
    public func releaseMemory() {
        waiting = []
        voiceprints.releaseMemory()
        memory.releaseMemory()
    }

    // MARK: Reading

    private struct Speaker {
        var meeting: UUID
        var label: String
        var turns: [YapTranscriptTurn] = []
        var words = 0
    }

    private static func speakers(in turns: [YapTranscriptTurn]) -> [Speaker] {
        var speakers: [String: Speaker] = [:]
        for turn in turns where turn.origin != .mac && turn.duplicateOfTurnID == nil {
            guard let meeting = turn.sessionId else { continue }
            let id = voiceID(meeting, turn.speaker)
            speakers[id, default: Speaker(meeting: meeting, label: turn.speaker)].turns.append(turn)
            speakers[id]?.words += YapLocalVibesBuilder.wordCount(turn.text)
        }
        return speakers.sorted { $0.key < $1.key }.map(\.value)
    }

    /// Voices are told apart by the turns that were theirs, so one is found again whatever its
    /// speaker is called by now.
    private static func heard(_ speaker: Speaker, in voices: [YapHeardVoice]) -> YapHeardVoice? {
        let turns = Set(speaker.turns.map(\.id))
        return voices.filter { $0.conversationID == speaker.meeting }
            .map { (voice: $0, shared: $0.turnIDs.filter(turns.contains).count) }
            .filter { $0.shared * 2 > $0.voice.turnIDs.count }
            .max { $0.shared < $1.shared }?.voice
    }

    private static func seconds(_ speaker: Speaker, _ heard: YapHeardVoice?) -> Double {
        // Without a voice kept, how long somebody spoke is judged by what they said.
        heard?.speechSeconds ?? Double(speaker.words) / YapLocalVibesBuilder.wordsPerSecond
    }

    /// - Parameter recording: the meeting being recorded, whose speakers are not settled yet.
    public func contents(recording: UUID? = nil, now: Date = Date()) -> YapPeopleContents {
        var contents = YapPeopleContents()
        guard !isLocked() else { return contents }
        deleteLeftoverVoices()
        var kept = (try? memory.load()) ?? YapPeopleStore.Content()
        contents.reminder = kept.reminder
        contents.remembersVoices = voiceprints.isOptedIn
        // Not remembered, not used, whatever may still be on disk.
        if !contents.remembersVoices { kept.voices = [] }
        let profiles = contents.remembersVoices ? voiceprints.profiles(privacyLockEnabled: false) : []
        let sessions = Dictionary(store.loadMeetings().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let speakers = Self.speakers(in: store.loadTurns()).filter { $0.meeting != recording && sessions[$0.meeting] != nil }
        let words = Dictionary(grouping: speakers, by: \.meeting).mapValues { $0.reduce(0) { $0 + $1.words } }

        var unsorted: [YapUnsortedVoice] = []
        var conversations: [String: (name: String, list: [YapPersonSummary.Conversation])] = [:]
        for speaker in speakers {
            guard let session = sessions[speaker.meeting], let first = speaker.turns.first else { continue }
            let id = Self.voiceID(speaker.meeting, speaker.label)
            guard YapSpeakerLabel.isGenerated(speaker.label) else {
                let key = YapSpeakerPalette.isYou(speaker.label) ? "you" : YapVoiceprintProfile.nameKey(speaker.label)
                conversations[key, default: (speaker.label, [])].list.append(.init(
                    id: speaker.meeting, title: session.title, at: session.startedAt,
                    talkShare: Double(speaker.words) / Double(max(1, words[speaker.meeting] ?? 0)), turnCount: speaker.turns.count
                ))
                continue
            }
            // "Speaker" alone is what a turn is called when nobody was told apart.
            guard YapSpeakerPalette.normalized(speaker.label) != YapSpeakerPalette.normalized(YapSpeakerLabel.unknown) else { continue }
            let heard = Self.heard(speaker, in: kept.voices)
            let verdict = kept.verdicts[id]
            // Only the speaker model's voices can be held against another conversation's.
            let vector = heard?.engine == .neural ? heard?.vector : nil
            unsorted.append(YapUnsortedVoice(
                id: id, conversationID: speaker.meeting.uuidString, heardAt: first.timestamp,
                speechSeconds: Self.seconds(speaker, heard), turnCount: speaker.turns.count, vector: vector,
                space: vector == nil ? nil : YapVoiceprintMath.modelVersion,
                candidates: vector.map { Self.candidates($0, profiles) } ?? [], skips: verdict?.skips ?? 0,
                isNotAPerson: verdict?.isNotAPerson ?? false
            ))
            let longest = speaker.turns.sorted {
                let a = YapLocalVibesBuilder.wordCount($0.text), b = YapLocalVibesBuilder.wordCount($1.text)
                return a != b ? a > b : $0.timestamp < $1.timestamp
            }
            contents.details[id] = YapVoiceDetail(
                id: id, conversationID: speaker.meeting, conversationTitle: session.title, heardAt: first.timestamp,
                turnIDs: longest.prefix(3).map(\.id), quotes: longest.prefix(3).map(\.text)
            )
        }

        contents.cards = YapQuickSort.cards(unsorted)
        let shown = Set(contents.cards.flatMap(\.voices).map(\.id))
        contents.details = contents.details.filter { shown.contains($0.key) }
        let since = now.addingTimeInterval(-YapSortReminder.turnWindow)
        contents.recentUnnamedTurns = contents.cards.flatMap(\.voices).filter { $0.heardAt >= since }.reduce(0) { $0 + $1.turnCount }

        func summary(_ id: String, _ name: String, _ key: String, _ profile: YapVoiceprintProfile?) -> YapPersonSummary {
            YapPersonSummary(
                id: id, name: name, isYou: key == "you", strength: YapVoiceStrength(samples: profile?.sampleCount ?? 0),
                conversations: (conversations[key]?.list ?? []).sorted { ($0.at, $0.id.uuidString) > ($1.at, $1.id.uuidString) },
                record: YapRecognitionRecord(
                    answers: kept.answers.values.filter { $0.personID == id }.sorted { $0.at < $1.at }.map(\.wasRight)
                ),
                topics: profile?.heardTopics ?? [], linkedYapperID: profile?.linkedYapperID
            )
        }
        var seen = Set<String>()
        for profile in profiles {
            let isYou = YapSpeakerPalette.isYou(profile.displayName)
            let key = isYou ? "you" : YapVoiceprintProfile.nameKey(profile.displayName)
            seen.insert(key)
            let person = summary(profile.id, profile.displayName, key, profile)
            if isYou { contents.you = person } else { contents.people.append(person) }
        }
        for (key, found) in conversations where !seen.contains(key) {
            let person = summary(Self.nameOnlyPrefix + YapVoiceprintProfile.opaqueID(key), found.name, key, nil)
            if key == "you" { contents.you = person } else { contents.people.append(person) }
        }
        contents.people.sort { a, b in
            let first = a.lastHeard ?? .distantPast, second = b.lastHeard ?? .distantPast
            return first != second ? first > second : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return contents
    }

    /// Voices that outlasted Remember Voices, as when the iPhone was switched off halfway.
    private func deleteLeftoverVoices() {
        guard voiceprints.isKnownOptedOut, (try? memory.load().voices.isEmpty) == false else { return }
        try? memory.forgetVoices()
    }

    /// Whose voice this is, for somebody who asked Yap to remember voices, and when it is clear.
    /// Nothing is learned from it, and nothing written down.
    public func recognize(_ vector: [Float]) -> String? {
        guard !isLocked() else { return nil }
        return voiceprints.match(vector, privacyLockEnabled: false).match?.label
    }

    private static func candidates(_ vector: [Float], _ profiles: [YapVoiceprintProfile]) -> [YapVoiceCandidate] {
        profiles.compactMap { profile in
            guard let score = YapVoiceprintMath.cosine(vector, profile.centroid), score > 0 else { return nil }
            return YapVoiceCandidate(
                personID: profile.id, name: profile.displayName, score: Double(score), isSelf: YapSpeakerPalette.isYou(profile.displayName)
            )
        }
    }

    /// One meeting's turns, oldest first: to find where in its audio one of them is.
    public func turns(of meeting: UUID) -> [YapTranscriptTurn] {
        isLocked() ? [] : store.loadTurns().filter { $0.sessionId == meeting }.sorted { $0.timestamp < $1.timestamp }
    }

    /// New voices of one meeting that can be sorted.
    public func newVoices(in meeting: UUID, contents: YapPeopleContents) -> Int {
        contents.cards.flatMap(\.voices).filter { $0.conversationID == meeting.uuidString && $0.skips == 0 }.count
    }

    /// Files an earlier Yap wrote could be opened while the iPhone is locked. This closes them, also
    /// when nobody asks for what is in them. With Privacy Lock on too: nothing is read.
    public func protectFiles() {
        try? voiceprints.protectFile()
        try? memory.protectFile()
    }

    // MARK: After a meeting

    /// Keeps what a saved meeting's speakers sounded like, for somebody who opted in, and names
    /// those Yap is sure of. Returns how many turns got a name.
    ///
    /// While Privacy Lock is on nothing is read, compared or kept: those voices are forgotten, and
    /// the meeting can still be sorted by what was said in it.
    @discardableResult
    public func remember(_ voices: [YapHeardVoice], now: Date = Date()) throws -> Int {
        guard !isLocked(), !voices.isEmpty else { return 0 }
        do {
            if let problem = voiceprints.storageProblem { throw problem }
            guard voiceprints.isOptedIn else { return 0 }
            _ = try memory.load()
        } catch {
            // A damaged file will not get better. One that is only shut is asked again by
            // `rememberWaiting`, also whether the user wants any of this kept.
            let isShut = error as? YapVoiceprintError == .storageUnavailable || error is YapPrivateFolder.Problem
            if isShut { waiting = (waiting + voices).suffix(Self.waitingLimit) }
            throw error
        }
        var voices = voices
        var renames: [(voice: YapHeardVoice, name: String)] = []
        for index in voices.indices where voices[index].engine == .neural && voices[index].speechSeconds >= YapQuickSort.minimumSeconds {
            guard let match = voiceprints.match(voices[index].vector, privacyLockEnabled: false).match else { continue }
            voices[index].recognizedAs = match.profileID
            renames.append((voices[index], YapSpeakerPalette.isYou(match.label) ? Self.selfName : match.label))
        }
        // Two speakers of one meeting are not both the same person: they were told apart. Better
        // neither than the wrong one.
        let names = Dictionary(grouping: renames, by: \.name)
        renames.removeAll { (names[$0.name]?.count ?? 0) > 1 }

        var turns = store.loadTurns()
        var changed = 0
        var named = Set<[UUID]>()
        for rename in renames {
            let ids = Set(rename.voice.turnIDs)
            // Somebody the user has named already is who they said.
            let theirs = turns.filter { ids.contains($0.id) }
            guard !theirs.isEmpty, theirs.allSatisfy({ YapSpeakerLabel.isGenerated($0.speaker) }) else { continue }
            let meeting = theirs[0].sessionId
            guard !turns.contains(where: {
                $0.sessionId == meeting && YapSpeakerPalette.normalized($0.speaker) == YapSpeakerPalette.normalized(rename.name)
            }) else { continue }
            named.insert(rename.voice.turnIDs)
            for index in turns.indices where ids.contains(turns[index].id) {
                turns[index].speaker = rename.name
                changed += 1
            }
        }
        for index in voices.indices where !named.contains(voices[index].turnIDs) { voices[index].recognizedAs = nil }
        try memory.change { content in
            let meetings = Set(voices.compactMap(\.conversationID))
            content.voices.removeAll { $0.conversationID.map(meetings.contains) == true }
            content.voices += voices
        }
        if changed > 0 { store.saveTurns(turns) }
        return changed
    }

    /// The iPhone is unlocked: what could not be kept before is kept now. Returns how many turns
    /// got a name.
    @discardableResult
    public func rememberWaiting(now: Date = Date()) throws -> Int {
        guard !isLocked(), !waiting.isEmpty else { return 0 }
        let voices = waiting
        waiting = []
        return try remember(voices, now: now)
    }

    /// The meeting was deleted: so is what its voices sounded like. What the user had it teach stays
    /// with that person, and no longer says where it is from.
    ///
    /// Also while Privacy Lock is on: deleting is not put off. Nothing is held on to then.
    public func forget(meeting: UUID) throws {
        defer { if isLocked() { releaseMemory() } }
        waiting.removeAll { $0.conversationID == meeting }
        try memory.change { content in
            content.voices.removeAll { $0.conversationID == meeting && $0.taughtTo == nil }
            for index in content.voices.indices where content.voices[index].conversationID == meeting {
                content.voices[index].conversationID = nil
                content.voices[index].turnIDs = []
            }
            let prefix = meeting.uuidString.lowercased() + ":"
            content.verdicts = content.verdicts.filter { !$0.key.hasPrefix(prefix) }
            content.answers = content.answers.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    /// Lets go of voices whose turns are all gone, as after Clear Timeline: there is nothing left to
    /// ask about them. What the user had them teach stays with that person.
    public func removeOrphans() throws {
        defer { if isLocked() { releaseMemory() } }
        let turns = Set(store.loadTurns().map(\.id))
        try memory.change { content in
            content.voices.removeAll { $0.taughtTo == nil && turns.isDisjoint(with: $0.turnIDs) }
        }
    }

    /// The user named a speaker on the meeting's own page: that teaches as much as a card does.
    /// Called after the turns have the name.
    public func noteNamed(meeting: UUID, from old: String, to name: String, now: Date = Date()) throws {
        guard !isLocked(), voiceprints.isOptedIn else { return }
        let turns = store.loadTurns().filter { $0.sessionId == meeting }
        let speaker = Speaker(meeting: meeting, label: name, turns: turns.filter {
            YapSpeakerPalette.normalized($0.speaker) == YapSpeakerPalette.normalized(name)
        })
        guard !speaker.turns.isEmpty, let heard = Self.heard(speaker, in: try memory.load().voices) else { return }
        if let known = heard.recognizedAs {
            let id = Self.voiceID(meeting, old), isRight = voiceprints.displayName(for: known, privacyLockEnabled: false)
                .map { YapSpeakerPalette.normalized($0) == YapSpeakerPalette.normalized(name) } ?? false
            try memory.change { $0.answers[id] = YapRecognitionAnswer(personID: known, wasRight: isRight, at: now) }
        }
        _ = try teach([heard], name: name, now: now)
    }

    // MARK: Answering

    /// Names every voice of a card.
    ///
    /// - Parameter heard: the voices the user has listened to. Only those can strengthen a
    ///   voiceprint: a name given on what was read, or for a voice that merely sounds alike,
    ///   names the turns and teaches nothing.
    public func name(_ card: YapVoiceGroup, _ typed: String, heard: Set<String>, now: Date = Date()) throws -> YapSortReceipt {
        guard !isLocked() else { throw YapPeopleError.locked }
        guard let cleaned = YapSpeakerLabel.cleaned(typed), !YapSpeakerLabel.isGenerated(cleaned) else { throw YapPeopleError.emptyName }
        let isMe = YapSpeakerPalette.isYou(cleaned)
        // As the person is spelled already.
        let known = voiceprints.profiles(privacyLockEnabled: false).map(\.displayName)
        let name = isMe ? Self.selfName : known.first {
            YapVoiceprintProfile.nameKey($0) == YapVoiceprintProfile.nameKey(cleaned)
        } ?? cleaned

        var receipt = YapSortReceipt(given: name)
        let ids = Set(card.voices.map(\.id))
        let before = store.loadTurns()
        var turns = before
        for index in turns.indices {
            guard let meeting = turns[index].sessionId, turns[index].origin != .mac,
                  ids.contains(Self.voiceID(meeting, turns[index].speaker)) else { continue }
            receipt.labels[turns[index].id] = turns[index].speaker
            turns[index].speaker = name
        }
        guard Set(before.filter { receipt.labels[$0.id] != nil }.compactMap { turn in
            turn.sessionId.map { Self.voiceID($0, turn.speaker) }
        }) == ids else { throw YapPeopleError.changed }
        store.saveTurns(turns)

        do {
            let named = Self.speakers(in: before).filter { heard.contains(Self.voiceID($0.meeting, $0.label)) && ids.contains(Self.voiceID($0.meeting, $0.label)) }
            let voices = try memory.load().voices
            let lesson = try teach(named.compactMap { Self.heard($0, in: voices) }, name: name, now: now)
            receipt.lessons = lesson.lessons
            receipt.taught = lesson.taught
            try answer(card, with: name, now: now, &receipt)
        } catch {
            try? undo(receipt, now: now)
            throw error
        }
        return receipt
    }

    /// Adds clean voices to a person's voiceprint. Not opted in, or not clean: nothing, and no
    /// error, since the turns have their name either way.
    private func teach(_ voices: [YapHeardVoice], name: String, now: Date) throws -> (lessons: [YapSortReceipt.Lesson], taught: [Set<UUID>]) {
        guard voiceprints.isOptedIn else { return ([], []) }
        var lessons: [YapSortReceipt.Lesson] = [], taught: [Set<UUID>: String] = [:]
        for voice in voices where voice.engine == .neural && voice.taughtTo == nil && voice.speechSeconds >= YapQuickSort.minimumSeconds {
            let before = voiceprints.profiles(privacyLockEnabled: false).first {
                YapVoiceprintProfile.nameKey($0.displayName) == YapVoiceprintProfile.nameKey(name)
            }
            // The first voice of the user's own has to come from the user, who reads a sentence.
            if YapSpeakerPalette.isYou(name), before == nil { continue }
            switch try voiceprints.confirm(name: name, embedding: voice.vector, now: now) {
            case .created(let profile), .updated(let profile):
                // One lesson, however many voices the card had.
                lessons = [.init(before: lessons.isEmpty ? before : lessons[0].before, after: voiceprints.profile(id: profile.id) ?? profile)]
                taught[Set(voice.turnIDs)] = profile.id
            case .keptOut: continue
            }
        }
        if !taught.isEmpty {
            try memory.change { content in
                for index in content.voices.indices {
                    if let id = taught[Set(content.voices[index].turnIDs)] { content.voices[index].taughtTo = id }
                }
            }
        }
        return (lessons, Array(taught.keys))
    }

    public func markNotAPerson(_ card: YapVoiceGroup, now: Date = Date()) throws -> YapSortReceipt {
        var receipt = try judge(card, now: now) { $0.isNotAPerson = true }
        try answer(card, with: nil, now: now, &receipt)
        return receipt
    }

    /// "Not sure". Said twice, the voice is parked.
    public func skip(_ card: YapVoiceGroup, now: Date = Date()) throws -> YapSortReceipt {
        try judge(card, now: now) { $0.skips += 1 }
    }

    private func judge(_ card: YapVoiceGroup, now: Date, _ change: (inout YapVoiceVerdict) -> Void) throws -> YapSortReceipt {
        guard !isLocked() else { throw YapPeopleError.locked }
        return try memory.change { content in
            var receipt = YapSortReceipt()
            for voice in card.voices {
                receipt.verdicts[voice.id] = .some(content.verdicts[voice.id])
                var verdict = content.verdicts[voice.id] ?? YapVoiceVerdict(at: now)
                verdict.at = now
                change(&verdict)
                content.verdicts[voice.id] = verdict
            }
            return receipt
        }
    }

    /// Notes whether the card's guess was right.
    private func answer(_ card: YapVoiceGroup, with name: String?, now: Date, _ receipt: inout YapSortReceipt) throws {
        guard let guess = card.suggestion else { return }
        let isRight = name.map { YapVoiceprintProfile.nameKey($0) == YapVoiceprintProfile.nameKey(guess.name) } ?? false
        receipt.answers = try memory.change { content in
            var before: [String: YapRecognitionAnswer?] = [:]
            for voice in card.voices {
                before[voice.id] = .some(content.answers[voice.id])
                content.answers[voice.id] = YapRecognitionAnswer(personID: guess.personID, wasRight: isRight, at: now)
            }
            return before
        }
    }

    /// Takes an answer back. A turn that has been called something else since stays that.
    public func undo(_ receipt: YapSortReceipt, now: Date = Date()) throws {
        guard !isLocked() else { throw YapPeopleError.locked }
        if !receipt.labels.isEmpty {
            store.saveTurns(store.loadTurns().map { turn in
                guard let old = receipt.labels[turn.id], turn.speaker == receipt.given else { return turn }
                var back = turn
                back.speaker = old
                return back
            })
        }
        let forgotten = Set(receipt.taught)
        let (left, holders) = try memory.change { content -> ([YapHeardVoice], Set<String>) in
            var holders = Set<String>()
            for index in content.voices.indices where forgotten.contains(Set(content.voices[index].turnIDs)) {
                if let holder = content.voices[index].taughtTo { holders.insert(holder) }
                content.voices[index].taughtTo = nil
            }
            for (id, verdict) in receipt.verdicts { content.verdicts[id] = verdict }
            for (id, answer) in receipt.answers { content.answers[id] = answer }
            return (content.voices, holders)
        }
        for lesson in receipt.lessons.reversed() where try !voiceprints.restore(lesson.before, insteadOf: lesson.after, now: now) {
            // More was learned since, or they were merged into somebody: the voiceprint that has
            // the voice now is made again from what is still theirs.
            for id in holders.union([lesson.after.id]).sorted() { try relearn(id, from: left, now: now) }
        }
    }

    /// Makes a person's voiceprint again from the voices of `voices` that taught it.
    private func relearn(_ id: String, from voices: [YapHeardVoice], splitting: Bool = false, now: Date) throws {
        let ids = voiceprints.identities(of: id)
        try voiceprints.relearn(id: id, from: voices.filter { $0.taughtTo.map(ids.contains) == true }.map(\.vector), splitting: splitting, now: now)
    }

    // MARK: People

    /// Ten seconds of the user's own voice, recorded to be remembered. Keeping them is what turns
    /// Remember Voices on: a recording that was called off, or is not kept, leaves it as it was.
    public func boost(_ vector: [Float], speechSeconds: Double, now: Date = Date()) throws -> YapVoiceprintConfirmation {
        guard !isLocked() else { throw YapPeopleError.locked }
        let wasOff = voiceprints.isKnownOptedOut, hadOptedOut = voiceprints.hasOptedOut
        if wasOff { try memory.forgetVoices() }
        let before = voiceprints.profiles(privacyLockEnabled: false).first { YapSpeakerPalette.isYou($0.displayName) }
        let result = try voiceprints.confirm(name: Self.selfName, embedding: vector, optingIn: true, now: now)
        if case .keptOut = result { return result }
        do {
            try memory.change { content in
                content.voices.append(YapHeardVoice(
                    conversationID: nil, turnIDs: [], engine: .neural, vector: vector, speechSeconds: speechSeconds, heardAt: now,
                    taughtTo: result.profile.id
                ))
            }
        } catch {
            if wasOff {
                try? voiceprints.takeBackOptIn(hadOptedOut: hadOptedOut)
            } else {
                _ = try? voiceprints.restore(before, insteadOf: voiceprints.profile(id: result.profile.id) ?? result.profile, now: now)
            }
            throw error
        }
        return result
    }

    /// The user says that two people are one: the turns of `person` are `other`'s from now on.
    public func merge(_ person: YapPersonSummary, into other: YapPersonSummary) throws {
        guard !isLocked() else { throw YapPeopleError.locked }
        guard person.id != other.id, !person.isYou, !other.isYou else { throw YapPeopleError.changed }
        switch (person.profileID, other.profileID) {
        case (let dropped?, let kept?): try voiceprints.merge(dropped, into: kept)
        case (let kept?, nil): try voiceprints.rename(id: kept, to: other.name)
        default: break
        }
        let kept = other.profileID ?? person.profileID
        try memory.change { content in
            for index in content.voices.indices where content.voices[index].taughtTo == person.id { content.voices[index].taughtTo = kept }
            for index in content.voices.indices where content.voices[index].recognizedAs == person.id { content.voices[index].recognizedAs = kept }
            for (id, answer) in content.answers where answer.personID == person.id { content.answers[id]?.personID = kept ?? other.id }
        }
        rename(person.name, to: other.name, in: nil)
    }

    /// These conversations were not this person. Their voices are taken out of the voiceprint and
    /// are unsorted again.
    public func split(_ person: YapPersonSummary, conversations: Set<UUID>, now: Date = Date()) throws {
        guard !isLocked() else { throw YapPeopleError.locked }
        // The voice first and the names last: when a file cannot be written, the conversations are
        // still this person's, and can be split off again.
        if let id = person.profileID {
            let ids = voiceprints.identities(of: id)
            func isTakenOut(_ voice: YapHeardVoice) -> Bool { voice.conversationID.map(conversations.contains) == true }
            let voices = try memory.load().voices
            if voices.contains(where: { isTakenOut($0) && $0.taughtTo.map(ids.contains) == true }) {
                try relearn(id, from: voices.filter { !isTakenOut($0) }, splitting: true, now: now)
            }
            try memory.change { content in
                for index in content.voices.indices where isTakenOut(content.voices[index]) {
                    if content.voices[index].taughtTo.map(ids.contains) == true { content.voices[index].taughtTo = nil }
                    if content.voices[index].recognizedAs.map(ids.contains) == true { content.voices[index].recognizedAs = nil }
                }
            }
        }
        var turns = store.loadTurns()
        for meeting in conversations {
            let taken = Set(turns.filter { $0.sessionId == meeting }.map { YapSpeakerPalette.normalized($0.speaker) })
            let free = (0...).lazy.map(YapSpeakerLabel.generated).first { !taken.contains(YapSpeakerPalette.normalized($0)) }
            for index in turns.indices where turns[index].sessionId == meeting && isNamed(turns[index], person) {
                turns[index].speaker = free ?? YapSpeakerLabel.generated(0)
            }
        }
        store.saveTurns(turns)
    }

    /// Deletes what Yap knows of a voice. The names in the transcripts stay.
    public func forget(_ person: YapPersonSummary) throws {
        guard let id = person.profileID else { return }
        // The clips it was made from first: from those it could be made again.
        try forgetHeard(of: voiceprints.identities(of: id))
        try voiceprints.delete(id: id)
    }

    private func forgetHeard(of ids: Set<String>) throws {
        try memory.change { content in
            content.voices.removeAll { $0.taughtTo.map(ids.contains) == true }
            for index in content.voices.indices where content.voices[index].recognizedAs.map(ids.contains) == true {
                content.voices[index].recognizedAs = nil
            }
            content.answers = content.answers.filter { !ids.contains($0.value.personID) }
        }
    }

    /// Every id a person's voice came under, on this iPhone and on any Mac.
    public func voiceIDs(of person: YapPersonSummary) -> Set<String> {
        person.profileID.map { voiceprints.profile(id: $0)?.origins ?? [$0] } ?? []
    }

    /// Takes in the voices a paired Mac answered with. `nil`, and nothing changed, when the user has
    /// turned Remember Voices off, or never turned it on and the Mac has none.
    ///
    /// - Parameter willChange: writes the receipt. When it throws nothing is changed, and the next
    ///   sync is offered the same again.
    func take(
        _ answer: [YapVoiceprintSyncRecord], from mac: String, sent: Set<String>,
        willChange: (YapVoiceprintStore.MacChange) throws -> Void
    ) throws -> YapVoiceprintStore.MacChange? {
        guard !isLocked() else { throw YapPeopleError.locked }
        guard let change = try voiceprints.change(from: mac, answer: answer, sent: sent) else { return nil }
        guard !change.isEmpty else { return change }
        if change.changesPeople { try willChange(change) }
        guard !isLocked() else { throw YapPeopleError.locked }
        // Not what may be left of the last time.
        if change.optsIn { try memory.forgetVoices() }
        if !change.removed.isEmpty { try forgetHeard(of: change.removed.reduce(into: []) { $0.formUnion($1.origins) }) }
        guard try voiceprints.commit(change) else { throw YapPeopleError.changed }
        return change
    }

    /// Says which contact a person is, or that they are none. Only somebody whose voice is known can be:
    /// a name in a transcript is not a person yet.
    public func link(_ person: YapPersonSummary, toYapperID yapperID: String?, known: [String] = []) throws {
        guard !isLocked() else { throw YapPeopleError.locked }
        guard let id = person.profileID else { throw YapPeopleError.changed }
        try voiceprints.link(id: id, toYapperID: yapperID, known: known)
    }

    /// Every id a person's voice goes by, their own first: what the contact book says of them.
    public func linkIDs(of person: YapPersonSummary) -> [String] {
        guard let id = person.profileID else { return [] }
        return [id] + voiceIDs(of: person).subtracting([id]).sorted()
    }

    /// The voices as the contact book is held against them (`YapperBook.voiceLinks`). None while Privacy
    /// Lock is on, or while voices are not remembered.
    public func linkedVoices() -> [YapperLinkedVoice] {
        guard !isLocked(), voiceprints.isOptedIn else { return [] }
        return voiceprints.profiles(privacyLockEnabled: false).filter { !YapSpeakerPalette.isYou($0.displayName) }.map { profile in
            YapperLinkedVoice(
                key: profile.id, ids: [profile.id] + profile.origins.subtracting([profile.id]).sorted(), linked: profile.linkedYapperID)
        }
    }

    /// Does what the contact book says of who is who. Whether anything was changed.
    @discardableResult
    public func apply(_ plan: YapperVoiceLinkPlan) throws -> Bool {
        guard !isLocked() else { throw YapPeopleError.locked }
        for id in plan.unlink.sorted() { try voiceprints.link(id: id, toYapperID: nil) }
        // A contact is one person: whoever else was them no longer is.
        for (id, contact) in plan.link.sorted(by: { $0.key < $1.key }) { try voiceprints.link(id: id, toYapperID: contact, known: [contact]) }
        return !plan.unlink.isEmpty || !plan.link.isEmpty
    }

    /// Turns remembering voices on, or off: then every voice is deleted from this iPhone, and none
    /// from a paired Mac.
    ///
    /// Off, the voices heard in meetings go before the switch does. When that fails the switch is
    /// still on, which is the truth, and turning it off can be tried again.
    public func setRemembersVoices(_ on: Bool) throws {
        if on {
            // Not what may be left of the last time.
            if voiceprints.isKnownOptedOut { try memory.forgetVoices() }
            return try voiceprints.optIn()
        }
        try memory.forgetVoices()
        try voiceprints.optOut()
    }

    private func isNamed(_ turn: YapTranscriptTurn, _ person: YapPersonSummary) -> Bool {
        turn.origin != .mac && (person.isYou ? YapSpeakerPalette.isYou(turn.speaker)
            : YapVoiceprintProfile.nameKey(turn.speaker) == YapVoiceprintProfile.nameKey(person.name))
    }

    private func rename(_ old: String, to new: String, in meetings: Set<UUID>?) {
        let key = YapVoiceprintProfile.nameKey(old)
        store.saveTurns(store.loadTurns().map { turn in
            guard turn.origin != .mac, YapVoiceprintProfile.nameKey(turn.speaker) == key,
                  meetings.map({ all in turn.sessionId.map(all.contains) ?? false }) ?? true else { return turn }
            var next = turn
            next.speaker = new
            return next
        })
    }

    // MARK: Reminders

    public func changeReminder(_ change: (YapSortReminderState) -> YapSortReminderState) throws {
        // The same file has the voices in it.
        guard !isLocked() else { throw YapPeopleError.locked }
        try memory.change { $0.reminder = change($0.reminder) }
    }
}
