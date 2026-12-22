import Foundation

// The sums behind a trip: who is who, how an amount is divided without losing a cent, and
// the fewest payments that settle everybody up. No storage and no text in here.

// MARK: - Errors

/// Why a trip, an expense or a repayment was refused. Carries no names and no amounts, so
/// it is safe to log.
public enum YapTripLedgerError: Error, Equatable, Sendable {
    case emptyName
    case noParticipants
    case duplicateParticipant
    /// The shares name someone who is not in the split, or leave out someone who is.
    case sharesDoNotMatchParticipants
    case negativeShare
    /// Exact shares that do not add up to the total.
    case shareSumMismatch
    /// Percentages that do not add up to 100.
    case percentagesDoNotAddUp
    /// Weights that are all zero, or absurdly large.
    case invalidWeights
    /// A repayment from someone to themselves.
    case samePerson
    case expenseNotFound
    case settlementNotFound
    case duplicateIdentifier
    case nothingToUndo
    /// Balances that do not add up to zero cannot be settled.
    case unbalanced
    case unsupportedVersion
}

// MARK: - Names

/// When two spellings are the same person: "Alex", "alex" and " ALEX " are.
public enum YapTripName {
    /// The person holding the phone, in every trip.
    public static let you = "You"

    /// The name as it is shown: no spaces around it, single spaces within, and none of the
    /// invisible characters that would make two equal-looking names differ.
    public static func display(_ name: String) -> String {
        let visible = String(String.UnicodeScalarView(name.unicodeScalars.filter { !isInvisible($0) }))
        return visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// What names are compared by. An accent makes a different name: José is not Jose.
    public static func key(_ name: String) -> String {
        // Most names are plain letters, and a trip compares names all the time.
        if !name.isEmpty, name.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) { return name.lowercased() }
        return display(name).precomposedStringWithCompatibilityMapping
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    /// Zero-width and text-direction marks. The joiner stays: emoji are built with it.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF: return true
        default: return false
        }
    }
}

// MARK: - Splitting

/// How an expense is divided. Shares are by name, in any spelling `YapTripName` accepts.
public enum YapTripSplit: Codable, Equatable, Sendable {
    case equal
    /// What each owes, in minor units of the expense's currency. Adds up to its total.
    case exactMinorUnits([String: Int64])
    /// Basis points: 2500 is 25%. Adds up to 10000.
    case percentages([String: Int])
    /// Weights, such as 2:1:1.
    case shares([String: Int])
}

/// Divides whole minor units so that the parts add up to the whole, always.
///
/// Everybody first gets their share rounded down. The few units left over go one each to
/// those who lost the most by the rounding (the largest remainder). With equal shares
/// everybody lost the same, and then it goes by turns: people are in alphabetical order,
/// and the first extra unit goes to number `turn`, the next to the one after. The ledger
/// moves `turn` on after each expense that did not divide evenly, so the odd cent goes
/// round the table. Who paid makes no difference.
public enum YapMoneySplitter {
    public static let maximumWeight = 1_000_000

    /// `total` divided by `weights`, in the same order. The parts add up to `total`.
    public static func apportion(total: Int64, weights: [Int64], turn: Int = 0) throws -> [Int64] {
        try allocate(total: total, weights: weights, turn: turn).parts
    }

    static func allocate(
        total: Int64, weights: [Int64], turn: Int
    ) throws -> (parts: [Int64], leftover: Int) {
        guard !weights.isEmpty else { throw YapTripLedgerError.noParticipants }
        guard total >= 0 else { throw YapMoneyError.negativeAmount }
        guard weights.allSatisfy({ $0 >= 0 }) else { throw YapTripLedgerError.negativeShare }
        let sum = try weights.reduce(Int64(0), YapMoneyMath.add)
        guard sum > 0 else { throw YapTripLedgerError.invalidWeights }

        var parts: [Int64] = []
        var remainders: [UInt64] = []
        for weight in weights {
            let (quotient, remainder) = try YapMoneyMath.multiplyDivide(
                total.magnitude, weight.magnitude, by: sum.magnitude
            )
            parts.append(Int64(quotient))
            remainders.append(remainder)
        }
        // Fewer than there are people with a remainder, so nobody gets two and nobody with
        // a share of nothing gets any.
        let leftover = Int(total - parts.reduce(0, +))
        let count = weights.count
        let start = ((turn % count) + count) % count
        let order = weights.indices.sorted { a, b in
            if remainders[a] != remainders[b] { return remainders[a] > remainders[b] }
            return (a - start + count) % count < (b - start + count) % count
        }
        for index in order.prefix(leftover) { parts[index] += 1 }
        return (parts, leftover)
    }

