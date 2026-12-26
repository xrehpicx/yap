import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif

public enum YapMakima {
    /// How she looks in the list and in her chat. She is no contact, and no message to her leaves for a mesh.
    public static let card = YapperCard(faceOf: "Makima", monogram: "M", color: 5)
    public static var id: String { card.yapperID }
}

/// Triggering a user's own private Makima from inside any peer or group chat via `@makima ...` (also accepts legacy `@lyla ...`).
public enum YapMakimaMention {
    private static let prefixes = ["@makima", "@lyla"]

    /// Extracts the question when a draft starts with `@makima` or `@lyla` (e.g. `@makima what did we decide?`,
    /// `@Makima: summarize yesterday`). Returns nil for normal chat messages.
    public static func question(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        guard let prefix = prefixes.first(where: { lowered.hasPrefix($0) }) else { return nil }
        let rest = trimmed.dropFirst(prefix.count)
        if let first = rest.first {
            guard first.isWhitespace || first == ":" || first == "," || first == "-" else { return nil }
        }
        let body = rest.drop { $0.isWhitespace || $0 == ":" || $0 == "," || $0 == "-" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    /// True while typing `@` / `@m` / `@ma` / `@mak` / `@maki` / `@makim` at the start of a chat message so the composer
    /// can offer a 1-tap `@Makima` completion chip.
    public static func suggestsCompletion(in text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("@"), !trimmed.contains(where: \.isWhitespace) else { return false }
        return "@makima".hasPrefix(trimmed) && trimmed != "@makima"
    }
}

// MARK: - What she works with

/// What the app gives her. Nothing of it is asked while something is locked, and all of it but a writer on the main actor.
public struct YapMakimaMeans {
    /// What somebody wrote, and where when that has a name.
    public struct Written: Equatable, Sendable, YapperSecret {
        public let text: String
        public let by: String?
        public init(_ text: String, by: String? = nil) { (self.text, self.by) = (text, by) }
    }

    /// Somebody who can write an answer from the lines.
    public struct Writer {
        /// Takes what is written so far, all of it each time. False when nobody wants the rest.
        public typealias Show = @MainActor (String) -> Bool

        public let backend: YapMakimaBackend
        public let room: YapMakimaPrompt.Room
        /// It can be asked now, as far as that is known without asking.
        public let isReady: @MainActor () -> Bool
        /// The Mac or the server it would be written on now, by name.
        public let by: @MainActor () -> String?
        /// Nil when it could not, for whatever reason: out of reach, busy, over a limit. The next one is asked then.
        public let write: @MainActor (YapMakimaToolbox, @escaping Show) async -> Written?

        public init(
            _ backend: YapMakimaBackend, room: YapMakimaPrompt.Room, isReady: @escaping @MainActor () -> Bool = { true },
            by: @escaping @MainActor () -> String? = { nil }, write: @escaping @MainActor (YapMakimaToolbox, @escaping Show) async -> Written?
        ) {
            (self.backend, self.room, self.isReady, self.by, self.write) = (backend, room, isReady, by, write)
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
    public var gather: @MainActor (YapMakimaQuestion) async -> (sources: [YapMakimaSource], meaning: [String: Double])?
    /// What a paired Mac has for it, when one is in reach and not locked. Never asked for what is to stay on this device.
    public var archive: @MainActor (YapMakimaQuestion) async -> [YapMakimaSource] = { _ in [] }
    public var writers: [Writer]
    /// Who of them is asked, and in what order.
    public var priority: @MainActor () -> YapMakimaPriority = { .standard }
    /// The Mac a Shortcut would run on, by name. Nil without one.
    public var mac: @MainActor () -> String? = { nil }
    /// A phrase somebody has given something to do, whatever it sounds like.
    public var isCommand: @MainActor (String) -> Bool = { _ in false }
    /// Optional structured journal tool engine for the multi-step Makima agent loop.
    public var journalEngine: (@MainActor () -> YapJournalEngine?)? = nil
    /// Optional tool-calling agent writer for a backend (e.g. Yap Server / large Mac model).
    public var agentStep: (@MainActor (YapMakimaBackend) -> YapMakimaAgent.ModelStep?)? = nil
    /// Has a Mac do something. Nil when it is no command after all.
    public var act: @MainActor (String) async -> Deed?
    /// The yes or the no to what it asked.
    public var confirm: @MainActor (Bool) async -> Deed

    public init(
        known: @escaping @MainActor () -> [String],
        gather: @escaping @MainActor (YapMakimaQuestion) async -> (sources: [YapMakimaSource], meaning: [String: Double])?,
        writers: [Writer], act: @escaping @MainActor (String) async -> Deed? = { _ in nil },
        confirm: @escaping @MainActor (Bool) async -> Deed = { _ in Deed("There is nothing to confirm.") }
    ) {
        (self.known, self.gather, self.writers, self.act, self.confirm) = (known, gather, writers, act, confirm)
    }
}

/// Whether something is to be done on a Mac, and not answered.
public enum YapMakimaCommand {
    private static let polite = #"^(?:hey|hi|ok|okay)?[,\s]*(?:makima|l[yi]la)?[,.!:\s]*(?:(?:can|could|would|will) you\s+)?(?:please\s+)?"#
    private static let onMac = #"\s*,?\s*\bon (?:my|the) mac(?:book|\s+studio|\s+mini)?\b[.!?]*\s*$"#
    private static let verbs =
        #"^(?:open|launch|switch to|focus|run (?:the )?(?:apple )?shortcut|shortcut|scroll|click|press|tile|snap|maximi[sz]e|spotlight|raycast|confetti|menu)\b"#
    /// "Open loops with Pooja" and "press kit" are something to look for.
    private static let nouns = #"^(?:open (?:loops?|items?|questions?|tasks?|issues?|points?|house|source)|press (?:kit|release|conference)|focus group|menu (?:for|at|from))\b"#

    /// The command by itself, or nil for a question.
    public static func read(_ raw: String) -> String? {
        let text = YapMakimaText.oneLine(raw)
        func cut(_ pattern: String, _ text: String) -> String {
            text.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        let bare = cut(polite, text), command = cut(onMac, bare).trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty, command.count <= 200 else { return nil }
        let isAsking = !YapMakimaText.matches(#"^(?:what|when|where|who|why|how|which|did|does|do|is|are|was|were|has|have)\b"#, in: bare).isEmpty
        if command != bare, !isAsking { return command }
        guard YapMakimaText.matches(nouns, in: command).isEmpty, !YapMakimaText.matches(verbs, in: command).isEmpty else { return nil }
        return command
    }

    /// The name in "run shortcut Packing List". A Shortcut can do anything, so it is asked about first, always.
    static func shortcut(in command: String) -> String? {
        let lead = YapMakimaText.matches(#"^(?:run\s+)?(?:the\s+)?(?:apple\s+)?shortcut\s+"#, in: command).first
        return lead.flatMap { shortcutName(String(command.dropFirst($0.count))) }
    }

    /// A name and nothing else: no second command comes along in it.
    static func shortcutName(_ raw: String) -> String? {
        let kept = raw.map { $0.isLetter || $0.isNumber || $0.isEmoji || " -_'’&+()".contains($0) ? $0 : " " }
        let name = YapMakimaText.oneLine(String(kept)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.count > 60 || !name.contains(where: { $0.isLetter || $0.isNumber || $0.isEmoji }) ? nil : name
    }

    static func answer(_ raw: String) -> Bool? {
        switch YapMakimaText.words(raw).joined(separator: " ") {
        case "yes", "yes please", "confirm", "do it", "go ahead", "ok", "okay", "sure": return true
        case "no", "no thanks", "cancel", "don't", "stop", "never mind": return false
        default: return nil
        }
    }
}

private extension Character {
    var isEmoji: Bool { unicodeScalars.first.map { $0.properties.isEmoji && $0.value > 0x238C } ?? false }
}

// MARK: - The chat

/// The chat with Makima. On the main actor, also between two waits: what looks through the lines and what writes the
/// answer leaves it by itself. Under Privacy Lock there is nothing here, from the same turn on in which it goes on:
/// every answer that is on its way or waits for its turn is given up, and is not shown when it comes.
///
/// `@preconcurrency`: the chats around it are held to the main thread by who calls them, and not by the compiler.
@preconcurrency @MainActor
public final class YapMakimaChat: ObservableObject {
    /// How far an answer is.
    public enum Stage: Equatable, Sendable {
        /// What there is is being looked through.
        case finding
        /// A specific journal tool is running (e.g. "Reading Launch Review…").
        case working(String)
        /// Somebody writes it from the lines that fit. `by` is where, when that is not on this device.
        case writing(by: String?)

        public var words: String {
            switch self {
            case .finding: return "Finding what fits…"
            case .working(let label): return label
            case .writing(let by): return by.map { "Writing on \($0)…" } ?? "Writing…"
            }
        }
    }

    @Published public private(set) var turns: [YapMakimaTurn] = [] { didSet { if turns != oldValue { revision &+= 1 } } }
    @Published public private(set) var isAnswering = false { didSet { if !isAnswering { forgotten = [] } } }
    /// The same for whoever only wants to hear of that: one and the same for as long as there is the chat.
    public private(set) lazy var answering: AnyPublisher<Bool, Never> = $isAnswering.eraseToAnyPublisher()
    /// What she has written of the answer she is on. It is in no file: once it is done it is one of `turns`, under the
    /// same name.
    @Published public private(set) var partial: YapMakimaTurn? { didSet { if partial != oldValue { revision &+= 1 } } }
    /// Where the answer she is on is written, or the last one was. Nil before the first one.
    @Published public private(set) var place: YapMakimaPlace?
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

    public var means: YapMakimaMeans?
    private let store: YapMakimaStore
    private let gate: YapMeshGate
    private let now: () -> Date
    /// Another one with every lock, and whenever the chat is cleared.
    private var turn = 0
    /// The last one that was asked. The next waits for it.
    private var work: Task<Void, Never>?
    /// Whatever works on something or waits for its turn. All of it is called off by the lock.
    private var live: [UUID: Task<Void, Never>] = [:]
    /// Those of them that work on an answer: what Stop calls off.
    private var answers: Set<UUID> = []
    /// The writing that is let on the page. Whatever comes from another one is too late.
    private var writing: UUID?
    private var shownAt = Date.distantPast
    /// All that was written so far, also what the page does not have yet. For Stop.
    private var draftSoFar: (raw: String, toolbox: YapMakimaToolbox)?
    /// The lines the answer is written from that she is on.
    private weak var toolbox: YapMakimaToolbox?
    /// A command is on its way to a Mac: it cannot be called back.
    private var isActing = false
    /// The Shortcut she asked about, until there is a yes or a no.
    private var proposed: String?
    private var pending = 0
    private var isSeen = false
    private var isWanted = false
    /// What was deleted while the lock was on, by whatever deletes by itself.
    private var owed: [(YapMakimaSource) -> Bool] = []
    /// What was deleted while she was on an answer. What was found before that may still have it.
    private var forgotten: [(YapMakimaSource) -> Bool] = []
    /// What was said earlier, on its way from the disk.
    private var loading: Task<Void, Never>?
    private var isUnreadable = false
    private var last: YapMakimaQuestion?
    /// Voice notes whose words are still being made out.
    private var speechless: Set<Data> = []
    private static let patienceForWords: Duration = .seconds(20)
    /// No more often than this is the page drawn again for what is being written.
    private static let beat: TimeInterval = 0.06

    /// - Parameter gate: Privacy Lock as it is saved, read afresh. The same one the store has.
    public init(store: YapMakimaStore, gate: YapMeshGate, now: @escaping () -> Date = Date.init) {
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
        (work, pending, last, speechless, answers, writing, proposed, isActing) = (nil, 0, nil, [], [], nil, nil, false)
        inlineContexts = [:]
        loading = nil
        draftSoFar = nil
        if partial != nil { partial = nil }
        if place != nil { place = nil }
        if !turns.isEmpty { turns = [] }
        (draft, isAnswering, hasLoaded, problem, unread, isUnreadable) = ("", false, false, nil, 0, false)
        at(nil)
    }

    private func at(_ next: Stage?) { if stage != next { stage = next } }

    /// Nothing that only keeps what was said goes through here: a question is saved although the lock came on.
    @discardableResult
    private func start(isAnswer: Bool = false, _ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await body()
            self?.live[id] = nil
            self?.answers.remove(id)
        }
        live[id] = task
        if isAnswer { answers.insert(id) }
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
        guard loading == nil else { return }
        let turn = turn
        loading = start { [weak self, store] in
            let read: Result<(turns: [YapMakimaTurn], draft: String), Error>
            do { read = .success(try await store.read()) } catch { read = .failure(error) }
            guard let self, self.isCurrent(turn) else { return }
            self.loading = nil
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

    /// Optional inline chat context attached to a question asked via `@makima` inside another chat.
    private var inlineContexts: [Data: YapAgentInlineContext] = [:]

    // MARK: Asking

    @discardableResult
    public func ask(_ text: String, answering: Data? = nil, inlineContext: YapAgentInlineContext? = nil) -> Data? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isCurrent(turn) else { return nil }
        open()
        var mine = YapMakimaTurn(isMine: true, at: next(), text: String(text.prefix(2_000)))
        mine.answers = answering
        if let inlineContext { inlineContexts[mine.id] = inlineContext }
        add(mine)
        reply(to: mine)
        return mine.id
    }

    /// Looks up Makima's reply turn (or live streaming partial) for a question triggered inline from another chat.
    public func replyTurn(for questionID: Data) -> (turn: YapMakimaTurn?, isStreaming: Bool) {
        guard let idx = turns.lastIndex(where: { $0.id == questionID }) else { return (nil, false) }
        let after = turns.suffix(from: turns.index(after: idx))
        if let direct = after.first(where: { !$0.isMine && $0.answers == questionID }) {
            return (direct, false)
        }
        if let next = after.first, !next.isMine, next.answers == nil {
            return (next, false)
        }
        if let partial, isAnswering {
            return (partial, true)
        }
        return (nil, isAnswering)
    }

    /// A voice note. Its words are the question, and may come later (`heard`).
    @discardableResult
    public func ask(note audio: Data, duration: TimeInterval, waveform: [UInt8], words: String?, answering: Data? = nil) -> Data? {
        guard isCurrent(turn) else { return nil }
        open()
        var mine = YapMakimaTurn(isMine: true, at: next(), text: words ?? "")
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
            self.say(Reply(text: "I couldn’t make out any words in that."))
        }
    }

    /// Yes or no, from the buttons under what a Mac asks.
    public func confirm(_ isYes: Bool) {
        guard isCurrent(turn), turns.last(where: { !$0.isMine })?.asks == true else { return }
        let name = proposed
        settleAsking()
        run { [weak self] in
            guard let means = self?.means else { return nil }
            guard let name else { return await self?.acting { await means.confirm(isYes) }.map { Reply(deed: $0) } }
            guard isYes else { return Reply(text: "Okay, I left it.") }
            return await self?.acting { await means.act("run shortcut \(name)") }.map { Reply(deed: $0) } ?? Reply(text: "Nothing was done.")
        }
    }

    private func acting(_ body: () async -> YapMakimaMeans.Deed?) async -> YapMakimaMeans.Deed? {
        isActing = true
        let deed = await body()
        // Somebody else may be at it since this one was called off.
        if !Task.isCancelled { isActing = false }
        return deed
    }

    /// A Shortcut is never just run, whoever thought of it.
    private func propose(_ name: String, on mac: String) -> Reply {
        proposed = name
        return Reply(text: "Run the Shortcut “\(name)” on \(mac)?", asks: true)
    }

    // MARK: Stopping

    /// Nobody works on an answer any more, when this returns. What there is of it stays, as far as it leads somewhere.
    public func stop() {
        guard isAnswering, isCurrent(turn) else { return }
        for id in answers {
            live[id]?.cancel()
            live[id] = nil
        }
        let said = partial, soFar = draftSoFar, wasActing = isActing
        (answers, work, pending, writing, isActing, draftSoFar) = ([], nil, 0, nil, false, nil)
        partial = nil
        isAnswering = false
        at(nil)
        if var said, !said.text.isEmpty {
            // With its cards, like any other. The half of a sentence at the end stays as it stands.
            if let soFar, let answer = YapMakimaAnswer(soFar.raw, soFar.toolbox.prompt, lines: soFar.toolbox.lines) { said.sources = answer.sources }
            (said.isStopped, said.backend, said.by) = (true, place?.backend, place?.name)
            add(YapMakimaTurn(said, at: next()))
        } else if wasActing { say(Reply(text: "I stopped waiting. It may be done on your Mac already.")) }
    }

    /// Somebody else is to be asked from now on.
    public func priorityChanged() { if !isAnswering, place != nil { place = nil } }

    private func settleAsking() {
        proposed = nil
        for place in turns.indices where turns[place].asks {
            turns[place].asks = false
            keep([turns[place]])
        }
    }

    private func reply(to mine: YapMakimaTurn) {
        let isAsked = turns.last { !$0.isMine }?.asks == true
        if isAsked, let isYes = YapMakimaCommand.answer(mine.text) { return confirm(isYes) }
        settleAsking()
        run(for: mine.id) { [weak self] in await self?.answer(mine) }
    }

    private struct Reply {
        var text: String
        var sources: [YapMakimaSource] = []
        var place: YapMakimaPlace?
        /// A Mac that did something, and wrote nothing.
        var by: String?
        var asks = false

        init(text: String, sources: [YapMakimaSource] = [], place: YapMakimaPlace? = nil, asks: Bool = false) {
            (self.text, self.sources, self.place, self.asks) = (text, sources, place, asks)
        }
        init(_ answer: YapMakimaAnswer, place: YapMakimaPlace? = nil) { self.init(text: answer.text, sources: answer.sources, place: place) }
        init(deed: YapMakimaMeans.Deed) { (text, by, asks) = (deed.text, deed.by, deed.asks) }
    }

    /// One after the other, in the order they were asked.
    private func run(for question: Data? = nil, _ body: @escaping @MainActor () async -> Reply?) {
        let turn = turn, before = work
        pending += 1
        isAnswering = true
        work = start(isAnswer: true) { [weak self] in
            await before?.value
            // She goes on from what was said before, also when that is still being read.
            await self?.loading?.value
            guard self?.isCurrent(turn) == true else { return }
            let reply = await body()
            guard let self, self.isCurrent(turn) else { return }
            self.at(nil)
            self.pending -= 1
            self.isAnswering = self.pending > 0
            // It goes on under the name it was written under, so that nothing jumps.
            let written = self.partial
            (self.writing, self.draftSoFar) = (nil, nil)
            if self.partial != nil { self.partial = nil }
            guard let reply else { return }
            self.say(reply, as: written?.id, answers: self.isApart(question))
        }
    }

    /// Something else was said since it was asked: the answer tells which question it is about.
    private func isApart(_ question: Data?) -> Data? {
        question != nil && turns.last?.id != question && turns.contains { $0.id == question } ? question : nil
    }

    /// What is written so far, on the page. The lock is asked for every piece of it.
    private func show(_ raw: String, of one: UUID, _ toolbox: YapMakimaToolbox, for question: Data) -> Bool {
        guard writing == one, !gate.isLocked else {
            // Nobody may have told this of the lock yet. With it everything here goes, and the writer is let go.
            if writing == one { setLocked(true) }
            return false
        }
        draftSoFar = (raw, toolbox)
        let now = Date()
        guard partial == nil || now.timeIntervalSince(shownAt) >= Self.beat || now < shownAt else { return true }
        let text = YapMakimaAnswer.live(raw, toolbox.prompt, lines: toolbox.lines)
        guard !text.isEmpty else { return true }
        shownAt = now
        var hers = partial ?? YapMakimaTurn(isMine: false, at: next(), text: text)
        (hers.text, hers.answers) = (text, isApart(question))
        if stage == .finding, let place { at(.writing(by: place.elsewhere)) }
        partial = hers
        return true
    }

    /// What there is for a question, the best first. When nothing fits all of it, what is close. Nil under the lock.
    private func look(_ question: YapMakimaQuestion, _ means: YapMakimaMeans, widens: Bool = true) async -> (found: [YapMakimaSource], fit: YapMakimaPrompt.Fit)? {
        let turn = turn
        for (index, one) in ([question] + (widens ? question.wider : [])).enumerated() {
            // The Mac is asked while this device looks. What is here goes before the same thing there.
            let asked = means.priority().usesMac ? Task { @MainActor in await means.archive(one) } : nil
            // Stop and the lock call the Mac off at once, also while this device still looks.
            let (here, onMac) = await withTaskCancellationHandler {
                let here = await means.gather(one)
                if here == nil { asked?.cancel() }
                return (here, await asked?.value ?? [])
            } onCancel: { asked?.cancel() }
            guard let here, isCurrent(turn) else { return nil }
            // Through everything there is, so never here.
            let found = left(await Task.detached(priority: .userInitiated) {
                YapMakimaSearch.ranked(one, in: here.sources + onMac, meaning: here.meaning)
            }.value)
            guard isCurrent(turn) else { return nil }
            if !found.isEmpty { return (found, index == 0 ? .exact : .near) }
        }
        return ([], .nothing)
    }

    /// Without what was deleted since she began.
    private func left(_ sources: [YapMakimaSource]) -> [YapMakimaSource] {
        forgotten.isEmpty ? sources : sources.filter { one in !forgotten.contains { $0(one) } }
    }

    private func answer(_ mine: YapMakimaTurn) async -> Reply? {
        guard let means else { return nil }
        let turn = turn, text = mine.text
        let isApproved = means.isCommand(text)
        if let command = isApproved ? text : YapMakimaCommand.read(text) {
            if !isApproved, let mac = means.mac(), let name = YapMakimaCommand.shortcut(in: command) { return propose(name, on: mac) }
            if let deed = await acting({ await means.act(command) }) { return Reply(deed: deed) }
        }
        guard isCurrent(turn) else { return nil }

        // Said back at once, and to nobody else.
        let inlineCtx = inlineContexts.removeValue(forKey: mine.id)
        if inlineCtx == nil, let small = YapMakimaSmallTalk.reply(to: text) { return Reply(text: small) }

        // Multi-step native tool-calling agent path when a journal tool engine & capable agent writer are available.
        if let engine = means.journalEngine?(), let stepProvider = means.agentStep {
            let history = YapMakimaMemory(turns, for: mine.id, room: .agent, now: now()).exchanges
            for backend in means.priority().order {
                guard let writer = means.writers.first(where: { $0.backend == backend && $0.isReady() }),
                      let step = stepProvider(backend)
                else { continue }
                let id = UUID(), where_ = YapMakimaPlace(backend, name: writer.by())
                (writing, partial, draftSoFar, place) = (id, nil, nil, where_)
                at(.finding)
                let agentResult = await YapMakimaAgent.run(
                    question: text,
                    history: history,
                    engine: engine,
                    now: now(),
                    inlineContext: inlineCtx,
                    isOpen: { [weak self] in
                        self?.writing == id && self?.isCurrent(turn) == true
                    },
                    onStage: { [weak self] label in
                        if self?.writing == id { self?.at(.working(label)) }
                    },
                    onStreamText: { [weak self] cleanText in
                        guard let self, self.writing == id, self.isCurrent(turn) else { return false }
                        guard !cleanText.isEmpty else { return true }
                        var hers = self.partial ?? YapMakimaTurn(isMine: false, at: self.next(), text: cleanText)
                        (hers.text, hers.answers) = (cleanText, self.isApart(mine.id))
                        if case .finding = self.stage { self.at(.writing(by: where_.elsewhere)) }
                        self.partial = hers
                        return true
                    },
                    step: step
                )
                guard isCurrent(turn) else { return nil }
                if let agentResult, !agentResult.text.isEmpty {
                    let there = YapMakimaPlace(backend, name: agentResult.by ?? where_.name)
                    place = there
                    return Reply(text: agentResult.text, sources: agentResult.sources, place: there)
                }
                (writing, partial, draftSoFar) = (nil, nil, nil)
            }
        }

        // What it is about, by itself or with what was said before.
        let asked = YapMakimaQuestion(text, known: means.known(), now: now()), question = asked.following(last)
        // "The third one" is of the last answer that had three.
        let least = max(0, question.place ?? 0)
        let listed = turns.last { !$0.isMine && $0.sources.count > least } ?? turns.last { !$0.isMine && !$0.sources.isEmpty }
        var before = asked.leansBack || !asked.isAnswerable ? Array((listed?.sources ?? []).prefix(6)) : []
        last = question
        var found: [YapMakimaSource] = [], fit = YapMakimaPrompt.Fit.exact, focus: YapMakimaSource?
        if let place = question.place, !before.isEmpty, place < before.count { focus = before[place < 0 ? before.count - 1 : place] }
        // One of the things that were just said: what was said around it.
        let next = focus.map { YapMakimaQuestion.around($0.at) } ?? question
        if next.isAnswerable {
            at(.finding)
            guard let there = await look(next, means, widens: before.isEmpty) else { return nil }
            (found, fit) = there
            if !before.isEmpty { fit = .exact }
            func drop() { found.removeAll { one in before.contains { $0.id == one.id } } }
            drop()
            // All of that was said already. What else there is, is from another time.
            if found.isEmpty, question.wantsOthers {
                for one in question.wider where found.isEmpty {
                    guard let there = await look(one, means, widens: false) else { return nil }
                    (found, fit) = (there.found, .near)
                    drop()
                }
                if found.isEmpty { fit = .exact }
            }
        }

        /// Something may be deleted at every wait. False when that leaves nothing to answer from, or when "the second
        /// one" would be another one by now.
        func isStillThere() -> Bool {
            let (had, had2) = (before.count, found.count)
            (before, found) = (left(before), left(found))
            if question.place != nil, before.count < had { return false }
            return !(before.isEmpty && found.isEmpty) || had + had2 == 0
        }

        for backend in means.priority().order {
            for writer in means.writers where writer.backend == backend && writer.isReady() {
                guard isStillThere() else { return Reply(text: YapMakimaTurn.gone) }
                // The best of them for a small one, and not the oldest.
                let some = before + YapMakimaSearch.best(found, max(0, writer.room.lines - before.count))
                let prompt = YapMakimaPrompt(
                    question, some, fit: fit, memory: YapMakimaMemory(turns, for: mine.id, room: writer.room, now: now()), room: writer.room, now: now())
                let id = UUID(), where_ = YapMakimaPlace(backend, name: writer.by())
                let toolbox = YapMakimaToolbox(
                    prompt, canRunOnMac: means.mac() != nil, known: means.known,
                    mayGoOn: { [weak self] in self?.writing == id && self?.gate.isLocked == false },
                    look: { [weak self] one in
                        self?.at(.finding)
                        let found = await self?.look(one, means)
                        if self?.writing == id { self?.at(.writing(by: where_.elsewhere)) }
                        return found
                    })
                (writing, partial, draftSoFar, place) = (id, nil, nil, where_)
                self.toolbox = toolbox
                at(.writing(by: where_.elsewhere))
                let written = await writer.write(toolbox) { [weak self] raw in self?.show(raw, of: id, toolbox, for: mine.id) ?? false }
                guard isCurrent(turn) else { return nil }
                if let name = toolbox.shortcut, let mac = means.mac() {
                    (partial, draftSoFar) = (nil, nil)
                    return propose(name, on: mac)
                }
                if let written, let answer = YapMakimaAnswer(written.text, prompt, lines: toolbox.lines) {
                    let there = YapMakimaPlace(backend, name: written.by ?? where_.name)
                    place = there
                    // It says that there is nothing. In words that help, and with what to try.
                    let isNothing = question.isAnswerable && answer.sources.isEmpty && !answer.text.hasSuffix("?")
                    return isNothing && toolbox.lines.isEmpty ? Reply(text: YapMakimaAnswer.nothing(question), place: there) : Reply(answer, place: there)
                }
                // It could not, or nothing of it could be traced back. The next one begins on an empty page.
                (writing, partial, draftSoFar) = (nil, nil, nil)
            }
        }

        // Nobody wrote anything: the lines are the answer.
        place = nil
        guard isStillThere() else { return Reply(text: YapMakimaTurn.gone) }
        if let focus { return Reply(YapMakimaAnswer.excerpts(.around(focus.at), [focus] + YapMakimaSearch.best(found, YapMakimaAnswer.mostCards - 1), again: true)) }
        if !found.isEmpty { return Reply(YapMakimaAnswer.excerpts(question, YapMakimaSearch.best(found, YapMakimaPrompt.Room.computer.lines), fit: fit)) }
        if !before.isEmpty { return Reply(YapMakimaAnswer.excerpts(question, before, again: true)) }
        return Reply(text: YapMakimaAnswer.nothing(question))
    }

    // MARK: What is in it

    /// Later than the one before, whatever the clock says.
    private func next() -> Date { max(now(), turns.last.map { $0.at.addingTimeInterval(0.001) } ?? .distantPast) }

    private func say(_ reply: Reply, as id: Data? = nil, answers: Data? = nil) {
        var hers = YapMakimaTurn(id: id ?? YapMesh.randomBytes(16), isMine: false, at: next(), text: reply.text)
        (hers.sources, hers.asks, hers.answers) = (reply.sources, reply.asks, answers)
        (hers.backend, hers.by) = (reply.place?.backend, reply.place?.name ?? reply.by)
        add(hers)
    }

    private func add(_ one: YapMakimaTurn, voice: Data? = nil) {
        turns = Array((turns + [one]).suffix(YapMakimaStore.mostTurns))
        keep([one], voice: voice)
        if !one.isMine, !isSeen { unread += 1 }
    }

    private func keep(_ changed: [YapMakimaTurn], voice: Data? = nil) {
        guard !isUnreadable else { return }
        attempt { try await $0.save(changed, voice: voice) }
    }

    private func attempt(_ body: @escaping (YapMakimaStore) async throws -> Void) {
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
    public func forget(where isGone: @escaping (YapMakimaSource) -> Bool) {
        guard !gate.isLocked else { return owed.append(isGone) }
        // What she looks through now was read before this, and is asked for it again before anybody is given it.
        if isAnswering { forgotten.append(isGone) }
        func without(_ all: [YapMakimaTurn]) -> [YapMakimaTurn] {
            all.filter { $0.sources.contains(where: isGone) }.map { one in
                var one = one
                (one.text, one.sources) = (YapMakimaTurn.gone, [])
                return one
            }
        }
        func put(_ changed: [YapMakimaTurn], in chat: YapMakimaChat) {
            for one in changed { if let place = chat.turns.firstIndex(where: { $0.id == one.id }) { chat.turns[place] = one } }
        }
        // Off the page in the same turn: the next question goes on from what is there.
        let shown = without(turns), hasAll = hasLoaded
        // An answer is being written from it, or from what she said of it before: not a word of that stays.
        if isAnswering, let toolbox, toolbox.lines.contains(where: isGone) || !shown.isEmpty && !toolbox.prompt.memory.exchanges.isEmpty {
            (partial, draftSoFar) = (nil, nil)
            stop()
            say(Reply(text: YapMakimaTurn.gone))
        }
        put(shown, in: self)
        guard store.isThere else { return }
        let turn = turn
        Task { @MainActor [weak self, store] in
            var changed = shown
            do {
                // It may never have been opened since Yap was.
                if !hasAll {
                    changed = without(try await store.read().turns)
                    changed += shown.filter { one in !changed.contains { $0.id == one.id } }
                }
                guard !changed.isEmpty else { return }
                try await store.save(changed)
            } catch {
                // The lock came on in the middle of it: done when it is off, and again if it is by now.
                if let self, self.turn != turn || self.gate.isLocked { self.forget(where: isGone) }
                return
            }
            guard let self, self.isCurrent(turn) else { return }
            put(changed, in: self)
        }
    }
}

// MARK: - As any other chat

extension YapMakimaTurn {
    /// The same, said at another time: something else was said while it was being written.
    init(_ one: YapMakimaTurn, at: Date) {
        self.init(id: one.id, isMine: one.isMine, at: at, text: one.text)
        (sources, by, backend, isStopped, asks, answers) = (one.sources, one.by, one.backend, one.isStopped, one.asks, one.answers)
    }

    func message(among turns: [YapMakimaTurn]) -> YapMeshMessage {
        let quoted = answers.map { id -> YapMeshQuote in
            let one = turns.first { $0.id == id }
            return YapMeshQuote(id: id, isMine: one?.isMine ?? false, body: one?.body)
        }
        return YapMeshMessage(
            id: id, conversation: Data("lyla".utf8), author: isMine ? "" : YapMakima.id, authorDevice: Data(), isMine: isMine,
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

public extension YapMakimaChat {
    /// With what she is writing, as it is so far.
    var messages: [YapMeshMessage] { (turns + (partial.map { [$0] } ?? [])).map { $0.message(among: turns) } }

    /// Her row in the list, first of all.
    var conversation: YapMeshConversation {
        YapMeshConversation(
            id: Data("lyla".utf8), peer: YapMakima.id, title: YapMakima.card.name, address: .person(YapMakima.card), lastMessage: turns.last?.message(among: []),
            unreadCount: unread, sortTime: turns.last.map { YapMeshClock.hlc($0.at) } ?? 0, isPinned: true, draft: draft)
    }

    func turn(_ id: Data) -> YapMakimaTurn? { turns.first { $0.id == id } }

    /// What her chat offers before anything was asked, from what can be looked through for a question now. Nothing
    /// under Privacy Lock, and nothing that was worked out before it came on.
    ///
    /// - Parameter hasMore: there is something older than what is looked at here, so the record is not empty.
    func suggestions(hasMore: Bool = false) async -> YapMakimaSuggestions {
        guard !isLocked, let means else { return YapMakimaSuggestions([], isLocked: true) }
        let now = now()
        // This week, and yesterday when the week began today.
        guard let recent = await means.gather(YapMakimaQuestion("in the last 8 days", known: [], now: now)), !isLocked else {
            return YapMakimaSuggestions([], isLocked: true)
        }
        var heard = recent.sources.map { YapMakimaSuggestions.Heard(at: $0.at, speaker: $0.speaker, isMeeting: $0.kind == .meeting) }
        if heard.isEmpty, hasMore { heard.append(.init(at: .distantPast)) }
        return YapMakimaSuggestions(heard, isLocked: isLocked, now: now)
    }
}
