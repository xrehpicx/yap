import Foundation

/// Polishes a take one clause at a time and keeps what it has finished.
///
/// A pause used to start one rewrite of the whole take, and speaking on threw it away. Here the
/// clauses already said go on being polished while the speaker carries on, each at most once, so
/// by key-up only the last few words are left to do.
///
/// Every clause is its own request with no shared request group: the engine drops the older of
/// two requests in one group, which is right for two versions of a sentence and wrong for two
/// different sentences. Work nobody wants any more is ended by cancelling its task.
actor ClausePolisher {
    struct Request: Sendable, Equatable {
        let text: String
        let priority: String?
    }

    /// nil means the engine gave no answer, so the clause may be asked for again. An answer that
    /// was turned down by the safety checks comes back as the text itself, and that is final.
    typealias Polish = @Sendable (Request) async -> String?

    private struct Running {
        let id: UInt64
        let task: Task<Void, Never>
    }

    private var ledger = ClauseLedger()
    private var running: [ClauseLedger.Key: Running] = [:]
    private var nextID: UInt64 = 0

    var lockedCount: Int { ledger.count }

    func beginTake(_ takeID: UInt64) {
        cancelAll()
        ledger.reset(takeID: takeID)
    }

    /// Ends all outstanding work. What is already locked stays.
    func cancelAll() {
        for entry in running.values { entry.task.cancel() }
        running.removeAll(keepingCapacity: true)
    }

    /// The speaker went on. A clause that reads as finished keeps being polished; half a
    /// sentence is about to change, so its polish would be wasted.
    func releaseUnfinished() {
        for (key, entry) in running where !Self.isFinished(key) {
            entry.task.cancel()
            running.removeValue(forKey: key)
        }
    }

    private static func isFinished(_ key: ClauseLedger.Key) -> Bool {
        key.ending.last.map { ".!?\"')]”’,;:".contains($0) } ?? false
    }

    /// `text` with every clause polished, reusing whatever is locked or already being worked on.
    func polish(
        _ text: String, takeID: UInt64, scope: Int, priority: String?, using polish: @escaping Polish
    ) async -> String {
        if takeID != ledger.takeID { beginTake(takeID) }
        let clauses = ClauseSplitter.split(text)
        let keys = clauses.map { ClauseLedger.key(for: $0.text, scope: scope) }

        // The recognizer changed its mind about these words, or the speaker took them back.
        let wanted = Set(keys)
        for (key, entry) in running where !wanted.contains(key) {
            entry.task.cancel()
            running.removeValue(forKey: key)
        }
        for (clause, key) in zip(clauses, keys)
        where clause.polishable && ledger.text(for: key, takeID: takeID) == nil && running[key] == nil {
            start(clause.text, key: key, takeID: takeID, priority: priority, using: polish)
        }
        for key in keys {
            guard !Task.isCancelled else { break }
            await running[key]?.task.value
        }
        return assemble(clauses, keys: keys, takeID: takeID)
    }

    /// `text` with the clauses locked so far, and the rest as it came. Starts and awaits nothing.
    func settled(_ text: String, takeID: UInt64, scope: Int) -> String {
        guard takeID == ledger.takeID, ledger.count > 0 else { return text }
        let clauses = ClauseSplitter.split(text)
        return assemble(clauses, keys: clauses.map { ClauseLedger.key(for: $0.text, scope: scope) }, takeID: takeID)
    }

    private func assemble(_ clauses: [ClauseSplitter.Clause], keys: [ClauseLedger.Key], takeID: UInt64) -> String {
        zip(clauses, keys).map { clause, key in
            let locked = clause.polishable ? ledger.text(for: key, takeID: takeID) : nil
            return (locked.map { Self.matchingOpening(of: clause.text, in: $0) } ?? clause.text) + clause.separator
        }.joined()
    }

    /// The recognizer may since have joined or split the sentence, which moves only its capital.
    private static func matchingOpening(of source: String, in locked: String) -> String {
        guard let wanted = source.first, let has = locked.first, wanted != has,
              wanted.lowercased() == has.lowercased() else { return locked }
        return String(wanted) + locked.dropFirst()
    }

    private func start(
        _ source: String, key: ClauseLedger.Key, takeID: UInt64, priority: String?, using polish: @escaping Polish
    ) {
        nextID &+= 1
        let id = nextID
        let task = Task(priority: .userInitiated) {
            let answer = await polish(Request(text: source, priority: priority))
            self.finish(id: id, key: key, source: source, answer: Task.isCancelled ? nil : answer, takeID: takeID)
        }
        running[key] = Running(id: id, task: task)
    }

    private func finish(id: UInt64, key: ClauseLedger.Key, source: String, answer: String?, takeID: UInt64) {
        if running[key]?.id == id { running.removeValue(forKey: key) }
        guard let answer else { return }
        ledger.lock(ClauseSplitter.restoringEdges(of: source, in: answer), for: key, takeID: takeID)
    }
}
