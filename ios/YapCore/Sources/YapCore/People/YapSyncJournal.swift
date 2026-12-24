import Foundation

// What came in from another device, and the way back.
//
// Every sync that changes something here leaves a receipt: which device, when, what, and what was
// here before. The user's own devices are trusted: their changes are applied and can be taken back
// for thirty days. Somebody else's device is not: what it says about a person, and any word it
// would change, waits until the user accepts it. (Yap on iPhone syncs only with the user's own
// Macs so far. The Mac keeps the same two tiers in its `SyncProvenanceLedger`.)
//
// A transcript is noted by its id and never by its words, so that deleting one deletes all of it.

public enum YapSyncTrust: String, Codable, Sendable {
    case ownDevice
    case otherPerson
}

public struct YapSyncReceiptItem: Codable, Equatable, Identifiable, Sendable, YapPrivateContent {
    public enum Kind: String, Codable, Sendable, CaseIterable { case transcript, person, word, moment }
    public enum Change: String, Codable, Sendable { case add, update, remove }
    public enum Status: String, Codable, Sendable { case added, needsReview, reverted }

    /// What there was, or what came. Nothing of a transcript but which one it is.
    enum Value: Codable, Equatable, Sendable {
        case dictation(UUID)
        case turns([UUID])
        case vocabulary(YapVocabularyEntry)
        case snippet(YapSnippet)
        case correction(YapLearnedCorrection)
        case person(YapVoiceprintProfile)

        var vocabulary: YapVocabularyEntry? { if case .vocabulary(let entry) = self { entry } else { nil } }
        var snippet: YapSnippet? { if case .snippet(let snippet) = self { snippet } else { nil } }
        var correction: YapLearnedCorrection? { if case .correction(let correction) = self { correction } else { nil } }
    }

    public var id: String
    public var kind: Kind
    public var change: Change
    public internal(set) var status: Status
    var before: Value?
    var after: Value?

    /// "Supabase", "cloud → Claude", "Maya". `nil` for a transcript, and while Privacy Lock is on.
    public var title: String? {
        switch after ?? before {
        case .vocabulary(let entry)?: return entry.replacement.isEmpty ? entry.spokenForm : entry.replacement
        case .snippet(let snippet)?: return snippet.trigger
        case .correction(let correction)?: return "\(correction.heard) → \(correction.intended)"
        case .person(let person)?: return person.displayName
        case .dictation?, .turns?, nil: return nil
        }
    }

    /// Whether what was reverted can be brought back. The words of a transcript are gone.
    public var canBeKept: Bool { status == .needsReview || (status == .reverted && (kind == .word || kind == .person)) }
}

public struct YapSyncReceipt: Codable, Equatable, Identifiable, Sendable, YapPrivateContent {
    public var id: UUID
    public var deviceID: String
    public var deviceName: String
    /// An SF Symbol.
    public var deviceSymbol: String
    public var at: Date
    public var trust: YapSyncTrust
    public internal(set) var items: [YapSyncReceiptItem]

    public var status: YapSyncReceiptItem.Status {
        if items.contains(where: { $0.status == .needsReview }) { return .needsReview }
        return !items.isEmpty && items.allSatisfy { $0.status == .reverted } ? .reverted : .added
    }

    public func count(_ kind: YapSyncReceiptItem.Kind) -> Int { items.filter { $0.kind == kind }.count }

    /// "12 transcripts · 2 people · 31 words · 4 moments".
    public var countsLine: String {
        let names: [(YapSyncReceiptItem.Kind, String, String)] = [
            (.transcript, "transcript", "transcripts"), (.person, "person", "people"), (.word, "word", "words"),
            (.moment, "moment", "moments"),
        ]
        return names.compactMap { kind, one, many in
            let count = count(kind)
            return count == 0 ? nil : "\(count) \(count == 1 ? one : many)"
        }.joined(separator: " · ")
    }

    /// With Privacy Lock on: that there was a sync, and how much. Not what, and not whose device.
    var redacted: YapSyncReceipt {
        var copy = self
        copy.deviceName = "Device"
        copy.deviceID = ""
        for index in copy.items.indices {
            copy.items[index].before = nil
            copy.items[index].after = nil
        }
        return copy
    }
}

public enum YapSyncJournalError: Error, Equatable, Sendable {
    case locked
    case notFound
    /// Older than thirty days.
    case expired
    /// Something could not be saved just now. What was begun is put back, or finished later.
    case unsaved
}

