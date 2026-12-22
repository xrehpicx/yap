import Foundation

// A trip's shared costs: who paid what for whom, what has been paid back, and where that
// leaves everybody. Privacy: nothing in here is ever logged, not even in an error.

// MARK: - Entries

public struct YapTripExpense: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    /// In minor units of `currencyCode`, the currency it was paid in.
    public var amountMinor: Int64
    public var currencyCode: String
    public var payer: String
    /// Who shares the cost. The payer only if they are in here.
    public var participants: [String]
    public var split: YapTripSplit
    public var date: Date
    public var note: String?
    /// Whose turn it is for the odd cent (`YapMoneySplitter`). Given by the ledger when the
    /// expense is added and kept for good, so editing or deleting one expense never moves a
    /// cent in another.
    public internal(set) var roundingTurn: Int

    public init(
        id: UUID = UUID(), title: String, amountMinor: Int64, currencyCode: String, payer: String,
        participants: [String], split: YapTripSplit = .equal, date: Date = Date(), note: String? = nil
    ) {
        self.id = id
        self.title = title
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.payer = payer
        self.participants = participants
        self.split = split
        self.date = date
        self.note = note
        self.roundingTurn = 0
    }
}

/// Money handed over between two people to pay back what is owed.
public struct YapTripSettlement: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var from: String
    public var to: String
    public var amountMinor: Int64
    public var currencyCode: String
    public var date: Date
    public var note: String?

    public init(
        id: UUID = UUID(), from: String, to: String, amountMinor: Int64, currencyCode: String,
        date: Date = Date(), note: String? = nil
    ) {
        self.id = id
        self.from = from
        self.to = to
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.date = date
        self.note = note
    }
}

/// Where one person stands, in minor units of the trip's base currency.
public struct YapTripBalance: Equatable, Identifiable, Sendable {
    public var participant: String
    /// What they laid out for expenses.
    public var paidMinor: Int64 = 0
    /// Their share of all expenses.
    public var shareMinor: Int64 = 0
    /// What they have paid back to others, and what others have paid back to them.
    public var repaidMinor: Int64 = 0
    public var receivedMinor: Int64 = 0
    /// More than zero: they are owed this. Less: they owe it.
    public var netMinor: Int64 = 0

    public var id: String { participant }
}

// MARK: - Ledger

/// One trip. Every change goes through a method that either leaves a ledger whose balances
/// add up to exactly zero, or throws and changes nothing.
public struct YapTripLedger: Codable, Identifiable, Sendable {
    public static let currentVersion = 1
    /// How many changes can be taken back.
    public static let undoLimit = 20

    public let id: UUID
    public private(set) var name: String
    public private(set) var baseCurrency: String
    /// In the order they joined, spelled the way they were first named.
    public private(set) var participants: [String]
    public private(set) var expenses: [YapTripExpense]
    public private(set) var settlements: [YapTripSettlement]
    public private(set) var fxSnapshot: YapFXSnapshot
    public let createdAt: Date
    /// The day of the Ambient timeline the trip belongs to.
    public var ambientTimelineID: String?
    private var nextRoundingTurn: Int
    private var undoSteps: [UndoStep]

    private struct UndoStep: Codable, Sendable {
        enum Change: Codable, Sendable {
            case addedExpense(UUID)
            case editedExpense(YapTripExpense)
            case deletedExpense(YapTripExpense, index: Int)
            case addedSettlement(UUID)
            case deletedSettlement(YapTripSettlement, index: Int)
        }

        var change: Change
        /// Who joined the trip by this change.
        var joined: [String] = []
        var nextRoundingTurn: Int
    }

    public init(
        id: UUID = UUID(), name: String, baseCurrency: String, participants: [String],
        fxSnapshot: YapFXSnapshot = YapCurrencyCatalog.bundledRates, createdAt: Date = Date(),
        ambientTimelineID: String? = nil
    ) throws {
        self.id = id
        self.name = YapTripName.display(name)
        self.baseCurrency = baseCurrency
        self.participants = participants.map(YapTripName.display)
        self.expenses = []
        self.settlements = []
        self.fxSnapshot = fxSnapshot
        self.createdAt = createdAt
        self.ambientTimelineID = ambientTimelineID
        self.nextRoundingTurn = 0
        self.undoSteps = []
        self.baseCurrency = try Self.currency(baseCurrency).code
        try validate()
    }

