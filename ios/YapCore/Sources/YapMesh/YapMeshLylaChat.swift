import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif

public enum YapLyla {
    /// How she looks in the list and in her chat. She is no contact, and no message to her leaves for a mesh.
    public static let card = YapperCard(faceOf: "Lyla", monogram: "L", color: 5)
    public static var id: String { card.yapperID }
}

// MARK: - What she works with

/// What the app gives her. Nothing of it is asked while something is locked, and all of it but a writer on the main actor.
public struct YapLylaMeans {
    /// Somebody who can write an answer from the lines.
    public struct Writer {
        public let room: YapLylaPrompt.Room
        /// Where it would be written now, when that is not on this device. Said while it is being written.
        public let by: @MainActor () -> String?
        /// Nil when nobody could. `by` is where it was written, when that was not on this device.
        public let write: (YapLylaPrompt) async -> (draft: YapLylaDraft, by: String?)?
        public init(
            room: YapLylaPrompt.Room, by: @escaping @MainActor () -> String? = { nil },
            write: @escaping (YapLylaPrompt) async -> (draft: YapLylaDraft, by: String?)?
        ) {
            (self.room, self.by, self.write) = (room, by, write)
        }
    }

    /// What came of something a Mac was asked to do.
    public struct Deed: Equatable, Sendable {
        public let text: String
        /// Nothing was done yet: it wants a yes.
        public let asks: Bool
        public let by: String?
        public init(_ text: String, asks: Bool = false, by: String? = nil) { (self.text, self.asks, self.by) = (text, asks, by) }
    }

    /// Whoever is known by name: speakers, voices, contacts.
    public var known: @MainActor () -> [String]
    /// Everything that may be looked through for a question, and how close some of it is in other words. Nil when
    /// something is locked.
    public var gather: @MainActor (YapLylaQuestion) async -> (sources: [YapLylaSource], meaning: [String: Double])?
    /// The best first. The next one is asked when one could not.
    public var writers: [Writer]
    /// A phrase somebody has given something to do, whatever it sounds like.
    public var isCommand: @MainActor (String) -> Bool = { _ in false }
    /// Has a Mac do something. Nil when it is no command after all.
    public var act: @MainActor (String) async -> Deed?
    /// The yes or the no to what it asked.
    public var confirm: @MainActor (Bool) async -> Deed

    public init(
        known: @escaping @MainActor () -> [String],
        gather: @escaping @MainActor (YapLylaQuestion) async -> (sources: [YapLylaSource], meaning: [String: Double])?,
        writers: [Writer], act: @escaping @MainActor (String) async -> Deed? = { _ in nil },
        confirm: @escaping @MainActor (Bool) async -> Deed = { _ in Deed("There is nothing to confirm.") }
    ) {
        (self.known, self.gather, self.writers, self.act, self.confirm) = (known, gather, writers, act, confirm)
    }
}

/// Whether something is to be done on a Mac, and not answered.
public enum YapLylaCommand {
    private static let polite = #"^(?:hey|hi|ok|okay)?[,\s]*(?:l[yi]la)?[,.!:\s]*(?:(?:can|could|would|will) you\s+)?(?:please\s+)?"#
    private static let onMac = #"\s*,?\s*\bon (?:my|the) mac(?:book|\s+studio|\s+mini)?\b[.!?]*\s*$"#
    private static let verbs =
        #"^(?:open|launch|switch to|focus|run (?:the )?(?:apple )?shortcut|shortcut|scroll|click|press|tile|snap|maximi[sz]e|spotlight|raycast|confetti|menu)\b"#
    /// "Open loops with Pooja" and "press kit" are something to look for.
    private static let nouns = #"^(?:open (?:loops?|items?|questions?|tasks?|issues?|points?|house|source)|press (?:kit|release|conference)|focus group|menu (?:for|at|from))\b"#

