import Foundation

// What a trip looks like to someone reading it: on screen (`YapTripOverview`) and as a
// message to paste into iMessage or WhatsApp (`YapTripLedgerExporter`). Privacy Lock is
// applied here, once, before any text is made.

// MARK: - Overview

/// A trip worked out for showing. Under Privacy Lock it holds nothing of the trip: no name,
/// no people, no notes, no amounts, and not how many there are.
public struct YapTripOverview: Equatable, Sendable {
    public static let lockedTitle = "Trip"

    public var isPrivacyLocked: Bool
    public var title: String
    public var baseCurrency: String?
    public var totalSpentMinor: Int64?
    public var balances: [YapTripBalance]
    public var transfers: [YapTripTransfer]
    public var expenses: [YapTripExpense]
    public var settlements: [YapTripSettlement]

    public init(ledger: YapTripLedger, isPrivacyLocked: Bool) throws {
        self.isPrivacyLocked = isPrivacyLocked
        guard !isPrivacyLocked else {
            title = Self.lockedTitle
            balances = []
            transfers = []
            expenses = []
            settlements = []
            return
        }
        title = ledger.name.isEmpty ? Self.lockedTitle : ledger.name
        baseCurrency = ledger.baseCurrency
        totalSpentMinor = try ledger.totalSpentMinor()
        balances = try ledger.balances()
        transfers = try ledger.simplifiedSettlements()
        expenses = ledger.expenses
        settlements = ledger.settlements
    }
}

// MARK: - Message

public enum YapTripLedgerExporter {
    /// All that is ever exported under Privacy Lock.
    public static let lockedMessage = "This trip is hidden by Privacy Lock. Turn it off in Yap to share who owes whom."

    /// "Who owes whom", ready to paste.
    ///
    /// The person sharing it is "I" in the text, because "You" would mean whoever reads it.
    ///
    /// - Parameters:
    ///   - senderName: writes the sender's name instead of "I". Ignored when somebody else
    ///     on the trip has the same name.
    ///   - includesItems: adds every expense and repayment. Notes are never in it.
    public static func message(
        for ledger: YapTripLedger, isPrivacyLocked: Bool, senderName: String? = nil, includesItems: Bool = false
    ) throws -> String {
        let overview = try YapTripOverview(ledger: ledger, isPrivacyLocked: isPrivacyLocked)
        guard !overview.isPrivacyLocked,
              let currency = overview.baseCurrency.flatMap(YapCurrencyCatalog.currency),
              let total = overview.totalSpentMinor else { return lockedMessage }
        let voice = Voice(senderName: senderName, participants: ledger.participants)

        var sections = [[
            "🧳 \(overview.title)",
            "Total spent: \(currency.format(total))"
        ]]
        if !overview.expenses.isEmpty || !overview.settlements.isEmpty {
            sections.append(["Per person:"] + overview.balances.map { line(for: $0, in: currency, voice: voice) })
        }
        sections.append(overview.transfers.isEmpty
            ? ["✅ All settled up, nobody owes anything."]
            : ["To settle up:"] + merged(overview.transfers).map {
                "• \(voice.subject($0.from)) \(voice.verb("pay", $0.from)) \(voice.object($0.to)) \(currency.format($0.amountMinor))"
            })
        if includesItems, !overview.expenses.isEmpty {
            sections.append(["Expenses:"] + (try overview.expenses.map { try line(for: $0, ledger: ledger, voice: voice) }))
        }
        if includesItems, !overview.settlements.isEmpty {
            sections.append(["Paid back:"] + overview.settlements.map {
                "• \(voice.subject($0.from)) paid \(voice.object($0.to)) \(format($0.amountMinor, $0.currencyCode))"
            })
        }
        let codes = Set(overview.expenses.map(\.currencyCode) + overview.settlements.map(\.currencyCode))
        let foreign = codes.subtracting([currency.code])
        if !foreign.isEmpty {
            // Rates set by hand are not of that day.
            let used = foreign.union([currency.code])
            let hasOverride = ledger.fxSnapshot.overrides.keys.contains(where: used.contains)
            sections.append([
                "Converted to \(currency.code) at rates of \(ledger.fxSnapshot.ratesAsOf)"
                    + (hasOverride ? ", some set by hand." : ".")
            ])
        }
        return sections.map { $0.joined(separator: "\n") }.joined(separator: "\n\n")
    }