    // MARK: Reading

    /// Where everybody stands, in the order of `participants`. The net amounts add up to
    /// exactly zero.
    ///
    /// An expense in another currency is converted once, as a whole, and the converted
    /// total is then divided in proportion to the shares. Converting each share by itself
    /// would round each by itself, and the cents would no longer add up.
    public func balances() throws -> [YapTripBalance] {
        var rows = participants.map { YapTripBalance(participant: $0) }
        let index = Dictionary(uniqueKeysWithValues: participants.enumerated().map { (YapTripName.key($1), $0) })
        func row(_ name: String) throws -> Int {
            guard let row = index[YapTripName.key(name)] else {
                throw YapTripLedgerError.sharesDoNotMatchParticipants
            }
            return row
        }
        for expense in expenses {
            let division = try baseDivision(of: expense)
            let payer = try row(expense.payer)
            rows[payer].paidMinor = try YapMoneyMath.add(rows[payer].paidMinor, division.total)
            for (key, part) in zip(division.keys, division.parts) {
                let owing = try row(key)
                rows[owing].shareMinor = try YapMoneyMath.add(rows[owing].shareMinor, part)
            }
        }
        for settlement in settlements {
            let amount = try fxSnapshot.convert(
                amountMinor: settlement.amountMinor, from: settlement.currencyCode, to: baseCurrency
            )
            let from = try row(settlement.from)
            let to = try row(settlement.to)
            rows[from].repaidMinor = try YapMoneyMath.add(rows[from].repaidMinor, amount)
            rows[to].receivedMinor = try YapMoneyMath.add(rows[to].receivedMinor, amount)
        }
        for index in rows.indices {
            let out = try YapMoneyMath.add(rows[index].paidMinor, rows[index].repaidMinor)
            let taken = try YapMoneyMath.add(rows[index].shareMinor, rows[index].receivedMinor)
            rows[index].netMinor = try YapMoneyMath.subtract(out, taken)
        }
        return rows
    }

