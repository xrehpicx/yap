import Foundation

/// Quick Sort's side of the files: reads every conversation once for the voices, the people and
/// what agents have proposed, and carries out answers through the speaker journal, so each can be
/// taken back. Called off the main thread.
struct QuickSortDesk {
    /// A few seconds of one voice.
    struct Clip: Equatable, Identifiable, Sendable {
        var voiceId: String
        var audio: URL
        var sample: AmbientVoiceSample
        var id: String { "\(voiceId)#\(sample.id)" }
    }

    /// What a card needs of one voice beside what it is grouped by.
    struct Voice: Equatable, Sendable {
        var id: String
        var conversationTitle: String
        var heardAt: Date?
        /// The best first.
        var clips: [Clip]
        /// The longest clean turns, longest first.
        var quotes: [String]
        /// Its voice can join a Voice ID: enough clean speech, close by, and nobody else in it.
        var isClean: Bool
        var turnCount: Int
    }

    /// Something an agent did that waits for the user.
    struct Proposal: Equatable, Identifiable, Sendable {
        struct VoiceMatch: Equatable, Sendable {
            var name: String
            var percent: Int
            var isSelf: Bool
        }

        var id: String
        var kind: AgentSpeakerEdit.Kind
        var operationId: String
        var agent: String
        var name: String
        var conversationTitle: String
        var turnCount: Int
        var isClean: Bool
        var heardAt: Date? = nil
        var isAmbient: Bool = false
        var clips: [Clip] = []
        var quotes: [String] = []
        /// Why the agent proposed this edit, when recorded in the speaker journal.
        var reason: String? = nil
        /// Voiceprint match % against the proposed person's enrolled Voice ID, if enrolled.
        var proposedMatchPercent: Int? = nil
        /// Strongest enrolled Voice ID match across all known people, to flag mismatches.
        var topVoiceMatch: VoiceMatch? = nil

        var sessionId: String { String(id.prefix { $0 != ":" }) }

        /// True when Yap's enrolled Voice ID strongly points to someone other than the agent's label.
        var hasVoiceMismatch: Bool {
            guard kind == .assign, let top = topVoiceMatch, top.percent >= 72 else { return false }
            if top.isSelf { return true }
            return top.name.caseInsensitiveCompare(name) != .orderedSame
        }
    }

