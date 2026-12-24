import Foundation

// Asks the engines for a Catch-Up, the best first, and falls back to quoting.

/// A language model that can write a Catch-Up. The app hands these over; none is in this folder.
public protocol YapCatchUpEngine: Sendable {
    var id: YapCatchUpEngineID { get }
    /// The model by name: "Gemma 4 E2B". Read after an answer, so it is the one that gave it.
    var modelName: String? { get }
    /// In tokens, the instructions and the answer included.
    var contextSize: Int { get }
    /// How long one answer may take, and all of them together.
    var answerTimeout: TimeInterval { get }
    var totalTimeout: TimeInterval { get }
    /// Why it cannot be asked now. `sample` is some of what was said, to tell the language by.
    func unavailability(for sample: String) async -> YapCatchUpFailure?
    /// The answer as it came: JSON.
    func answer(_ prompt: YapCatchUpPrompt) async -> Result<String, YapCatchUpFailure>
}

public struct YapCatchUpRequest: Sendable {
    public var windowMinutes: Int
    public var turns: [YapCatchUpTurn]
    public var now: Date
    /// What the listener is called by the others.
    public var listenerNames: [String]
    /// Audio at the end of the window that nobody has transcribed.
    public var missingSeconds: Double
    /// All engines together get no longer than this.
    public var timeout: TimeInterval
    /// The most lines that are quoted when nobody writes it. Photos may take the place of some.
    public var quoteLimit: Int

    public init(
        windowMinutes: Int, turns: [YapCatchUpTurn], now: Date, listenerNames: [String] = [], missingSeconds: Double = 0,
        timeout: TimeInterval = 60, quoteLimit: Int = YapCatchUpExtractive.itemLimit
    ) {
        self.windowMinutes = windowMinutes
        self.turns = turns
        self.now = now
        self.listenerNames = listenerNames
        self.missingSeconds = missingSeconds
        self.timeout = timeout
        self.quoteLimit = quoteLimit
    }
}

public struct YapCatchUpResult: Sendable {
    public struct Attempt: Equatable, Sendable {
        public var engine: YapCatchUpEngineID
        /// Nil for the one that wrote the card.
        public var failure: YapCatchUpFailure?
        public var milliseconds: Int
    }

    public var digest: YapCatchUpDigest
    public var attempts: [Attempt] = []
    public var chunks = 0
    public var promptTokens = 0
    public var kept = 0
    public var dropped = 0
    public var milliseconds = 0
    /// Something was locked or forgotten while a model was reading it. Nothing of what was said is in here.
    public var isWithdrawn = false

    /// False for what stands in for a model that may well answer the next time.
    public var isWorthKeeping: Bool {
        digest.engine != .extractive || !attempts.contains { $0.failure?.isTransient == true }
    }

    /// What may be logged: how much, how long and which engine. Never a word or a name.
    public var telemetry: [(key: String, value: String)] {
        let kinds = YapCatchUpSpeaker.Kind.allCases.map { kind in
            "\(kind.rawValue):\(digest.speakers.filter { $0.speaker.kind == kind }.reduce(0) { $0 + $1.words })"
        }
        return [
            ("window", "\(digest.windowMinutes)m"), ("turns", "\(digest.turnCount)"), ("words", "\(digest.wordCount)"),
            ("words_by", kinds.joined(separator: ",")), ("missing_s", "\(Int(digest.missingSeconds))"), ("engine", digest.engine.rawValue),
            ("attempts", attempts.map { "\($0.engine.rawValue):\($0.failure?.rawValue ?? "ok"):\($0.milliseconds)ms" }.joined(separator: ",")),
            ("chunks", "\(chunks)"), ("prompt_tokens", "\(promptTokens)"), ("kept", "\(kept)"), ("dropped", "\(dropped)"), ("ms", "\(milliseconds)"),
        ].filter { !$0.value.isEmpty }
    }

    public var telemetryLine: String { telemetry.map { "\($0.key)=\($0.value)" }.joined(separator: " ") }
}

public final class YapCatchUpRouter: @unchecked Sendable {
    private struct Note {
        var turnID: String
        var text: String
    }

    private let engines: [any YapCatchUpEngine]
    private let lock = NSLock()
    /// Notes on older stretches, so that opening it again boils down only what is new. In memory
    /// only, and gone with `clear`.
    private var notes: [Int: [Note]] = [:]
    private var noteOrder: [Int] = []
    private var epoch = 0
    private static let maxNotes = 24

    /// - Parameter engines: the best first.
    public init(engines: [any YapCatchUpEngine]) { self.engines = engines }

    /// Forgets every note, those still being taken included.
    public func clear() {
        lock.lock()
        notes = [:]
        noteOrder = []
        epoch += 1
        lock.unlock()
    }