    /// The net balances by name.
    public func netBalances() throws -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: try balances().map { ($0.participant, $0.netMinor) })
    }

    /// What all expenses come to in the base currency. Repayments are not spending.
    public func totalSpentMinor() throws -> Int64 {
        try expenses.reduce(Int64(0)) { try YapMoneyMath.add($0, baseAmount(of: $1)) }
    }

    /// The payments that would settle the trip now. Once each is recorded as a settlement
    /// in the base currency, everybody is at exactly zero.
    public func simplifiedSettlements() throws -> [YapTripTransfer] {
        try YapTripSettler.minimumTransfers(balances: netBalances())
    }

    /// An expense's total in the base currency.
    public func baseAmount(of expense: YapTripExpense) throws -> Int64 {
        try fxSnapshot.convert(amountMinor: expense.amountMinor, from: expense.currencyCode, to: baseCurrency)
    }

    /// What each owes of an expense, by name and in the currency it was paid in.
    public func shares(of expense: YapTripExpense) throws -> [String: Int64] {
        let division = try YapMoneySplitter.division(
            total: expense.amountMinor, participants: expense.participants,
            mode: expense.split, turn: expense.roundingTurn
        )
        return Dictionary(uniqueKeysWithValues: zip(division.keys, division.parts).map { (spelling(of: $0), $1) })
    }

    private func baseDivision(
        of expense: YapTripExpense
    ) throws -> (keys: [String], parts: [Int64], total: Int64, leftover: Int) {
        let paid = try YapMoneySplitter.division(
            total: expense.amountMinor, participants: expense.participants,
            mode: expense.split, turn: expense.roundingTurn
        )
        let total = try baseAmount(of: expense)
        guard expense.currencyCode != baseCurrency else { return (paid.keys, paid.parts, total, paid.leftover) }
        // An equal split stays equal, not in proportion to shares already a unit apart.
        let weights = expense.split == .equal ? paid.keys.map { _ in Int64(1) } : paid.parts
        let base = try YapMoneySplitter.allocate(total: total, weights: weights, turn: expense.roundingTurn)
        return (paid.keys, base.parts, total, base.leftover)
    }

    /// The trip's spelling of a name, or the name itself for someone new.
    private func spelling(of name: String) -> String {
        let key = YapTripName.key(name)
        return participants.first { YapTripName.key($0) == key } ?? YapTripName.display(name)
    }

    // MARK: Changing

    public mutating func rename(to name: String) {
        self.name = YapTripName.display(name)
    }

    public mutating func addParticipant(_ name: String) throws {
        try change { $0.participants.append(YapTripName.display(name)) }
    }

    /// Adds an expense. People the trip does not know yet join it.
    public mutating func addExpense(_ expense: YapTripExpense) throws {
        try change { ledger in
            ledger.recordUndo(.addedExpense(expense.id))
            var added = try ledger.adopted(expense)
            added.roundingTurn = ledger.nextRoundingTurn
            // Only an expense that had a unit left over uses up the turn. Counting them all
            // would let someone who shares every second expense pay every odd cent.
            if try ledger.baseDivision(of: added).leftover > 0 {
                ledger.nextRoundingTurn = ledger.nextRoundingTurn % 1_000_000 + 1
            }
            ledger.expenses.append(added)
        }
    }

    /// Replaces the expense with the same `id`.
    public mutating func updateExpense(_ expense: YapTripExpense) throws {
        try change { ledger in
            guard let index = ledger.expenses.firstIndex(where: { $0.id == expense.id }) else {
                throw YapTripLedgerError.expenseNotFound
            }
            let previous = ledger.expenses[index]
            ledger.recordUndo(.editedExpense(previous))
            var edited = try ledger.adopted(expense)
            edited.roundingTurn = previous.roundingTurn
            ledger.expenses[index] = edited
        }
    }

    public mutating func deleteExpense(id: UUID) throws {
        try change { ledger in
            guard let index = ledger.expenses.firstIndex(where: { $0.id == id }) else {
                throw YapTripLedgerError.expenseNotFound
            }
            ledger.recordUndo(.deletedExpense(ledger.expenses[index], index: index))
            ledger.expenses.remove(at: index)
        }
    }

    public mutating func addSettlement(_ settlement: YapTripSettlement) throws {
        try change { ledger in
            ledger.recordUndo(.addedSettlement(settlement.id))
            var added = settlement
            added.currencyCode = try Self.currency(settlement.currencyCode).code
            added.from = ledger.join(settlement.from)
            added.to = ledger.join(settlement.to)
            ledger.settlements.append(added)
        }
    }

    public mutating func deleteSettlement(id: UUID) throws {
        try change { ledger in
            guard let index = ledger.settlements.firstIndex(where: { $0.id == id }) else {
                throw YapTripLedgerError.settlementNotFound
            }
            ledger.recordUndo(.deletedSettlement(ledger.settlements[index], index: index))
            ledger.settlements.remove(at: index)
        }
    }

    public var canUndo: Bool { !undoSteps.isEmpty }

    /// Takes back the last expense or repayment that was added, edited or deleted, along
    /// with anybody who joined the trip by it.
    public mutating func undo() throws {
        try change { ledger in
            guard let step = ledger.undoSteps.popLast() else { throw YapTripLedgerError.nothingToUndo }
            switch step.change {
            case .addedExpense(let id):
                ledger.expenses.removeAll { $0.id == id }
            case .editedExpense(let previous):
                guard let index = ledger.expenses.firstIndex(where: { $0.id == previous.id }) else {
                    throw YapTripLedgerError.expenseNotFound
                }
                ledger.expenses[index] = previous
            case .deletedExpense(let expense, let index):
                ledger.expenses.insert(expense, at: min(max(0, index), ledger.expenses.count))
            case .addedSettlement(let id):
                ledger.settlements.removeAll { $0.id == id }
            case .deletedSettlement(let settlement, let index):
                ledger.settlements.insert(settlement, at: min(max(0, index), ledger.settlements.count))
            }
            // Later changes were taken back before this one, so nothing else names them.
            ledger.participants.removeAll { step.joined.contains($0) }
            ledger.nextRoundingTurn = step.nextRoundingTurn
        }
    }

    /// Works the whole trip out again with other rates or in another currency.
    public mutating func recalculate(baseCurrency: String? = nil, fxSnapshot: YapFXSnapshot? = nil) throws {
        try change { ledger in
            if let baseCurrency { ledger.baseCurrency = try Self.currency(baseCurrency).code }
            if let fxSnapshot { ledger.fxSnapshot = fxSnapshot }
        }
    }

    /// Makes a change on a copy and keeps it only if the result holds together.
    private mutating func change(_ body: (inout YapTripLedger) throws -> Void) throws {
        var changed = self
        try body(&changed)
        try changed.validate()
        self = changed
    }

    private mutating func recordUndo(_ change: UndoStep.Change) {
        undoSteps.append(UndoStep(change: change, nextRoundingTurn: nextRoundingTurn))
        if undoSteps.count > Self.undoLimit { undoSteps.removeFirst(undoSteps.count - Self.undoLimit) }
    }

    /// The trip's spelling of `name`, who joins if they are new. After `recordUndo`.
    private mutating func join(_ name: String) -> String {
        let spelling = spelling(of: name)
        if !participants.contains(spelling) {
            participants.append(spelling)
            undoSteps[undoSteps.count - 1].joined.append(spelling)
        }
        return spelling
    }

    /// The expense with names spelled the trip's way.
    private mutating func adopted(_ expense: YapTripExpense) throws -> YapTripExpense {
        var adopted = expense
        adopted.title = YapTripName.display(expense.title)
        adopted.currencyCode = try Self.currency(expense.currencyCode).code
        // Before anybody joins: a split that does not work is reported for what it is.
        _ = try YapMoneySplitter.division(
            total: expense.amountMinor, participants: expense.participants, mode: expense.split, turn: 0
        )
        adopted.payer = join(expense.payer)
        adopted.participants = expense.participants.map { join($0) }
        switch expense.split {
        case .equal: break
        case .exactMinorUnits(let shares): adopted.split = .exactMinorUnits(respelled(shares))
        case .percentages(let shares): adopted.split = .percentages(respelled(shares))
        case .shares(let shares): adopted.split = .shares(respelled(shares))
        }
        return adopted
    }

    private func respelled<Share>(_ shares: [String: Share]) -> [String: Share] {
        Dictionary(uniqueKeysWithValues: shares.map { (spelling(of: $0.key), $0.value) })
    }

    // MARK: Checking

    private static func currency(_ code: String) throws -> YapCurrency {
        guard let currency = YapCurrencyCatalog.currency(code) else { throw YapMoneyError.unknownCurrency }
        return currency
    }

    /// Everything that has to hold for a ledger, whether it was just changed or read from
    /// disk.
    private func validate() throws {
        guard !participants.isEmpty else { throw YapTripLedgerError.noParticipants }
        _ = try YapMoneySplitter.uniqueKeys(participants)
        _ = try Self.currency(baseCurrency)
        guard Set(expenses.map(\.id)).count == expenses.count,
              Set(settlements.map(\.id)).count == settlements.count else {
            throw YapTripLedgerError.duplicateIdentifier
        }
        for expense in expenses where YapTripName.key(expense.payer).isEmpty {
            throw YapTripLedgerError.emptyName
        }
        for settlement in settlements {
            try YapMoneyMath.validated(settlement.amountMinor)
            guard YapTripName.key(settlement.from) != YapTripName.key(settlement.to) else {
                throw YapTripLedgerError.samePerson
            }
        }
        // Splits every expense and converts every amount, so each problem shows here.
        let sum = try balances().reduce(Int64(0)) { try YapMoneyMath.add($0, $1.netMinor) }
        guard sum == 0 else { throw YapTripLedgerError.unbalanced }
        _ = try totalSpentMinor()
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case version, id, name, baseCurrency, participants, expenses, settlements, fxSnapshot
        case createdAt, ambientTimelineID, nextRoundingTurn, undoSteps
    }

    /// Refuses a file whose contents do not hold together rather than showing wrong debts.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) <= Self.currentVersion else {
            throw YapTripLedgerError.unsupportedVersion
        }
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseCurrency = try container.decode(String.self, forKey: .baseCurrency)
        participants = try container.decode([String].self, forKey: .participants)
        expenses = try container.decode([YapTripExpense].self, forKey: .expenses)
        settlements = try container.decode([YapTripSettlement].self, forKey: .settlements)
        fxSnapshot = try container.decode(YapFXSnapshot.self, forKey: .fxSnapshot)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        ambientTimelineID = try container.decodeIfPresent(String.self, forKey: .ambientTimelineID)
        nextRoundingTurn = try container.decode(Int.self, forKey: .nextRoundingTurn)
        undoSteps = try container.decode([UndoStep].self, forKey: .undoSteps)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(baseCurrency, forKey: .baseCurrency)
        try container.encode(participants, forKey: .participants)
        try container.encode(expenses, forKey: .expenses)
        try container.encode(settlements, forKey: .settlements)
        try container.encode(fxSnapshot, forKey: .fxSnapshot)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(ambientTimelineID, forKey: .ambientTimelineID)
        try container.encode(nextRoundingTurn, forKey: .nextRoundingTurn)
        try container.encode(undoSteps, forKey: .undoSteps)
    }
}