    // MARK: Lines

    /// One payment for each pair: only recording it has a limit, not saying it.
    private static func merged(_ transfers: [YapTripTransfer]) -> [YapTripTransfer] {
        transfers.reduce(into: []) { merged, transfer in
            if let last = merged.last, last.from == transfer.from, last.to == transfer.to {
                merged[merged.count - 1].amountMinor += transfer.amountMinor
            } else {
                merged.append(transfer)
            }
        }
    }

    private static func line(for balance: YapTripBalance, in currency: YapCurrency, voice: Voice) -> String {
        let name = balance.participant
        let standing: String
        if balance.netMinor > 0 {
            standing = "\(voice.verb("get", name)) back \(currency.format(balance.netMinor))"
        } else if balance.netMinor < 0 {
            standing = "\(voice.verb("owe", name)) \(currency.format(-balance.netMinor))"
        } else {
            standing = "settled up"
        }
        return "• \(voice.subject(name)) paid \(currency.format(balance.paidMinor)), "
            + "share \(currency.format(balance.shareMinor)): \(standing)"
    }

    private static func line(for expense: YapTripExpense, ledger: YapTripLedger, voice: Voice) throws -> String {
        let title = expense.title.isEmpty ? "Expense" : expense.title
        let shares = try ledger.shares(of: expense)
        // An even split is said in names alone, anything else with what each owes.
        let people = expense.participants.map { name in
            expense.split == .equal
                ? voice.object(name)
                : "\(voice.object(name)) \(format(shares[name] ?? 0, expense.currencyCode))"
        }
        return "• \(title): \(format(expense.amountMinor, expense.currencyCode)), "
            + "paid by \(voice.object(expense.payer)), for \(joined(people))"
    }

    private static func format(_ amountMinor: Int64, _ code: String) -> String {
        YapCurrencyCatalog.currency(code)?.format(amountMinor) ?? "\(code) \(amountMinor)"
    }

    private static func joined(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Says "I pay Alex" and "Alex pays me".
    private struct Voice {
        private let senderName: String?

        init(senderName: String?, participants: [String]) {
            let name = YapTripName.display(senderName ?? "")
            let isTaken = participants.contains { YapTripName.key($0) == YapTripName.key(name) }
            self.senderName = name.isEmpty || isTaken ? nil : name
        }

        private func isSender(_ name: String) -> Bool { YapTripName.key(name) == YapTripName.key(YapTripName.you) }

        func subject(_ name: String) -> String { isSender(name) ? senderName ?? "I" : name }
        func object(_ name: String) -> String { isSender(name) ? senderName ?? "me" : name }
        func verb(_ verb: String, _ name: String) -> String {
            isSender(name) && senderName == nil ? verb : verb + "s"
        }
    }
}

// MARK: - Nothing in Logs

// Printing any of these, on purpose or inside another value, says how much there is and
// never what it is.

/// Prints as its type alone, through `print`, `dump` and string interpolation.
public protocol YapTripPrivateValue: CustomDebugStringConvertible, CustomReflectable {}

extension YapTripPrivateValue {
    public var debugDescription: String { "\(Self.self)(private)" }
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}

extension YapTripLedger: YapTripPrivateValue {}
extension YapTripExpense: YapTripPrivateValue {}
extension YapTripSettlement: YapTripPrivateValue {}
extension YapTripBalance: YapTripPrivateValue {}
extension YapTripTransfer: YapTripPrivateValue {}
extension YapTripOverview: YapTripPrivateValue {}
extension YapParsedExpenseDraft: YapTripPrivateValue {}
extension YapTripSplit: YapTripPrivateValue {}
extension YapExpenseParseWarning: YapTripPrivateValue {}