    struct Conversation: Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var at: Date?
        var isAmbient: Bool
        var speakerId: String
        /// Their share of what was said, 0 to 1.
        var talkShare: Double
        var turnCount: Int
    }

    struct Person: Equatable, Identifiable, Sendable {
        var entry: SpeakerVoiceprintStore.Entry
        var strength: YapVoiceStrength
        /// Newest first.
        var conversations: [Conversation]
        var record: YapRecognitionRecord
        var habits: PersonHabits
        var id: String { entry.id }
        var name: String { entry.name }
        var lastHeard: Date? { conversations.first?.at }
    }

    struct Contents: Equatable, Sendable {
        var you: Person?
        var people: [Person] = []
        var cards: [YapVoiceGroup] = []
        var voices: [String: Voice] = [:]
        var proposals: [Proposal] = []
        /// Turns of sortable voices in the last seven days.
        var recentUnnamedTurns = 0
        var reminder = YapSortReminderState()

        /// Everybody a voice can be given to.
        var choices: [YapVoiceCandidate] {
            people.map { YapVoiceCandidate(personID: $0.id, name: $0.name, score: 0) }
        }

        func voices(in card: YapVoiceGroup) -> [Voice] { card.voices.compactMap { voices[$0.id] } }

        /// The clips in the order taps go through them: the best one, then one of each other
        /// conversation, then the rest.
        func clips(of card: YapVoiceGroup) -> [Clip] {
            let each = voices(in: card).map(\.clips)
            return each.compactMap(\.first) + each.flatMap { $0.dropFirst() }
        }
    }

    /// How an answer is taken back: the operations it made, the last one first.
    struct Receipt: Equatable, Sendable {
        struct Step: Equatable, Sendable {
            var sessionId: String
            var operationId: String
        }
        var steps: [Step] = []
        /// The answers there were before about whether Yap was right, by voice.
        var answers: [String: PeopleVoicesStore.Answer?] = [:]
    }

    /// Which clip the `tap`-th tap plays: the first one again, then one of another conversation,
    /// and so on round. Tap 0 is the clip playing by itself when the card opens.
    static func clipIndex(tap: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        return tap <= 1 ? 0 : (tap - 1) % count
    }

    /// More of its speech than this over somebody else, or from across the room, and a voice is
    /// named without being learned.
    static let maximumOverlap = 0.25
    static let maximumFarField = 0.5

    var root: URL = MeetingStore.rootDirectory
    var now: () -> Date = Date.init

    private var sort: SpeakerSort { SpeakerSort(root: root, now: now) }
    private var memory: PeopleVoicesStore { PeopleVoicesStore(root: root, now: now) }

    // MARK: Reading

    /// - Parameter includingAmbient: false while the Ambient Vault is on. What it has sealed is
    ///   never read here, and what it has not sealed yet is left alone too: also what was learned
    ///   from it, and who is known from there alone.
    func load(includingAmbient: Bool) -> Contents {
        // By the summaries, before any conversation is read. One without a summary could be either.
        let closed = Set(sort.sessionFolders().filter { dir in
            AmbientVault.isSessionEncrypted(in: dir) || (!includingAmbient && MeetingStore.loadSummary(in: dir)?.isAmbient != false)
        }.map(\.lastPathComponent))
        let stored = SpeakerVoiceprintStore.load(root: root)
        let (entries, ambientOnly) = includingAmbient
            ? (stored.map { $0.withoutSamples(from: closed, stamp: $0.updatedAt) }, [])
            : SpeakerVoiceprintStore.Entry.withoutAmbient(stored, ambient: closed)
        let remembered = memory.load()
        var contents = Contents(reminder: remembered.reminder)
        var unsorted: [YapUnsortedVoice] = []
        var heard: [String: [Conversation]] = [:]
        var mine: [Conversation] = []

        for dir in sort.sessionFolders() where !MeetingStore.isSessionLocked(dir) {
            guard let session = sort.read(dir), includingAmbient || !session.doc.isAmbient else { continue }
            let doc = session.doc
            let at = PageLoading.parseISO8601Date(doc.createdAt)
            let total = doc.speakers.reduce(0) { $0 + max(0, $1.totalSpeakingSeconds) }
            var seen = Set<String>()
            for speaker in doc.speakers where speaker.id != AmbientDiarizationGuard.unknownSpeakerId {
                let conversation = Conversation(
                    id: doc.id, title: doc.title, at: at, isAmbient: doc.isAmbient, speakerId: speaker.id,
                    talkShare: total > 0 ? max(0, speaker.totalSpeakingSeconds) / total : 0, turnCount: speaker.turnCount)
                if speaker.isYou || speaker.id == "YOU" {
                    if seen.insert("").inserted { mine.append(conversation) }
                    continue
                }
                guard let item = sort.item(speaker, in: session, entries: entries) else {
                    let name = doc.resolvedLabel(for: speaker.id).lowercased()
                    if !doc.isMarkedUnknown(speaker.id), seen.insert(name).inserted { heard[name, default: []].append(conversation) }
                    continue
                }
                let voice = describe(item, speaker, in: session, at: at)
                if item.state == .pendingApproval, let edit = doc.agentSpeakerEdits?[speaker.id] {
                    let ranked = candidates(of: item, guess: nil, entries: entries).sorted { $0.score > $1.score }
                    let proposedMatch = ranked.first {
                        !$0.isSelf && $0.name.caseInsensitiveCompare(item.label) == .orderedSame
                    }.map(\.percent)
                    let topMatch: Proposal.VoiceMatch? = ranked.first.flatMap { best in
                        guard best.score >= YapQuickSort.guessFloor else { return nil }
                        let matchName = best.isSelf ? (entries.first(where: \.isSelfProfile)?.name ?? "You") : best.name
                        return Proposal.VoiceMatch(name: matchName, percent: best.percent, isSelf: best.isSelf)
                    }
                    let reason = session.operations.last { $0.operationId == edit.operationId }?.reason
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    contents.proposals.append(Proposal(
                        id: item.id, kind: edit.kind, operationId: edit.operationId, agent: edit.agent, name: item.label,
                        conversationTitle: doc.title, turnCount: item.turnCount, isClean: voice.isClean,
                        heardAt: at, isAmbient: doc.isAmbient, clips: voice.clips, quotes: voice.quotes,
                        reason: reason?.isEmpty == false ? reason : nil,
                        proposedMatchPercent: proposedMatch, topVoiceMatch: topMatch))
                    continue
                }
                let skips = SpeakerOperationJournal.standing(session.operations).filter {
                    $0.kind == .skip && !$0.actor.isAgent && $0.clusterIds == [speaker.id]
                }.count
                let vector = SpeakerVoiceprintStore.unit(
                    speaker.embedding ?? MeetingStore.loadSpeakerEmbeddings(in: dir)[speaker.id])
                unsorted.append(YapUnsortedVoice(
                    id: item.id, conversationID: doc.id, heardAt: at ?? .distantPast, speechSeconds: item.cleanSeconds,
                    turnCount: item.turnCount, vector: vector, space: vector.map { "\($0.count)" },
                    candidates: candidates(of: item, guess: doc.activeSuggestion(for: speaker.id), entries: entries), skips: skips))
                contents.voices[item.id] = voice
            }
        }

        contents.cards = YapQuickSort.cards(unsorted)
        let shown = Set(contents.cards.flatMap(\.voices).map(\.id))
        contents.voices = contents.voices.filter { shown.contains($0.key) }
        let since = now().addingTimeInterval(-YapSortReminder.turnWindow)
        contents.recentUnnamedTurns = contents.cards.flatMap(\.voices).filter { $0.heardAt >= since }.reduce(0) { $0 + $1.turnCount }

        let habits = Dictionary(
            SpeakerAdaptationStore(root: root).load().map { profile in
                var profile = profile
                if profile.observations.contains(where: { closed.contains($0.sessionId) }) {
                    profile.observations.removeAll { closed.contains($0.sessionId) }
                    profile.rebuild()
                }
                return (profile.id, PersonHabits(profile))
            }, uniquingKeysWith: { a, _ in a })
        for entry in entries {
            let conversations = (entry.isSelfProfile ? mine : heard[entry.name.lowercased()] ?? [])
                .sorted { ($0.at ?? .distantPast, $0.id) > ($1.at ?? .distantPast, $1.id) }
            if conversations.isEmpty, ambientOnly.contains(entry.id) { continue }
            let person = Person(
                entry: entry, strength: entry.hasVoiceprint ? YapVoiceStrength(samples: entry.samples.count) : .none,
                conversations: conversations, record: PeopleVoicesStore.record(of: entry.id, in: remembered),
                habits: habits[entry.id] ?? PersonHabits())
            if entry.isSelfProfile { contents.you = person } else { contents.people.append(person) }
        }
        contents.people.sort { a, b in
            let first = a.lastHeard ?? .distantPast, second = b.lastHeard ?? .distantPast
            return first != second ? first > second : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        contents.proposals.sort { $0.id < $1.id }
        return contents
    }

    /// New voices of one meeting that can be sorted, for the line under it when it has ended.
    func newVoices(inMeeting id: String) -> Int {
        let dir = MeetingStore.sessionDirectory(id: id, root: root)
        guard let session = sort.read(dir) else { return 0 }
        let entries = SpeakerVoiceprintStore.load(root: root)
        return session.doc.speakers.filter { speaker in
            guard let item = sort.item(speaker, in: session, entries: entries) else { return false }
            return item.state != .pendingApproval && item.state != .skipped && item.cleanSeconds >= YapQuickSort.minimumSeconds
        }.count
    }

    private func candidates(
        of item: SpeakerQueueItem, guess: SpeakerMatchSuggestion?, entries: [SpeakerVoiceprintStore.Entry]
    ) -> [YapVoiceCandidate] {
        var out = item.candidates.map {
            YapVoiceCandidate(personID: $0.profileId, name: $0.name, score: $0.score, isSelf: $0.isSelf)
        }
        // A guess made while its voice was still there.
        if out.isEmpty, let guess, let entry = entries.first(where: {
            $0.name.caseInsensitiveCompare(guess.assumedName) == .orderedSame
        }) {
            out = [YapVoiceCandidate(
                personID: entry.id, name: entry.name, score: 0.5 + Double(guess.confidencePercent - 72) / 100,
                isSelf: entry.isSelfProfile)]
        }
        return out
    }

    private func describe(_ item: SpeakerQueueItem, _ speaker: MeetingSpeaker, in session: SpeakerSort.Session, at: Date?) -> Voice {
        let doc = session.doc
        let best = AmbientVoiceSamples.pick(speakerId: speaker.id, in: doc, limit: 1)
        let others = AmbientVoiceSamples.pick(speakerId: speaker.id, in: doc).filter { $0.id != best.first?.id }
        var clips: [Clip] = []
        if let audio = item.audioPath.map(URL.init(fileURLWithPath:)) {
            clips = (best + others).map { sample in
                Clip(voiceId: item.id, audio: audio, sample: AmbientVoiceSample(
                    id: sample.id, start: sample.start, timeLabel: sample.timeLabel, text: sample.text,
                    audioStart: sample.audioStart, audioEnd: min(sample.audioEnd, sample.audioStart + YapQuickSort.clipSeconds),
                    isOverlap: sample.isOverlap, isProvisional: sample.isProvisional))
            }
        }
        let quotes = doc.segments.filter { $0.speakerId == speaker.id && !$0.isPeerMuted }
            .sorted { AmbientDiarizationGuard.cleanSeconds(of: $0) > AmbientDiarizationGuard.cleanSeconds(of: $1) }
            .prefix(3).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let hasVoice = SpeakerVoiceprintStore.unit(
            speaker.embedding ?? MeetingStore.loadSpeakerEmbeddings(in: session.dir)[speaker.id]) != nil
        let isWhole = !doc.segments.contains { $0.excludedFromSpeakerID == speaker.id }
        return Voice(
            id: item.id, conversationTitle: doc.title, heardAt: at, clips: clips, quotes: quotes,
            isClean: hasVoice && isWhole && item.cleanSeconds >= YapQuickSort.minimumSeconds
                && item.overlapRatio <= Self.maximumOverlap && item.farFieldRatio <= Self.maximumFarField,
            turnCount: item.turnCount)
    }

    // MARK: Answering

    /// Names every voice on a card.
    ///
    /// - Parameter heard: the voices of the card the user has listened to. Only those can
    ///   strengthen a Voice ID, and only when they are clean: a name given on what was read, or
    ///   for a voice that merely sounds alike, names the turns and teaches nothing.
    func name(_ card: YapVoiceGroup, _ name: String, in contents: Contents, heard: Set<String>) throws -> Receipt {
        let entries = SpeakerVoiceprintStore.load(root: root)
        let isSelf = SpeakerSort.meansSelf(name, entries: entries)
        return try carryOut(card, answeredWith: isSelf ? contents.you?.name ?? "You" : name) { voice in
            let teaches = heard.contains(voice.id) && contents.voices[voice.id]?.isClean == true
            return isSelf
                ? try sort.assignSelf(voice.id, enrollingVoice: teaches)
                : try sort.assign(voice.id, to: name, by: .user, enrollingVoice: teaches, creatingProfile: true)
        }
    }

    func markNotAPerson(_ card: YapVoiceGroup) throws -> Receipt {
        try carryOut(card, answeredWith: nil) { try sort.markNotAPerson($0.id) }
    }

    /// "Not sure". Said twice about a voice, it is parked.
    func skip(_ card: YapVoiceGroup) throws -> Receipt {
        try carryOut(card, answeredWith: nil, isAnAnswer: false) { try sort.skip($0.id, by: .user) }
    }

    /// All voices of a card, or none.
    private func carryOut(
        _ card: YapVoiceGroup, answeredWith answer: String?, isAnAnswer: Bool = true,
        _ operation: (YapUnsortedVoice) throws -> SpeakerOperation
    ) throws -> Receipt {
        var receipt = Receipt()
        let before = memory.load().answers
        do {
            for voice in card.voices {
                let done = try operation(voice)
                receipt.steps.insert(.init(sessionId: done.sessionId, operationId: done.operationId), at: 0)
                receipt.answers[voice.id] = .some(before[voice.id])
            }
        } catch {
            try? undo(receipt)
            throw error
        }
        if isAnAnswer, let suggested = card.suggestion {
            for voice in card.voices {
                memory.note(
                    profileId: suggested.personID, wasRight: answer?.caseInsensitiveCompare(suggested.name) == .orderedSame,
                    voice: voice.id)
            }
        }
        return receipt
    }

    func undo(_ receipt: Receipt) throws {
        for step in receipt.steps {
            _ = try sort.undo(step.operationId, session: step.sessionId, by: .user, inApp: true)
        }
        guard !receipt.answers.isEmpty else { return }
        memory.change { content in
            for (voice, answer) in receipt.answers { content.answers[voice] = answer }
        }
    }

    // MARK: What agents proposed

    /// Makes the names agents gave the user's own answer. Only now may a clean voice join a Voice
    /// ID. What cannot be approved any more is left as it is, and counted.
    func approve(_ proposals: [Proposal]) -> (receipt: Receipt, failed: Int) {
        var receipt = Receipt(), failed = 0
        for proposal in proposals {
            do {
                let done = proposal.kind == .merge
                    ? try sort.approveMerge(proposal.id)
                    : try sort.assign(
                        proposal.id, to: proposal.name, by: .user, enrollingVoice: proposal.isClean, creatingProfile: true)
                receipt.steps.insert(.init(sessionId: done.sessionId, operationId: done.operationId), at: 0)
            } catch {
                failed += 1
            }
        }
        return (receipt, failed)
    }

    /// Takes back what agents did, all of it. Returns how many could not be.
    func reject(_ proposals: [Proposal]) -> Int {
        proposals.filter { (try? sort.undo($0.operationId, session: $0.sessionId, by: .user, inApp: true)) == nil }.count
    }

    /// Replaces one agent proposal with the user's own answer. Teaches the voiceprint only when
    /// the user listened to a clean clip first.
    func reassign(_ proposal: Proposal, to name: String, heard: Bool) throws -> Receipt {
        let entries = SpeakerVoiceprintStore.load(root: root)
        let isSelf = SpeakerSort.meansSelf(name, entries: entries)
        let teaches = heard && proposal.isClean
        let done = isSelf
            ? try sort.assignSelf(proposal.id, enrollingVoice: teaches)
            : try sort.assign(proposal.id, to: name, by: .user, enrollingVoice: teaches, creatingProfile: true)
        return Receipt(steps: [.init(sessionId: done.sessionId, operationId: done.operationId)])
    }

    /// Marks one agent-proposed voice as not a person, clearing the agent's edit.
    func markProposalNotAPerson(_ proposal: Proposal) throws -> Receipt {
        let done = try sort.markNotAPerson(proposal.id)
        return Receipt(steps: [.init(sessionId: done.sessionId, operationId: done.operationId)])
    }

    // MARK: People

    /// These conversations were not this person. Their voices leave the Voice ID and are unsorted
    /// again. Returns how many could not be split off.
    func split(_ person: Person, conversations: [Conversation]) -> Int {
        var failed = 0
        for conversation in conversations {
            do {
                _ = try sort.unname("\(conversation.id):\(conversation.speakerId)")
                let samples = person.entry.samples.filter {
                    $0.meetingId == conversation.id && ($0.speakerId == nil || $0.speakerId == conversation.speakerId)
                }
                for sample in samples {
                    SpeakerVoiceprintStore.removeVoiceSample(from: person.name, sampleId: sample.id, root: root)
                }
            } catch {
                failed += 1
            }
        }
        SpeakerAdaptationStore(root: root).forget(sessionIds: Set(conversations.map(\.id)), of: person.id)
        return failed
    }
}