    /// The command by itself, or nil for a question.
    public static func read(_ raw: String) -> String? {
        let text = YapLylaText.oneLine(raw)
        func cut(_ pattern: String, _ text: String) -> String {
            text.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        let bare = cut(polite, text), command = cut(onMac, bare).trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty, command.count <= 200 else { return nil }
        let isAsking = !YapLylaText.matches(#"^(?:what|when|where|who|why|how|which|did|does|do|is|are|was|were|has|have)\b"#, in: bare).isEmpty
        if command != bare, !isAsking { return command }
        guard YapLylaText.matches(nouns, in: command).isEmpty, !YapLylaText.matches(verbs, in: command).isEmpty else { return nil }
        return command
    }

    static func answer(_ raw: String) -> Bool? {
        switch YapLylaText.words(raw).joined(separator: " ") {
        case "yes", "yes please", "confirm", "do it", "go ahead", "ok", "okay", "sure": return true
        case "no", "no thanks", "cancel", "don't", "stop", "never mind": return false
        default: return nil
        }
    }
}

// MARK: - The chat

/// The chat with Lyla. On the main actor, also between two waits: what looks through the lines and what writes the
/// answer leaves it by itself. Under Privacy Lock there is nothing here, from the same turn on in which it goes on:
/// every answer that is on its way or waits for its turn is given up, and is not shown when it comes.
///
/// `@preconcurrency`: the chats around it are held to the main thread by who calls them, and not by the compiler.
@preconcurrency @MainActor
public final class YapLylaChat: ObservableObject {
    /// How far an answer is.
    public enum Stage: Equatable, Sendable {
        /// What there is is being looked through.
        case finding
        /// Somebody writes it from the lines that fit. `by` is where, when that is not on this device.
        case writing(by: String?)

        public var words: String {
            switch self {
            case .finding: return "Finding what fits…"
            case .writing(let by): return by.map { "Writing on \($0)…" } ?? "Writing…"
            }
        }
    }

    @Published public private(set) var turns: [YapLylaTurn] = [] { didSet { if turns != oldValue { revision &+= 1 } } }
    @Published public private(set) var isAnswering = false
    /// Nil when no answer is being made: when it is done, could not be made, was cleared, or the lock came on.
    @Published public private(set) var stage: Stage? { didSet { if stage != oldValue { revision &+= 1 } } }
    /// Another one whenever something that is said, or how far an answer is, is another.
    public private(set) var revision = 0
    @Published public private(set) var hasLoaded = false
    /// Said in the chat when something could not be kept or read.
    @Published public private(set) var problem: String?
    /// Answers that came while nobody looked.
    @Published public private(set) var unread = 0
    public private(set) var draft = ""

    public var means: YapLylaMeans?
    private let store: YapLylaStore
    private let gate: YapMeshGate
    private let now: () -> Date
    /// Another one with every lock, and whenever the chat is cleared.
    private var turn = 0
    /// The last one that was asked. The next waits for it.
    private var work: Task<Void, Never>?
    /// Whatever works on something or waits for its turn. All of it is called off by the lock.
    private var live: [UUID: Task<Void, Never>] = [:]
    private var pending = 0
    private var isSeen = false
    private var isWanted = false
    /// What was deleted while the lock was on, by whatever deletes by itself.
    private var owed: [(YapLylaSource) -> Bool] = []
    private var isLoading = false
    private var isUnreadable = false
    private var last: YapLylaQuestion?
    /// Voice notes whose words are still being made out.
    private var speechless: Set<Data> = []
    private static let patienceForWords: Duration = .seconds(20)

    /// - Parameter gate: Privacy Lock as it is saved, read afresh. The same one the store has.
    public init(store: YapLylaStore, gate: YapMeshGate, now: @escaping () -> Date = Date.init) {
        (self.store, self.gate, self.now) = (store, gate, now)
    }

    public var isLocked: Bool { gate.isLocked }

    // MARK: Privacy Lock

    /// With the lock on, when this returns: no word is here, nothing is open and nobody works on an answer.
    public func setLocked(_ locked: Bool) {
        gate.say(locked)
        guard !gate.isLocked else {
            letGo()
            return store.close()
        }
        if isWanted, !hasLoaded { load() }
        let due = owed
        owed = []
        due.forEach { forget(where: $0) }
    }

    /// Somebody came to the chats. Nothing is read off the disk before.
    public func open() {
        isWanted = true
        if !hasLoaded, !gate.isLocked { load() }
    }

    private func letGo() {
        turn += 1
        live.values.forEach { $0.cancel() }
        live = [:]
        (work, pending, last, speechless) = (nil, 0, nil, [])
        if !turns.isEmpty { turns = [] }
        (draft, isAnswering, hasLoaded, isLoading, problem, unread, isUnreadable) = ("", false, false, false, nil, 0, false)
        at(nil)
    }

    private func at(_ next: Stage?) { if stage != next { stage = next } }

    /// Nothing that only keeps what was said goes through here: a question is saved although the lock came on.
    @discardableResult
    private func start(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await body()
            self?.live[id] = nil
        }
        live[id] = task
        return task
    }

    /// Asked after every wait. The lock may be on in the settings before anybody told this.
    private func isCurrent(_ turn: Int) -> Bool {
        guard self.turn == turn, !Task.isCancelled else { return false }
        guard !gate.isLocked else {
            setLocked(true)
            return false
        }
        return true
    }

    private func load() {
        guard !isLoading else { return }
        isLoading = true
        let turn = turn
        start { [weak self, store] in
            let read: Result<(turns: [YapLylaTurn], draft: String), Error>
            do { read = .success(try await store.read()) } catch { read = .failure(error) }
            guard let self, self.isCurrent(turn) else { return }
            self.isLoading = false
            guard !self.hasLoaded else { return }
            switch read {
            case .success(let kept):
                // Something may have been asked before it was read.
                let known = Set(self.turns.map(\.id))
                self.turns = kept.turns.filter { !known.contains($0.id) } + self.turns
                if self.draft.isEmpty { self.draft = kept.draft }
            case .failure:
                self.isUnreadable = true
                self.problem = "Earlier messages can’t be read right now. Clear Chat starts a new one."
            }
            self.hasLoaded = true
        }
    }

    // MARK: Asking

    public func ask(_ text: String, answering: Data? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isCurrent(turn) else { return }
        open()
        var mine = YapLylaTurn(isMine: true, at: next(), text: String(text.prefix(2_000)))
        mine.answers = answering
        add(mine)
        reply(to: mine)
    }

    /// A voice note. Its words are the question, and may come later (`heard`).
    @discardableResult
    public func ask(note audio: Data, duration: TimeInterval, waveform: [UInt8], words: String?, answering: Data? = nil) -> Data? {
        guard isCurrent(turn) else { return nil }
        open()
        var mine = YapLylaTurn(isMine: true, at: next(), text: words ?? "")
        mine.voice = .init(bytes: audio.count, duration: duration, waveform: Data(waveform))
        mine.answers = answering
        add(mine, voice: audio)
        if words?.isEmpty == false { reply(to: mine) } else { wait(for: mine.id) }
        return mine.id
    }

    public func heard(_ words: String, in id: Data) {
        guard speechless.remove(id) != nil, isCurrent(turn), let place = turns.firstIndex(where: { $0.id == id }), !words.isEmpty else { return }
        turns[place].text = words
        keep([turns[place]])
        reply(to: turns[place])
    }

    private func wait(for id: Data) {
        speechless.insert(id)
        let turn = turn
        start { [weak self] in
            try? await Task.sleep(for: Self.patienceForWords)
            guard let self, self.isCurrent(turn), self.speechless.remove(id) != nil else { return }
            self.say("I couldn’t make out any words in that.")
        }
    }

    /// Yes or no, from the buttons under what a Mac asks.
    public func confirm(_ isYes: Bool) {
        guard isCurrent(turn), turns.last(where: { !$0.isMine })?.asks == true else { return }
        settleAsking()
        run { [weak self] in
            guard let means = self?.means else { return nil }
            let deed = await means.confirm(isYes)
            return (deed.text, [], deed.by, deed.asks)
        }
    }

    private func settleAsking() {
        for place in turns.indices where turns[place].asks {
            turns[place].asks = false
            keep([turns[place]])
        }
    }

    private func reply(to mine: YapLylaTurn) {
        let isAsked = turns.last { !$0.isMine }?.asks == true
        if isAsked, let isYes = YapLylaCommand.answer(mine.text) { return confirm(isYes) }
        settleAsking()
        run(for: mine.id) { [weak self] in await self?.answer(mine.text) }
    }

    private typealias Reply = (text: String, sources: [YapLylaSource], by: String?, asks: Bool)

    /// One after the other, in the order they were asked.
    private func run(for question: Data? = nil, _ body: @escaping @MainActor () async -> Reply?) {
        let turn = turn, before = work
        pending += 1
        isAnswering = true
        work = start { [weak self] in
            await before?.value
            guard self?.isCurrent(turn) == true else { return }
            let reply = await body()
            guard let self, self.isCurrent(turn) else { return }
            self.at(nil)
            self.pending -= 1
            self.isAnswering = self.pending > 0
            guard let reply else { return }
            // Something else was said since: it tells which question it is about.
            let isApart = question != nil && self.turns.last?.id != question && self.turns.contains { $0.id == question }
            self.say(reply.text, reply.sources, by: reply.by, asks: reply.asks, answers: isApart ? question : nil)
        }
    }

    private func answer(_ text: String) async -> Reply? {
        guard let means else { return nil }
        let turn = turn
        if let command = means.isCommand(text) ? text : YapLylaCommand.read(text), let deed = await means.act(command) { return (deed.text, [], deed.by, deed.asks) }
        guard isCurrent(turn) else { return nil }
        let question = YapLylaQuestion(text, known: means.known(), now: now()).following(last)
        last = question
        if question.isAnswerable { at(.finding) }
        guard question.isAnswerable, let there = await means.gather(question), isCurrent(turn) else {
            return (YapLylaAnswer.nothing(question), [], nil, false)
        }
        // Through everything there is, so never here.
        func best(_ limit: Int) async -> [YapLylaSource] {
            await Task.detached(priority: .userInitiated) {
                YapLylaSearch.find(question, in: there.sources, meaning: there.meaning, limit: limit)
            }.value
        }
        let found = await best(means.writers.map(\.room.lines).max() ?? YapLylaPrompt.Room.device.lines)
        guard isCurrent(turn) else { return nil }
        guard !found.isEmpty else { return (YapLylaAnswer.nothing(question), [], nil, false) }
        for writer in means.writers {
            // The best of them for a small one, and not the oldest.
            let some = found.count <= writer.room.lines ? found : await best(writer.room.lines)
            guard isCurrent(turn) else { return nil }
            let prompt = YapLylaPrompt(question, some, room: writer.room, now: now())
            at(.writing(by: writer.by()))
            let written = await writer.write(prompt)
            guard isCurrent(turn) else { return nil }
            guard let written else { continue }
            if let answer = YapLylaAnswer(written.draft, prompt) { return (answer.text, answer.sources, written.by, false) }
            // It read them and says that the answer is not there. That is one too.
            if written.draft.sentences.isEmpty {
                let near = YapLylaAnswer.excerpts(question, some)
                return ("I couldn’t find a clear answer. This is the closest there is.", Array(near.sources.prefix(4)), written.by, false)
            }
        }
        let excerpts = YapLylaAnswer.excerpts(question, found)
        return (excerpts.text, excerpts.sources, nil, false)
    }

    // MARK: What is in it

    /// Later than the one before, whatever the clock says.
    private func next() -> Date { max(now(), turns.last.map { $0.at.addingTimeInterval(0.001) } ?? .distantPast) }

    private func say(_ text: String, _ sources: [YapLylaSource] = [], by: String? = nil, asks: Bool = false, answers: Data? = nil) {
        var hers = YapLylaTurn(isMine: false, at: next(), text: text)
        (hers.sources, hers.by, hers.asks, hers.answers) = (sources, by, asks, answers)
        add(hers)
        if !isSeen { unread += 1 }
    }

    private func add(_ one: YapLylaTurn, voice: Data? = nil) {
        turns = Array((turns + [one]).suffix(YapLylaStore.mostTurns))
        keep([one], voice: voice)
    }

    private func keep(_ changed: [YapLylaTurn], voice: Data? = nil) {
        guard !isUnreadable else { return }
        attempt { try await $0.save(changed, voice: voice) }
    }

    private func attempt(_ body: @escaping (YapLylaStore) async throws -> Void) {
        let turn = turn
        Task { @MainActor [weak self, store] in
            do { try await body(store) } catch {
                guard let self, self.isCurrent(turn) else { return }
                self.problem = "That couldn’t be saved. Try again."
            }
        }
    }

    func setSeen(_ seen: Bool) {
        isSeen = seen
        if seen, unread > 0 { unread = 0 }
    }

    func keep(draft: String) {
        guard isCurrent(turn), draft != self.draft else { return }
        self.draft = draft
        if !isUnreadable { attempt { try await $0.keep(draft: draft) } }
    }

    /// The sound of a note that was said to her.
    public func voice(of id: Data) async throws -> Data { try await store.voice(of: id) }

    public func delete(_ id: Data) {
        guard isCurrent(turn) else { return }
        speechless.remove(id)
        turns.removeAll { $0.id == id }
        attempt { try await $0.delete([id]) }
    }

    /// All of it, and what is on its way.
    public func clear() {
        guard isCurrent(turn) else { return }
        letGo()
        hasLoaded = true
        attempt { try await $0.erase() }
    }

    /// Something was deleted in Yap, or locked or covered. What she said from it goes too: an answer is not a way to
    /// keep it.
    public func forget(where isGone: @escaping (YapLylaSource) -> Bool) {
        guard !gate.isLocked else { return owed.append(isGone) }
        guard store.isThere else { return }
        let turn = turn
        Task { @MainActor [weak self, store] in
            var changed: [YapLylaTurn] = []
            do {
                // It may never have been opened since Yap was.
                var all = self?.hasLoaded == true ? self?.turns ?? [] : try await store.read().turns
                for place in all.indices where all[place].sources.contains(where: isGone) {
                    all[place].text = "What this was about can’t be shown any more."
                    all[place].sources = []
                    changed.append(all[place])
                }
                guard !changed.isEmpty else { return }
                try await store.save(changed)
            } catch {
                // The lock came on in the middle of it: done when it is off, and again if it is by now.
                if let self, self.turn != turn || self.gate.isLocked { self.forget(where: isGone) }
                return
            }
            guard let self, self.isCurrent(turn) else { return }
            for one in changed { if let place = self.turns.firstIndex(where: { $0.id == one.id }) { self.turns[place] = one } }
        }
    }
}

// MARK: - As any other chat

extension YapLylaTurn {
    func message(among turns: [YapLylaTurn]) -> YapMeshMessage {
        let quoted = answers.map { id -> YapMeshQuote in
            let one = turns.first { $0.id == id }
            return YapMeshQuote(id: id, isMine: one?.isMine ?? false, body: one?.body)
        }
        return YapMeshMessage(
            id: id, conversation: Data("lyla".utf8), author: isMine ? "" : YapLyla.id, authorDevice: Data(), isMine: isMine,
            time: YapMeshClock.hlc(at), body: body, quote: quoted)
    }