    /// What each participant owes of `total`, by `YapTripName.key`.
    public static func split(
        total: Int64, participants: [String], mode: YapTripSplit, turn: Int = 0
    ) throws -> [String: Int64] {
        let owed = try division(total: total, participants: participants, mode: mode, turn: turn)
        return Dictionary(uniqueKeysWithValues: zip(owed.keys, owed.parts))
    }

    /// As `split`, in alphabetical order and with the number of units that were left over.
    static func division(
        total: Int64, participants: [String], mode: YapTripSplit, turn: Int
    ) throws -> (keys: [String], parts: [Int64], leftover: Int) {
        try YapMoneyMath.validated(total)
        let keys = try uniqueKeys(participants).sorted()
        guard !keys.isEmpty else { throw YapTripLedgerError.noParticipants }

        let weights: [Int64]
        switch mode {
        case .equal:
            weights = keys.map { _ in 1 }
        case .exactMinorUnits(let shares):
            let exact = try matched(shares, to: keys)
            guard exact.allSatisfy({ $0 >= 0 }) else { throw YapTripLedgerError.negativeShare }
            guard try exact.reduce(Int64(0), YapMoneyMath.add) == total else {
                throw YapTripLedgerError.shareSumMismatch
            }
            return (keys, exact, 0)
        case .percentages(let shares):
            let points = try matched(shares, to: keys)
            guard points.allSatisfy({ $0 >= 0 }) else { throw YapTripLedgerError.negativeShare }
            guard points.allSatisfy({ $0 <= 10_000 }), points.reduce(0, +) == 10_000 else {
                throw YapTripLedgerError.percentagesDoNotAddUp
            }
            weights = points.map(Int64.init)
        case .shares(let shares):
            let counts = try matched(shares, to: keys)
            guard counts.allSatisfy({ $0 >= 0 }) else { throw YapTripLedgerError.negativeShare }
            guard counts.allSatisfy({ $0 <= maximumWeight }) else { throw YapTripLedgerError.invalidWeights }
            weights = counts.map(Int64.init)
        }
        let (parts, leftover) = try allocate(total: total, weights: weights, turn: turn)
        return (keys, parts, leftover)
    }

    /// The keys of `names` in the same order. Refuses an empty name and one named twice.
    static func uniqueKeys(_ names: [String]) throws -> [String] {
        let keys = names.map(YapTripName.key)
        guard keys.allSatisfy({ !$0.isEmpty }) else { throw YapTripLedgerError.emptyName }
        guard Set(keys).count == keys.count else { throw YapTripLedgerError.duplicateParticipant }
        return keys
    }

    private static func matched<Share>(_ shares: [String: Share], to keys: [String]) throws -> [Share] {
        _ = try uniqueKeys(Array(shares.keys))
        let byKey = Dictionary(uniqueKeysWithValues: shares.map { (YapTripName.key($0.key), $0.value) })
        guard byKey.count == keys.count else { throw YapTripLedgerError.sharesDoNotMatchParticipants }
        return try keys.map {
            guard let share = byKey[$0] else { throw YapTripLedgerError.sharesDoNotMatchParticipants }
            return share
        }
    }
}

// MARK: - Settling Up

/// One payment that helps settle a trip: `from` pays `to`.
public struct YapTripTransfer: Codable, Equatable, Hashable, Sendable {
    public var from: String
    public var to: String
    /// In the trip's base currency. More than zero, and never more than one repayment may be.
    public var amountMinor: Int64

    public init(from: String, to: String, amountMinor: Int64) {
        self.from = from
        self.to = to
        self.amountMinor = amountMinor
    }
}

/// The fewest payments that bring everybody to zero.
///
/// A group whose balances add up to zero settles among itself with one payment fewer than
/// it has people. So the more such groups the trip can be cut into, the fewer payments.
/// With up to `exactLimit` people who owe or are owed, every way to cut it is tried and the
/// result is the true minimum. Beyond that pairs that cancel out are taken first and the
/// rest is settled largest against largest: at most one payment fewer than there are
/// people, though not always the fewest possible.
///
/// A payment above `YapMoneyLimits.maximumMinorUnits` could not be recorded, so it is cut
/// into as many as it takes. Only then are there more than the above.
public enum YapTripSettler {
    public static let exactLimit = 12

    private struct Entry {
        var name: String
        var amount: Int64
    }