public final class YapSyncJournal: @unchecked Sendable {
    public static let fileName = "sync-history.json"
    public static let retention: TimeInterval = 30 * 24 * 3600
    static let receiptLimit = 400
    /// Syncs of one device this close together are one line: an iPhone syncs after every dictation.
    static let joinWindow: TimeInterval = 30 * 60

    private struct Content: Codable, Equatable {
        var receipts: [YapSyncReceipt] = []
        /// Written down and not known to be done.
        var unfinished: Decision?
    }

    public struct Outcome: Equatable, Sendable {
        /// Items that were decided.
        public var done: Set<String> = []
        /// Items that were edited on this iPhone since the sync, and were left as they are.
        public var edited: Set<String> = []
        public init() {}
    }

    private let directory: URL
    private let store: YapSharedStore
    private let voiceprints: YapVoiceprintStore?
    private let isLocked: () -> Bool
    private let lock = NSLock()

    /// - Parameter directory: a folder of its own in Yap's container.
    public init(
        directory: URL, store: YapSharedStore, voiceprints: YapVoiceprintStore? = nil, isLocked: @escaping () -> Bool
    ) {
        self.directory = directory
        self.store = store
        self.voiceprints = voiceprints
        self.isLocked = isLocked
    }

    // MARK: What a sync changes

    /// What is different in `new`. An entry only counts when it reads differently: a later date
    /// on the same word is not news.
    public static func changes(from old: YapSyncSnapshot, to new: YapSyncSnapshot) -> [YapSyncReceiptItem] {
        var items: [YapSyncReceiptItem] = []
        let history = Set(old.history.map(\.id))
        items += new.history.filter { !history.contains($0.id) }.map {
            YapSyncReceiptItem(id: "transcript-\($0.id.uuidString)", kind: .transcript, change: .add, status: .added, after: .dictation($0.id))
        }
        let turns = Set(old.turns.map(\.id))
        items += LocalVibes.moments(in: new.turns.filter { !turns.contains($0.id) }).compactMap { moment in
            guard let first = moment.turns.first else { return nil }
            return YapSyncReceiptItem(
                id: "moment-\(first.id.uuidString)", kind: .moment, change: .add, status: .added, after: .turns(moment.turns.map(\.id))
            )
        }

        func compare<Entry>(
            _ old: [Entry], _ new: [Entry], _ prefix: String, id: (Entry) -> String, isGone: (Entry) -> Bool,
            isSame: (Entry, Entry) -> Bool, value: (Entry) -> YapSyncReceiptItem.Value
        ) {
            let before = Dictionary(old.map { (id($0), $0) }, uniquingKeysWith: { a, _ in a })
            for entry in new {
                let was = before[id(entry)].flatMap { isGone($0) ? nil : $0 }
                let now = isGone(entry) ? nil : entry
                if was == nil && now == nil { continue }
                if let was, let now, isSame(was, now) { continue }
                items.append(YapSyncReceiptItem(
                    id: "\(prefix)-\(id(entry))", kind: .word, change: was == nil ? .add : now == nil ? .remove : .update, status: .added,
                    // An entry this iPhone had deleted is put back as deleted.
                    before: before[id(entry)].map(value), after: value(entry)
                ))
            }
        }
        compare(old.vocabulary, new.vocabulary, "word", id: { $0.id.uuidString }, isGone: \.isDeleted,
                isSame: { $0.spokenForm == $1.spokenForm && $0.replacement == $1.replacement }, value: { .vocabulary($0) })
        compare(old.snippets, new.snippets, "snippet", id: { $0.id.uuidString }, isGone: \.isDeleted,
                isSame: { $0.trigger == $1.trigger && $0.expansion == $1.expansion }, value: { .snippet($0) })
        compare(old.learned, new.learned, "correction", id: \.id, isGone: \.deleted, isSame: { _, _ in true }, value: { .correction($0) })
        return items
    }