    private var body: YapMeshMessage.Body {
        guard let voice else { return .text(text) }
        let words = text.isEmpty ? nil : YapMeshAttachment.Transcript(text)
        let note = YapMeshAttachment(
            id: id, kind: .voice, mime: YapMeshVoiceCodec.mime, bytes: voice.bytes, digest: Data(), key: Data(), duration: voice.duration,
            waveform: [UInt8](voice.waveform), transcript: words,
            attribution: .init(owner: Data(), source: .microphone, time: at, device: .iPhone))
        return .media(YapMeshMedia(attachment: note, caption: "", standing: .here, transcript: words, isPlayed: true))
    }
}

public extension YapLylaChat {
    var messages: [YapMeshMessage] { turns.map { $0.message(among: turns) } }

    /// Her row in the list, first of all.
    var conversation: YapMeshConversation {
        YapMeshConversation(
            id: Data("lyla".utf8), peer: YapLyla.id, title: YapLyla.card.name, address: .person(YapLyla.card), lastMessage: turns.last?.message(among: []),
            unreadCount: unread, sortTime: turns.last.map { YapMeshClock.hlc($0.at) } ?? 0, isPinned: true, draft: draft)
    }

    func turn(_ id: Data) -> YapLylaTurn? { turns.first { $0.id == id } }

    /// What her chat offers before anything was asked, from what can be looked through for a question now. Nothing
    /// under Privacy Lock, and nothing that was worked out before it came on.
    ///
    /// - Parameter hasMore: there is something older than what is looked at here, so the record is not empty.
    func suggestions(hasMore: Bool = false) async -> YapLylaSuggestions {
        guard !isLocked, let means else { return YapLylaSuggestions([], isLocked: true) }
        let now = now()
        // This week, and yesterday when the week began today.
        guard let recent = await means.gather(YapLylaQuestion("in the last 8 days", known: [], now: now)), !isLocked else {
            return YapLylaSuggestions([], isLocked: true)
        }
        var heard = recent.sources.map { YapLylaSuggestions.Heard(at: $0.at, speaker: $0.speaker, isMeeting: $0.kind == .meeting) }
        if heard.isEmpty, hasMore { heard.append(.init(at: .distantPast)) }
        return YapLylaSuggestions(heard, isLocked: isLocked, now: now)
    }
}