extension YapTripLedger: Equatable {
    /// The same trip with the same entries. What could be undone does not count.
    public static func == (a: YapTripLedger, b: YapTripLedger) -> Bool {
        a.id == b.id && a.name == b.name && a.baseCurrency == b.baseCurrency
            && a.participants == b.participants && a.expenses == b.expenses
            && a.settlements == b.settlements && a.fxSnapshot == b.fxSnapshot
            && a.createdAt == b.createdAt && a.ambientTimelineID == b.ambientTimelineID
    }
}

// MARK: - Store

/// Trips on disk, one JSON file each, replaced in one step so that a crash leaves either
/// the old trip or the new one.
public final class YapTripLedgerStore: @unchecked Sendable {
    public let directory: URL
    private let lock = NSRecursiveLock()

    public init(directory: URL) {
        self.directory = directory
    }

    public func save(_ ledger: YapTripLedger) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        // Readable from the Lock Screen after the first unlock, for adding by voice.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try encoder.encode(ledger).write(to: url(for: ledger.id), options: options)
    }

    /// `nil` when there is no such trip. Throws when there is one that cannot be read.
    public func load(id: UUID) throws -> YapTripLedger? {
        lock.lock()
        defer { lock.unlock() }
        let url = url(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(YapTripLedger.self, from: Data(contentsOf: url))
    }

    /// Every trip, newest first, and how many files could not be read. Those are left where
    /// they are.
    public func loadAll() throws -> (ledgers: [YapTripLedger], unreadable: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: directory.path) else { return ([], 0) }
        let ids = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
        let ledgers = ids.compactMap { try? load(id: $0) }
            .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        return (ledgers, ids.count - ledgers.count)
    }

    /// Reads a trip, changes it and saves it, with no other change through this store in
    /// between. Nothing is saved when `change` throws. `nil` when there is no such trip.
    @discardableResult
    public func update(id: UUID, _ change: (inout YapTripLedger) throws -> Void) throws -> YapTripLedger? {
        lock.lock()
        defer { lock.unlock() }
        guard var ledger = try load(id: id) else { return nil }
        try change(&ledger)
        try save(ledger)
        return ledger
    }

    public func delete(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = url(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
}