/// How somebody talks, from what `SpeakerAdaptationStore` has learned. A line is there only when
/// there is something behind it.
struct PersonHabits: Equatable, Sendable {
    var words: [String] = []
    var languages: [String] = []
    var pace: String?
    var tone: String?
    var filler: String?
    /// "In the room", "On calls".
    var places: [String] = []

    var isEmpty: Bool { self == PersonHabits() }

    init() {}

    init(_ profile: SpeakerAdaptationProfile) {
        words = profile.lexicon.filter { $0.count > 1 }.sorted { ($0.confidence, $0.count, $1.text) > ($1.confidence, $1.count, $0.text) }
            .prefix(8).map(\.text)
        let locale = Locale.current
        languages = profile.language.languages.filter { $0.value >= 0.1 }.sorted { $0.value > $1.value }
            .compactMap { locale.localizedString(forLanguageCode: $0.key) }
        pace = profile.acoustic.speakingRate.map { "\(Int($0.rounded())) words a minute" }
        tone = profile.style.toneTags.filter { $0.value >= 0.2 && $0.key.lowercased() != "neutral" }
            .max { $0.value < $1.value }?.key.capitalized
        filler = profile.style.fillerRates.filter { $0.value >= 1 }.max { $0.value < $1.value }?.key
        let channels = profile.acoustic.channelHistory.filter { $0.value > 0 }
        if channels.keys.contains("mic") || channels.keys.contains("mixed") { places.append("In the room") }
        if channels.keys.contains("system") { places.append("On calls") }
    }
}