    /// What was said, quoted. At once, and without a model.
    public static func quick(_ request: YapCatchUpRequest) -> YapCatchUpResult {
        let card = YapCatchUpExtractive.card(request.turns, listenerNames: request.listenerNames, limit: max(1, request.quoteLimit))
        return YapCatchUpResult(digest: YapCatchUpDigest(request, card: card, engine: .extractive))
    }

    /// The card of the first engine whose answer holds up, or the quotes. Always answers, with
    /// nothing in it when something was locked or forgotten while an engine was reading (`isWithdrawn`).
    public func run(_ request: YapCatchUpRequest) async -> YapCatchUpResult {
        let started = Date()
        var result = Self.quick(request)
        defer { result.milliseconds = Self.milliseconds(since: started) }
        guard result.digest.wordCount > YapCatchUpPacker.modelAbove else {
            result.digest.notice = .thinInput
            result.milliseconds = Self.milliseconds(since: started)
            return result
        }
        let lines = YapCatchUpPacker.lines(request.turns)
        let sample = YapCatchUpPrompt.sample(lines)
        let deadline = started.addingTimeInterval(request.timeout)
        for engine in engines {
            guard !Task.isCancelled, Date() < deadline else { break }
            let asked = Date()
            let outcome: Result<Answer, YapCatchUpFailure>
            var wasShown = false
            if let why = await engine.unavailability(for: sample) {
                outcome = .failure(why)
            } else {
                wasShown = true
                outcome = await ask(engine, lines, request, until: min(deadline, asked.addingTimeInterval(engine.totalTimeout)))
            }
            switch outcome {
            case .failure(let failure):
                result.attempts.append(.init(engine: engine.id, failure: failure, milliseconds: Self.milliseconds(since: asked)))
                // Closed before it was asked, the engine is only not to be used. Closed while it was
                // reading, these very words were muted or forgotten: no other engine gets them, and
                // they are not quoted either.
                if wasShown, failure == .privacyClosed { return Self.withdrawn(request, attempts: result.attempts, since: started) }
                if result.digest.notice == nil { result.digest.notice = failure }
            case .success(let answer):
                result.attempts.append(.init(engine: engine.id, failure: nil, milliseconds: Self.milliseconds(since: asked)))
                let notice = result.digest.notice
                result.digest = YapCatchUpDigest(request, card: answer.checked.card, engine: engine.id, engineName: engine.modelName)
                result.digest.notice = notice
                result.digest.isTrimmed = answer.isTrimmed
                result.chunks = answer.chunks
                result.promptTokens = answer.promptTokens
                result.kept = answer.checked.kept
                result.dropped = answer.checked.dropped
                result.milliseconds = Self.milliseconds(since: started)
                return result
            }
        }
        result.milliseconds = Self.milliseconds(since: started)
        return result
    }

    private static func withdrawn(_ request: YapCatchUpRequest, attempts: [YapCatchUpResult.Attempt], since started: Date) -> YapCatchUpResult {
        var empty = request
        empty.turns = []
        empty.missingSeconds = 0
        var result = YapCatchUpResult(digest: YapCatchUpDigest(empty, card: YapCatchUpCard(), engine: .extractive))
        result.digest.notice = .privacyClosed
        result.attempts = attempts
        result.isWithdrawn = true
        result.milliseconds = milliseconds(since: started)
        return result
    }

    private static func milliseconds(since date: Date) -> Int { max(0, Int(Date().timeIntervalSince(date) * 1000)) }

    // MARK: One engine

    private struct Answer {
        var checked: YapCatchUpValidator.Checked
        var chunks = 0
        var promptTokens = 0
        var isTrimmed = false
    }

    private func ask(
        _ engine: any YapCatchUpEngine, _ lines: [YapCatchUpLine], _ request: YapCatchUpRequest, until deadline: Date
    ) async -> Result<Answer, YapCatchUpFailure> {
        let budget = YapCatchUpPacker.inputTokens(contextSize: engine.contextSize)
        let first = await ask(engine, lines, request, budget: budget, until: deadline)
        // Counted wrong: once more with half.
        guard case .failure(.contextExceeded) = first else { return first }
        return await ask(engine, lines, request, budget: budget / 2, until: deadline)
    }