    /// People a peer has offered, against those known here.
    static func changes(from old: [YapVoiceprintProfile], to new: [YapVoiceprintProfile]) -> [YapSyncReceiptItem] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return new.compactMap { person in
            guard before[person.id] != person else { return nil }
            return YapSyncReceiptItem(
                id: "person-\(person.id)", kind: .person, change: before[person.id] == nil ? .add : .update, status: .added,
                before: before[person.id].map { .person($0) }, after: .person(person)
            )
        }
    }

    /// The same, and who was deleted on the peer.
    static func changes(of change: YapVoiceprintStore.MacChange) -> [YapSyncReceiptItem] {
        changes(from: change.old, to: change.new) + change.removed.map {
            YapSyncReceiptItem(id: "person-\($0.id)", kind: .person, change: .remove, status: .added, before: .person($0), after: nil)
        }
    }

    /// Whether an item from somebody else's device waits for the user: anything about a person, and
    /// any word that would change or remove one that is here. New words and transcripts do not.
    static func isHeld(_ item: YapSyncReceiptItem, from trust: YapSyncTrust) -> Bool {
        guard trust == .otherPerson else { return false }
        switch item.kind {
        case .person: return true
        case .word: return item.change != .add
        case .transcript, .moment: return false
        }
    }

    /// What of `new` may take effect, coming from a device of this `trust`.
    public static func allowed(_ new: YapSyncSnapshot, over old: YapSyncSnapshot, from trust: YapSyncTrust) -> YapSyncSnapshot {
        guard trust == .otherPerson else { return new }
        let held = Set(changes(from: old, to: new).filter { isHeld($0, from: trust) }.map(\.id))
        var out = new
        func keep<Entry>(_ entries: [Entry], _ old: [Entry], _ prefix: String, _ id: (Entry) -> String) -> [Entry] {
            let before = Dictionary(old.map { (id($0), $0) }, uniquingKeysWith: { a, _ in a })
            return entries.compactMap { held.contains("\(prefix)-\(id($0))") ? before[id($0)] : $0 }
        }
        out.vocabulary = keep(new.vocabulary, old.vocabulary, "word") { $0.id.uuidString }
        out.snippets = keep(new.snippets, old.snippets, "snippet") { $0.id.uuidString }
        out.learned = keep(new.learned, old.learned, "correction") { $0.id }
        return out
    }

    // MARK: Recording

    /// Carries out a decision that was cut short. Call it before looking at what is here to work out
    /// what a sync changes: what was read before would be saved over it, and what it had taken out
    /// would be back.
    ///
    /// - Returns: whether something here may have changed.
    @discardableResult
    public func finishInterrupted(now: Date = Date()) throws -> Bool {
        try lock.withLock {
            guard try read().unfinished != nil else { return false }
            return try settled(now: now).unfinished == nil
        }
    }

    /// Writes the receipt. Call it before the change is made, and do not make the change when it
    /// throws: the next sync offers it again. A journal that is damaged is begun anew, or it would
    /// keep this iPhone from ever syncing.
    ///
    /// Nothing but the journal is changed: `items` are about what the caller has read. A decision
    /// that `finishInterrupted` could not finish goes on waiting.
    @discardableResult
    public func record(
        _ items: [YapSyncReceiptItem], deviceID: String, deviceName: String, deviceSymbol: String, trust: YapSyncTrust,
        now: Date = Date()
    ) throws -> UUID? {
        guard !items.isEmpty else { return nil }
        var items = items
        for index in items.indices { items[index].status = Self.isHeld(items[index], from: trust) ? .needsReview : .added }
        return try lock.withLock {
            var content: Content
            do {
                content = try settled(now: now, finishing: false)
            } catch is DecodingError {
                content = Content()
            }
            // What was held is offered again by every sync. It is asked about once.
            let offered = content.receipts.filter { $0.deviceID == deviceID }.flatMap(\.items)
            items.removeAll { item in
                item.status == .needsReview && offered.contains { $0.id == item.id && $0.after == item.after }
            }
            guard !items.isEmpty else { return nil }
            // Joined with a sync a moment ago, unless one of its items is in both: then each has to
            // be taken back by itself.
            if let last = content.receipts.first, last.deviceID == deviceID, last.trust == trust, last.status == .added,
               !last.items.contains(where: { $0.status == .reverted }), !items.contains(where: { $0.status == .needsReview }),
               (0..<Self.joinWindow).contains(now.timeIntervalSince(last.at)),
               Set(last.items.map(\.id)).isDisjoint(with: items.map(\.id)) {
                content.receipts[0].items += items
                try write(content)
                return last.id
            }
            let receipt = YapSyncReceipt(
                id: UUID(), deviceID: deviceID, deviceName: deviceName, deviceSymbol: deviceSymbol, at: now, trust: trust, items: items
            )
            content.receipts.insert(receipt, at: 0)
            Self.prune(&content.receipts, now: now)
            try write(content)
            return receipt.id
        }
    }

    /// After thirty days a receipt is gone, with what it kept of before, whether or not it was ever
    /// decided. What was held and never accepted has not taken effect; if it is still offered then,
    /// it is asked about anew.
    private static func prune(_ receipts: inout [YapSyncReceipt], now: Date) {
        receipts.removeAll { now.timeIntervalSince($0.at) > retention }
        if receipts.count > receiptLimit { receipts.removeLast(receipts.count - receiptLimit) }
    }

    /// Takes receipts older than thirty days out of the file. Also done whenever it is read or
    /// written; this is for when it is not.
    public func removeExpired(now: Date = Date()) throws {
        _ = try lock.withLock { try settled(now: now) }
    }

    /// The user had Yap forget a voice, or with `nil` every voice. A receipt has what somebody
    /// sounded like before and after a sync, so it goes from there too. Also under Privacy Lock.
    public func forgetPeople(_ ids: Set<String>?) throws {
        func isGone(_ value: YapSyncReceiptItem.Value?) -> Bool {
            guard case .person(let person)? = value else { return false }
            return ids.map { !person.origins.isDisjoint(with: $0) } ?? true
        }
        try lock.withLock {
            var content: Content
            do {
                content = try read()
            } catch is DecodingError {
                // There may be voices in it all the same.
                content = Content()
                return try write(content)
            }
            let before = content
            for index in content.receipts.indices {
                content.receipts[index].items.removeAll { isGone($0.before) || isGone($0.after) }
            }
            content.receipts.removeAll(where: \.items.isEmpty)
            content.unfinished?.people.removeAll { isGone($0.was.map { .person($0) }) || isGone($0.next.map { .person($0) }) }
            if content != before { try write(content) }
        }
    }

    // MARK: Reading

    /// Newest first. While Privacy Lock is on: how much and when, and nothing else.
    public func receipts(now: Date = Date()) throws -> [YapSyncReceipt] {
        let receipts = try lock.withLock { try settled(now: now).receipts }
        return isLocked() ? receipts.map(\.redacted) : receipts
    }

    public func canRevert(_ receipt: YapSyncReceipt, now: Date = Date()) -> Bool {
        now.timeIntervalSince(receipt.at) <= Self.retention
    }

    // MARK: Deciding

    /// Accepts what was held, or brings back a word that was reverted.
    @discardableResult
    public func keep(_ id: UUID, items: Set<String>, now: Date = Date()) throws -> Outcome {
        try decide(id, items: items, now: now) { item in
            guard item.canBeKept else { return nil }
            return (item.before, item.after, .added)
        }
    }

    /// Turns down what was held, and takes back what was applied: what was here before is here
    /// again, and goes to the other device with the next sync as this iPhone's newest edit.
    ///
    /// - Parameter overwritingEdits: also what was edited on this iPhone since. The user has to
    ///   have been asked. Without it those items are left alone and returned in `edited`.
    @discardableResult
    public func revert(_ id: UUID, items: Set<String>, overwritingEdits: Bool = false, now: Date = Date()) throws -> Outcome {
        try decide(id, items: items, overwritingEdits: overwritingEdits, now: now) { item in
            switch item.status {
            case .reverted: return nil
            // It never took effect.
            case .needsReview: return (nil, nil, .reverted)
            case .added: return (item.after, item.before, .reverted)
            }
        }
    }

    private typealias Step = (from: YapSyncReceiptItem.Value?, to: YapSyncReceiptItem.Value?, status: YapSyncReceiptItem.Status)

    /// A decision is written down before it is carried out, and struck off when it is done. When
    /// this stops halfway, the next look at the journal carries it out to the end. When it fails
    /// halfway, what was done of it is put back.
    private func decide(
        _ id: UUID, items: Set<String>, overwritingEdits: Bool = false, now: Date, _ step: (YapSyncReceiptItem) -> Step?
    ) throws -> Outcome {
        guard !isLocked() else { throw YapSyncJournalError.locked }
        return try lock.withLock {
            let wasThere = try read().receipts.contains { $0.id == id }
            var content = try settled(now: now)
            guard let at = content.receipts.firstIndex(where: { $0.id == id }) else {
                throw wasThere ? YapSyncJournalError.expired : .notFound
            }
            // An earlier decision could not be finished, and still cannot be.
            guard content.unfinished == nil else { throw YapSyncJournalError.unsaved }

            var outcome = Outcome()
            var decision = Decision(receipt: id, at: now)
            let settingsBefore = store.loadSettings(), learnedBefore = store.loadLearnedCorrections()
            var settings = settingsBefore, learned = learnedBefore
            for item in content.receipts[at].items where items.contains(item.id) {
                guard let step = step(item) else { continue }
                let isFine: Bool
                switch item.after ?? item.before {
                case _ where step.from == nil && step.to == nil: isFine = true
                case .dictation(let id)?:
                    decision.dictations.append(id)
                    isFine = true
                case .turns(let ids)?:
                    decision.turns += ids
                    isFine = true
                case .vocabulary?, .snippet?, .correction?:
                    isFine = Self.put(step, in: &settings, &learned, force: overwritingEdits, now: now)
                case .person(let person)?:
                    let current = voiceprints?.profile(id: person.id)
                    isFine = voiceprints != nil && (current.map { .person($0) } == step.from || (current == nil && item.status == .needsReview))
                    if isFine {
                        var next: YapVoiceprintProfile?
                        if case .person(let value)? = step.to { next = value }
                        decision.people.append(.init(was: current, next: next))
                    }
                case nil: isFine = true
                }
                if isFine {
                    decision.statuses[item.id] = step.status
                    outcome.done.insert(item.id)
                } else {
                    outcome.edited.insert(item.id)
                }
            }
            guard !decision.statuses.isEmpty else { return outcome }
            decision.words = Self.words(from: settingsBefore, learnedBefore, to: settings, learned)

            content.unfinished = decision
            try write(content)
            try onStage?(.written)
            try carryOut(decision, in: &content, isFirstTry: true)
            return outcome
        }
    }

    /// Does what `decision` says, and strikes it off. Doing it again changes nothing: a word or a
    /// person that is no longer as it was then is left alone.
    ///
    /// - Parameter isFirstTry: nothing of it has been done yet, so when it fails all of it can be put
    ///   back. A decision that was cut short is only ever carried on with.
    private func carryOut(_ decision: Decision, in content: inout Content, isFirstTry: Bool) throws {
        var arePeopleDone = true
        do {
            try change(decision.words.map { ($0.was, $0.next) })
            try onStage?(.wordsChanged)
            do {
                try voiceprints?.exchange(decision.people.map { ($0.was, $0.next) }, now: decision.at)
            } catch let error as YapVoiceprintError where !isFirstTry && error != .storageUnavailable {
                // The user has stopped remembering voices since, say. Waiting would not help.
                arePeopleDone = false
            }
        } catch let stop as Interruption {
            throw stop
        } catch {
            guard isFirstTry else { throw error }
            // The people are changed in one write, which has not happened.
            try change(decision.words.map { ($0.next, $0.was) })
            content.unfinished = nil
            try write(content)
            throw error
        }
        try onStage?(.peopleChanged)
        // Last, since these cannot be put back.
        for id in decision.dictations { store.deleteDictation(id: id) }
        store.takeBackSyncedTurns(ids: decision.turns)
        guard Set(store.loadHistory().map(\.id)).isDisjoint(with: decision.dictations),
              Set(store.loadTurns().map(\.id)).isDisjoint(with: decision.turns) else { throw YapSyncJournalError.unsaved }
        try onStage?(.transcriptsRemoved)

        // A word that was edited before a decision that was cut short could be finished is what the
        // user made of it, and is not said to be reverted.
        let settings = store.loadSettings(), learned = store.loadLearnedCorrections()
        let edited = Set(decision.words.filter { word in
            switch word.next {
            case .vocabulary(let entry): return !settings.vocabulary.contains(entry)
            case .snippet(let snippet): return !settings.snippets.contains(snippet)
            case .correction(let correction): return !learned.contains(correction)
            case .dictation, .turns, .person: return false
            }
        }.map(\.item))
        if let at = content.receipts.firstIndex(where: { $0.id == decision.receipt }) {
            for index in content.receipts[at].items.indices {
                let item = content.receipts[at].items[index]
                guard !edited.contains(item.id), item.kind != .person || arePeopleDone, let status = decision.statuses[item.id] else { continue }
                content.receipts[at].items[index].status = status
            }
        }
        content.unfinished = nil
        // It is done, whether or not that can be written: the file still says what to do, and doing
        // it once more only strikes it off.
        try? write(content)
    }

    /// The words that are different in the second pair of lists.
    private static func words(
        from settings: YapSettings, _ learned: [YapLearnedCorrection], to newSettings: YapSettings, _ newLearned: [YapLearnedCorrection]
    ) -> [Decision.Word] {
        func changed<Entry: Identifiable & Equatable>(
            _ old: [Entry], _ new: [Entry], item: (Entry) -> String, _ value: (Entry) -> YapSyncReceiptItem.Value
        ) -> [Decision.Word] {
            new.compactMap { entry in
                let was = old.first { $0.id == entry.id }
                return was == entry ? nil : .init(item: item(entry), was: was.map(value), next: value(entry))
            }
        }
        // The items are named as in `changes(from:to:)`.
        return changed(settings.vocabulary, newSettings.vocabulary, item: { "word-\($0.id.uuidString)" }) { .vocabulary($0) }
            + changed(settings.snippets, newSettings.snippets, item: { "snippet-\($0.id.uuidString)" }) { .snippet($0) }
            + changed(learned, newLearned, item: { "correction-\($0.id)" }) { .correction($0) }
    }

    /// Puts each `to` where exactly its `from` is, and leaves what is something else by now.
    private func change(_ words: [(from: YapSyncReceiptItem.Value?, to: YapSyncReceiptItem.Value?)]) throws {
        guard !words.isEmpty else { return }
        func put<Entry: Identifiable & Equatable>(_ from: Entry?, _ to: Entry?, in entries: inout [Entry]) {
            guard let id = (to ?? from)?.id else { return }
            let at = entries.firstIndex { $0.id == id }
            guard at.map({ entries[$0] }) == from else { return }
            if let at {
                if let to { entries[at] = to } else { entries.remove(at: at) }
            } else if let to {
                entries.append(to)
            }
        }
        var settings = store.loadSettings(), learned = store.loadLearnedCorrections()
        let settingsBefore = settings, learnedBefore = learned
        for word in words {
            switch word.to ?? word.from {
            case .vocabulary?: put(word.from?.vocabulary, word.to?.vocabulary, in: &settings.vocabulary)
            case .snippet?: put(word.from?.snippet, word.to?.snippet, in: &settings.snippets)
            case .correction?: put(word.from?.correction, word.to?.correction, in: &learned)
            case .dictation?, .turns?, .person?, nil: break
            }
        }
        if settings.vocabulary != settingsBefore.vocabulary || settings.snippets != settingsBefore.snippets {
            guard store.saveSettings(settings) else { throw YapSyncJournalError.unsaved }
        }
        if learned != learnedBefore {
            store.saveLearnedCorrections(learned)
            guard store.loadLearnedCorrections() != learnedBefore else { throw YapSyncJournalError.unsaved }
        }
    }

    /// Puts `step.to` where `step.from` is, stamped as an edit made now. `false`, and nothing
    /// changed, when something else is there.
    private static func put(
        _ step: Step, in settings: inout YapSettings, _ learned: inout [YapLearnedCorrection], force: Bool, now: Date
    ) -> Bool {
        /// Later than what it replaces, whatever the clocks say, so that it wins on both devices.
        func stamp(_ current: Date?) -> Date {
            let now = YapSyncClock.stamp(now)
            return current.map { max(now, YapSyncClock.stamp($0).addingTimeInterval(1)) } ?? now
        }
        switch step.to ?? step.from {
        case .vocabulary(let entry)?:
            let at = settings.vocabulary.firstIndex { $0.id == entry.id }
            let current = at.map { settings.vocabulary[$0] }
            if !force {
                var expected: YapVocabularyEntry?
                if case .vocabulary(let value)? = step.from { expected = value }
                guard reads(current, sameAs: expected) else { return false }
            }
            var next = entry
            if case .vocabulary(let value)? = step.to { next = value } else { next.isDeleted = true }
            next.updatedAt = stamp(current?.updatedAt)
            if let at { settings.vocabulary[at] = next } else { settings.vocabulary.append(next) }
            return true
        case .snippet(let snippet)?:
            let at = settings.snippets.firstIndex { $0.id == snippet.id }
            let current = at.map { settings.snippets[$0] }
            if !force {
                var expected: YapSnippet?
                if case .snippet(let value)? = step.from { expected = value }
                guard reads(current, sameAs: expected) else { return false }
            }
            var next = snippet
            if case .snippet(let value)? = step.to { next = value } else { next.isDeleted = true }
            next.updatedAt = stamp(current?.updatedAt)
            if let at { settings.snippets[at] = next } else { settings.snippets.append(next) }
            return true
        case .correction(let correction)?:
            let at = learned.firstIndex { $0.id == correction.id }
            let current = at.map { learned[$0] }
            if !force {
                var expected: YapLearnedCorrection?
                if case .correction(let value)? = step.from { expected = value }
                guard (current?.deleted ?? true) == (expected?.deleted ?? true) else { return false }
            }
            let date = stamp(current?.updatedAt)
            var next = correction
            if case .correction(let value)? = step.to, !value.deleted {
                next = value
                next.updatedAt = date
            } else {
                next = (current ?? correction).forgotten(now: date)
            }
            if let at { learned[at] = next } else { learned.append(next) }
            return true
        default: return false
        }
    }

    private static func reads(_ a: YapVocabularyEntry?, sameAs b: YapVocabularyEntry?) -> Bool {
        let a = a.flatMap { $0.isDeleted ? nil : $0 }, b = b.flatMap { $0.isDeleted ? nil : $0 }
        return a?.spokenForm == b?.spokenForm && a?.replacement == b?.replacement
    }

    private static func reads(_ a: YapSnippet?, sameAs b: YapSnippet?) -> Bool {
        let a = a.flatMap { $0.isDeleted ? nil : $0 }, b = b.flatMap { $0.isDeleted ? nil : $0 }
        return a?.trigger == b?.trigger && a?.expansion == b?.expansion && a?.label == b?.label
    }

    // MARK: File

    /// A decision on its way: all that is needed to finish it. The words of a transcript are not
    /// in it either.
    private struct Decision: Codable, Equatable {
        struct Word: Codable, Equatable {
            var item: String
            var was: YapSyncReceiptItem.Value?
            var next: YapSyncReceiptItem.Value
        }
        struct Person: Codable, Equatable {
            var was: YapVoiceprintProfile?
            var next: YapVoiceprintProfile?
        }

        var receipt: UUID
        var at: Date
        /// By item.
        var statuses: [String: YapSyncReceiptItem.Status] = [:]
        var words: [Word] = []
        var people: [Person] = []
        var dictations: [UUID] = []
        var turns: [UUID] = []
    }

    enum Stage: CaseIterable { case written, wordsChanged, peopleChanged, transcriptsRemoved }
    /// Thrown from `onStage`: Yap ends here, as when the battery does.
    struct Interruption: Error {}
    /// For tests.
    var onStage: ((Stage) throws -> Void)?

    /// Read every time and kept nowhere: it has words and names in it.
    private func read() throws -> Content {
        guard let data = try YapPrivateFolder.open(directory)?.read(Self.fileName, protection: .unlessOpen) else { return Content() }
        return try JSONDecoder().decode(Content.self, from: data)
    }

    /// The journal as it should be: a decision that was cut short is carried out, and what is older
    /// than thirty days is gone, from the file as well. While Privacy Lock is on nothing is carried
    /// out; that waits.
    private func settled(now: Date, finishing: Bool = true) throws -> Content {
        var content = try read()
        if finishing, let decision = content.unfinished, !isLocked() {
            do {
                try carryOut(decision, in: &content, isFirstTry: false)
                // Its edits have the date of the decision, and a sync since then was told of all that
                // was newer. The next one is told of everything.
                var state = store.loadSyncState()
                state.lastPushedAt = nil
                store.saveSyncState(state)
            } catch let stop as Interruption {
                throw stop
            } catch {
                // Tried again the next time.
            }
        }
        let before = content
        Self.prune(&content.receipts, now: now)
        // It has words and voices in it, like the receipt it is about.
        if let decision = content.unfinished, !content.receipts.contains(where: { $0.id == decision.receipt }) { content.unfinished = nil }
        // What is too old is not shown either way, and is tried again the next time.
        if content != before { try? write(content) }
        return content
    }

    private func write(_ content: Content) throws {
        guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapPrivateFolder.Problem.unusable }
        try folder.removeDrafts(of: Self.fileName)
        try? folder.excludeFromBackup()
        try folder.write(JSONEncoder().encode(content), to: Self.fileName, protection: .unlessOpen)
    }
}