    /// - Parameter balances: positive is owed money, negative owes. Must add up to zero.
    ///   Spellings of one person are added up, so nobody is ever told to pay themselves.
    public static func minimumTransfers(balances: [String: Int64]) throws -> [YapTripTransfer] {
        var byKey: [String: Entry] = [:]
        for (name, amount) in balances.sorted(by: { $0.key < $1.key }) {
            let key = YapTripName.key(name)
            guard !key.isEmpty else { throw YapTripLedgerError.emptyName }
            var entry = byKey[key] ?? Entry(name: YapTripName.display(name), amount: 0)
            entry.amount = try YapMoneyMath.add(entry.amount, amount)
            byKey[key] = entry
        }
        var entries = byKey.values.filter { $0.amount != 0 }.sorted { $0.name < $1.name }
        // Each side added up on its own: no sum of some of the balances can be larger.
        var owed: Int64 = 0
        var owing: Int64 = 0
        for entry in entries {
            if entry.amount > 0 {
                owed = try YapMoneyMath.add(owed, entry.amount)
            } else {
                owing = try YapMoneyMath.add(owing, entry.amount)
            }
        }
        guard try YapMoneyMath.add(owed, owing) == 0 else { throw YapTripLedgerError.unbalanced }
        guard owed <= YapMoneyLimits.maximumOwedMinorUnits else { throw YapMoneyError.amountTooLarge }

        var transfers: [YapTripTransfer] = []
        if entries.count > exactLimit {
            transfers = takeCancellingPairs(from: &entries)
        }
        let groups = entries.count <= exactLimit ? zeroSumGroups(entries) : [entries]
        for group in groups { transfers += settleLargestFirst(group) }
        return transfers.sorted { ($0.from, $0.to) < ($1.from, $1.to) }.flatMap(recordable)
    }

    /// The payment, or the payments it takes when it is more than one may be.
    private static func recordable(_ transfer: YapTripTransfer) -> [YapTripTransfer] {
        let limit = YapMoneyLimits.maximumMinorUnits
        return stride(from: Int64(0), to: transfer.amountMinor, by: Int64.Stride(limit)).map { paid in
            YapTripTransfer(from: transfer.from, to: transfer.to, amountMinor: min(limit, transfer.amountMinor - paid))
        }
    }

    private static func takeCancellingPairs(from entries: inout [Entry]) -> [YapTripTransfer] {
        var transfers: [YapTripTransfer] = []
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            if let match = entries.indices.first(where: { $0 > index && entries[$0].amount == -entry.amount }) {
                let other = entries.remove(at: match)
                entries.remove(at: index)
                let (payer, payee) = entry.amount < 0 ? (entry, other) : (other, entry)
                transfers.append(YapTripTransfer(from: payer.name, to: payee.name, amountMinor: payee.amount))
            } else {
                index += 1
            }
        }
        return transfers
    }

    /// The entries cut into as many groups that add up to zero as there can be.
    ///
    /// `best[set]` is the most zero-sum sets passed through when people are added one at a
    /// time until `set` is complete; walking back from everybody finds where the cuts are.
    private static func zeroSumGroups(_ entries: [Entry]) -> [[Entry]] {
        guard !entries.isEmpty else { return [] }
        let count = entries.count
        let everybody = (1 << count) - 1
        var sums = [Int64](repeating: 0, count: everybody + 1)
        var best = [Int](repeating: 0, count: everybody + 1)
        var last = [Int](repeating: 0, count: everybody + 1)
        for set in 1...everybody {
            let lowest = set.trailingZeroBitCount
            sums[set] = sums[set & (set - 1)] + entries[lowest].amount
            var most = -1
            for person in 0..<count where set & (1 << person) != 0 {
                let before = best[set ^ (1 << person)]
                if before > most {
                    most = before
                    last[set] = person
                }
            }
            best[set] = most + (sums[set] == 0 ? 1 : 0)
        }
        var groups: [[Entry]] = []
        var set = everybody
        while set != 0 {
            if sums[set] == 0 { groups.append([]) }
            groups[groups.count - 1].append(entries[last[set]])
            set ^= 1 << last[set]
        }
        return groups
    }

    /// The largest debt against the largest claim until none is left. Every payment brings
    /// at least one of the two to zero, and the last one both.
    private static func settleLargestFirst(_ group: [Entry]) -> [YapTripTransfer] {
        var debtors = group.filter { $0.amount < 0 }.map { Entry(name: $0.name, amount: -$0.amount) }
        var creditors = group.filter { $0.amount > 0 }
        var transfers: [YapTripTransfer] = []
        while let debtor = largest(debtors), let creditor = largest(creditors) {
            let amount = min(debtors[debtor].amount, creditors[creditor].amount)
            transfers.append(YapTripTransfer(
                from: debtors[debtor].name, to: creditors[creditor].name, amountMinor: amount
            ))
            debtors[debtor].amount -= amount
            creditors[creditor].amount -= amount
            debtors.removeAll { $0.amount == 0 }
            creditors.removeAll { $0.amount == 0 }
        }
        return transfers
    }

    private static func largest(_ entries: [Entry]) -> Int? {
        entries.indices.min {
            (-entries[$0].amount, entries[$0].name) < (-entries[$1].amount, entries[$1].name)
        }
    }
}