    private func ask(
        _ engine: any YapCatchUpEngine, _ lines: [YapCatchUpLine], _ request: YapCatchUpRequest, budget: Int, until deadline: Date
    ) async -> Result<Answer, YapCatchUpFailure> {
        let plan = YapCatchUpPacker.plan(lines, now: request.now, budget: budget)
        var tokens = 0
        func reply(_ prompt: YapCatchUpPrompt) async -> Result<YapCatchUpDraft, YapCatchUpFailure> {
            tokens += YapCatchUpPacker.tokens(prompt.instructions + prompt.text)
            let seconds = min(engine.answerTimeout, deadline.timeIntervalSinceNow)
            guard !Task.isCancelled else { return .failure(.cancelled) }
            guard seconds > 0 else { return .failure(.timeout) }
            let raw = await YapCatchUpRace.first(within: seconds) { await engine.answer(prompt) }
            guard !Task.isCancelled else { return .failure(.cancelled) }
            switch raw {
            case nil: return .failure(.timeout)
            case .failure(let failure): return .failure(failure)
            case .success(let text): return YapCatchUpDraft.parse(text).map { .success($0) } ?? .failure(.invalidOutput)
            }
        }

        var older: [(line: YapCatchUpLine, text: String)] = []
        for chunk in plan.chunks {
            let key = fingerprint(chunk, engine: engine.id)
            if let known = known(key, chunk) {
                older += known
                continue
            }
            let asked = currentEpoch
            switch await reply(.notes(chunk, listenerNames: request.listenerNames, now: request.now)) {
            case .success(let draft):
                let taken = YapCatchUpValidator.notes(from: draft, lines: chunk, listenerNames: request.listenerNames)
                if taken.isEmpty { older += quotes(chunk) } else {
                    older += taken
                    remember(taken, key: key, epoch: asked)
                }
            // What the model would not or could not note down is quoted instead.
            case .failure(.guardrail), .failure(.refusal), .failure(.invalidOutput):
                older += quotes(chunk)
            case .failure(let failure):
                return .failure(failure)
            }
        }
        let limit = YapCatchUpPacker.itemLimit(words: YapCatchUpPacker.wordCount(request.turns))
        let prompt = YapCatchUpPrompt.card(
            notes: older, verbatim: plan.verbatim, listenerNames: request.listenerNames, itemLimit: limit, now: request.now)
        switch await reply(prompt) {
        case .failure(let failure): return .failure(failure)
        case .success(let draft):
            return YapCatchUpValidator.card(from: draft, lines: lines, itemLimit: limit, listenerNames: request.listenerNames).map {
                Answer(checked: $0, chunks: plan.chunks.count, promptTokens: tokens, isTrimmed: plan.isTrimmed)
            }
        }
    }

    private func quotes(_ chunk: [YapCatchUpLine]) -> [(line: YapCatchUpLine, text: String)] {
        chunk.sorted { YapCatchUpExtractive.salience($0.text) > YapCatchUpExtractive.salience($1.text) }.prefix(4)
            .sorted { $0.number < $1.number }.map { ($0, YapCatchUpText.clipped($0.text, to: 160)) }
    }

    // MARK: Notes

    private var currentEpoch: Int {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    private func fingerprint(_ chunk: [YapCatchUpLine], engine: YapCatchUpEngineID) -> Int {
        var hasher = Hasher()
        hasher.combine(engine)
        for line in chunk {
            hasher.combine(line.turnIDs)
            hasher.combine(line.speaker)
            hasher.combine(line.text)
        }
        return hasher.finalize()
    }

    private func known(_ key: Int, _ chunk: [YapCatchUpLine]) -> [(line: YapCatchUpLine, text: String)]? {
        lock.lock()
        defer { lock.unlock() }
        return notes[key]?.compactMap { note in
            chunk.first { $0.turnIDs.contains(note.turnID) }.map { ($0, note.text) }
        }
    }

    private func remember(_ taken: [(line: YapCatchUpLine, text: String)], key: Int, epoch asked: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == asked else { return }
        notes[key] = taken.map { Note(turnID: $0.line.turnIDs[0], text: $0.text) }
        noteOrder.append(key)
        while noteOrder.count > Self.maxNotes { notes[noteOrder.removeFirst()] = nil }
    }
}

/// An answer, or nil once the time is up or nobody waits any more, also when the work does not
/// heed its cancellation.
enum YapCatchUpRace {
    private final class First<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var answer: Value??
        private var waiting: CheckedContinuation<Value?, Never>?

        func give(_ value: Value?) {
            lock.lock()
            guard answer == nil else { return lock.unlock() }
            answer = .some(value)
            let waiting = waiting
            self.waiting = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }

        func wait(_ continuation: CheckedContinuation<Value?, Never>) {
            lock.lock()
            if let answer {
                lock.unlock()
                return continuation.resume(returning: answer)
            }
            waiting = continuation
            lock.unlock()
        }
    }

    static func first<Value: Sendable>(within seconds: TimeInterval, _ work: @escaping @Sendable () async -> Value) async -> Value? {
        let first = First<Value>()
        let working = Task.detached(priority: .userInitiated) { first.give(await work()) }
        let clock = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            first.give(nil)
        }
        defer {
            working.cancel()
            clock.cancel()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { first.wait($0) }
        } onCancel: {
            first.give(nil)
        }
    }
}
