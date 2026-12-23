import Foundation

/// What the Meetings and Ambient pages may show as "Related", decided on the main thread.
///
/// A related line is something that was said, so it leaves the screen the moment the session it is
/// from is sealed, forgotten, deleted or edited, and not when a search has come back. Everything
/// found carries the `generation` it was searched in. Whatever may have changed what can be read
/// raises it, and what was found before, or is still being looked for, is no good from then on.
struct MeetingRelatedGate: Equatable, Sendable {
    /// Only goes up. Part of the pages' task ids: they search again when it does.
    private(set) var generation = 0
    /// Sessions being sealed or forgotten right now. The list of sessions, and the disk, still
    /// have them as they were. Counted: one may be sealed and forgotten at the same time.
    private var withheld: [String: Int] = [:]
    /// The same for every Ambient session.
    private var withheldAmbient = 0

    /// Nothing found so far may be shown any more.
    mutating func withdraw() { generation += 1 }

    /// `ids`, or every Ambient session when `nil`, until `release` is called with the same.
    mutating func withhold(_ ids: Set<String>?) {
        generation += 1
        guard let ids else { withheldAmbient += 1; return }
        for id in ids { withheld[id, default: 0] += 1 }
    }

    /// It is done, or it failed. What is on disk decides again.
    mutating func release(_ ids: Set<String>?) {
        generation += 1
        guard let ids else { withheldAmbient = max(0, withheldAmbient - 1); return }
        for id in ids {
            let left = (withheld[id] ?? 0) - 1
            withheld[id] = left > 0 ? left : nil
        }
    }

    func allows(_ record: MeetingSessionRecord) -> Bool {
        !record.isEncrypted && withheld[record.id] == nil && !(record.isAmbient && withheldAmbient > 0)
    }
}

/// One search for related sessions. Made on the main thread at the moment the sessions it is to
/// look through are read; `find` belongs off it.
struct MeetingRelatedSearch: Sendable {
    let gate: MeetingRelatedGate
    let index: YapSemanticSearchIndex
    let ticket: YapSemanticSearchIndex.Ticket
    private let library: MeetingSearchIndex

    init?(gate: MeetingRelatedGate, library: MeetingSearchIndex) {
        guard let index = library.semantics, let ticket = index.ticket() else { return nil }
        self.gate = gate
        self.library = library
        self.index = index
        self.ticket = ticket
    }

    /// Not being sealed or forgotten, and with the words it has now.
    private func allows(_ record: MeetingSessionRecord, _ gate: MeetingRelatedGate) -> Bool {
        gate.allows(record) && !library.isBehind(record)
    }

    func find(
        _ query: String, in records: [MeetingSessionRecord], besides exact: Set<String>
    ) -> [MeetingSemanticSearch.Related] {
        MeetingSemanticSearch.related(
            to: query, in: records.filter { allows($0, gate) }, besides: exact, index: index, ticket: ticket)
    }

    /// `found`, held to how things are now: the sessions there are, the vault, the disk. `nil` when
    /// something changed since the search was made; the page is about to search again.
    func admit(
        _ found: [MeetingSemanticSearch.Related], gate now: MeetingRelatedGate, sessions: [MeetingSessionRecord]
    ) -> MeetingRelatedResults? {
        guard now.generation == gate.generation else { return nil }
        guard !found.isEmpty else { return MeetingRelatedResults(found: [], generation: now.generation) }
        let ids = Set(found.map(\.record.id))
        let live = Dictionary(
            sessions.lazy.filter { ids.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Set(index.current(found.map(\.hit), ticket: ticket).map(\.documentID))
        var evicted: [String] = []
        let admitted = found.filter { one in
            guard let record = live[one.record.id], current.contains(record.id), allows(record, now) else { return false }
            // One look at the folder of each: there are a dozen at most. If it was sealed,
            // deleted, or edited on disk since background search, evict its vectors immediately so
            // neither this ticket nor any cached vector survives.
            guard MeetingSemanticSearch.text(of: record) == MeetingSemanticSearch.text(of: one.record),
                  MeetingSemanticSearch.isReadable(record) else {
                evicted.append(record.id)
                return false
            }
            return true
        }
        if !evicted.isEmpty { index.evict(evicted) }
        return MeetingRelatedResults(found: admitted, generation: now.generation)
    }
}

/// What a page keeps of what was found. Read it with `shown`: it is empty as soon as the gate has
/// moved on, also in a page that has not been told yet.
struct MeetingRelatedResults: Sendable {
    private let found: [MeetingSemanticSearch.Related]
    private let generation: Int

    init(found: [MeetingSemanticSearch.Related] = [], generation: Int = -1) {
        self.found = found
        self.generation = generation
    }

    func shown(_ gate: MeetingRelatedGate) -> [MeetingSemanticSearch.Related] {
        generation == gate.generation ? found : []
    }
}

/// Tells the store on the main thread that the index forgot something, at once when it is on it
/// already. Many at a time, as after a new voice is matched everywhere, are told once.
final class MeetingRelatedWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isPending = false
    private var token: NSObjectProtocol?

    init(_ index: MeetingSearchIndex, onForget: @escaping () -> Void) {
        nonisolated(unsafe) let onForget = onForget
        token = NotificationCenter.default.addObserver(forName: MeetingSearchIndex.didForget, object: index, queue: nil) { [weak self] _ in
            if Thread.isMainThread { return onForget() }
            guard let self, self.lock.withLock({ defer { self.isPending = true }; return !self.isPending }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.isPending = false }
                onForget()
            }
        }
    }

    deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }
}
