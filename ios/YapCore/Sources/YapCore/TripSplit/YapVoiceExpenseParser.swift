import Foundation

// "Paid 84 euros for dinner with Alex and Maya" as an expense that can be shown, corrected
// and added to a trip. Rules only: the same sentence always gives the same draft, offline.
//
// It never makes a number up. What cannot be told from the sentence is an error, and what
// was filled in or could be heard two ways is a warning to put in front of the user.

// MARK: - Results

/// Why no expense could be read from a sentence. Carries nothing that was said, so it is
/// safe to log.
public enum YapExpenseParseError: Error, Equatable, Sendable {
    case emptyUtterance
    /// "Alex hasn't paid 20 dollars".
    case notAnExpense
    case missingAmount
    /// An amount with no currency, and no trip to take it from.
    case missingCurrency
    /// "$84 euros", or shares in another currency than the total.
    case conflictingCurrencies
    /// "1.234 euros", "five six dollars".
    case ambiguousAmount
    /// Two totals in one sentence.
    case multipleAmounts
    /// "20 euros each": per head, not the total.
    case amountPerPerson
    case zeroAmount
    case negativeAmount
    case amountTooLarge
    /// "10.50 yen".
    case tooManyDecimals
    /// "Alex and I paid".
    case multiplePayers
    /// "He paid", a repayment that does not say to whom, or one to the person it is from.
    case unclearPerson
    /// Shares that cannot be matched to people.
    case unclearShares
    case sharesDoNotAddUp
    case percentagesDoNotAddUp
}

/// Something to confirm before a draft is added.
public enum YapExpenseParseWarning: Equatable, Sendable {
    /// No currency was said: the trip's was used.
    case currencyAssumed(String)
    /// "Pesos" with nothing to tell which: this one was used.
    case ambiguousCurrency(String)
    /// "Forty two fifty" was taken for 42.50. The other reading, in minor units.
    case ambiguousAmount(alternativeMinor: Int64)
    /// Nobody was said to have paid: the speaker was used.
    case payerAssumed
    /// "For Alex and Maya": whoever paid has no share in it.
    case payerExcluded
    /// Someone else paid and the speaker was not mentioned.
    case speakerNotIncluded
    /// Nobody was said to share it: everybody on the trip was used.
    case everyoneAssumed
    /// Nobody was said to share it, and there is no trip to go by.
    case participantsMissing
    /// "Split three ways" with another number of people named.
    case headcountMismatch(said: Int, named: Int)
    /// Someone who is not on the trip yet.
    case newParticipant(String)
    /// It could be a person or a thing.
    case uncertainName(String)
    /// "Alex paid me 30 dollars", with no "back": taken for a repayment.
    case repaymentAssumed
    case descriptionMissing
}

public struct YapParsedExpenseDraft: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case expense
        /// Money paid back to `recipient`, who then is the only participant.
        case settlement
    }

    public var kind: Kind
    public var payer: String
    public var recipient: String?
    public var amountMinor: Int64
    public var currencyCode: String
    /// Empty when none was said.
    public var description: String
    public var participants: [String]
    public var split: YapTripSplit
    public var warnings: [YapExpenseParseWarning]

    /// From 0 to 1. Exactly 1 when nothing was assumed.
    public var confidence: Double {
        max(0.1, warnings.reduce(1.0) { $0 - Self.doubt($1) })
    }

    /// Show the draft before adding it.
    public var needsConfirmation: Bool { !warnings.isEmpty }

    private static func doubt(_ warning: YapExpenseParseWarning) -> Double {
        switch warning {
        case .ambiguousAmount, .headcountMismatch, .participantsMissing: return 0.4
        case .ambiguousCurrency, .uncertainName, .repaymentAssumed: return 0.3
        case .payerAssumed, .everyoneAssumed, .speakerNotIncluded: return 0.2
        case .currencyAssumed, .payerExcluded, .newParticipant, .descriptionMissing: return 0.1
        }
    }

    /// The draft as an entry for `YapTripLedger.addExpense`. `nil` for a repayment.
    public func makeExpense(id: UUID = UUID(), date: Date = Date()) -> YapTripExpense? {
        guard kind == .expense else { return nil }
        return YapTripExpense(
            id: id, title: description, amountMinor: amountMinor, currencyCode: currencyCode,
            payer: payer, participants: participants, split: split, date: date
        )
    }

    /// The draft as an entry for `YapTripLedger.addSettlement`. `nil` for an expense.
    public func makeSettlement(id: UUID = UUID(), date: Date = Date()) -> YapTripSettlement? {
        guard kind == .settlement, let recipient else { return nil }
        return YapTripSettlement(
            id: id, from: payer, to: recipient, amountMinor: amountMinor, currencyCode: currencyCode,
            date: date, note: description.isEmpty ? nil : description
        )
    }
}

// MARK: - Parser

public struct YapVoiceExpenseParser: Sendable {
    /// Who "I" and "me" are.
    public var speaker: String
    /// The people on the trip. Names are matched against these first.
    public var knownParticipants: [String]
    /// The trip's currency, for amounts said without one. `nil` makes that an error.
    public var defaultCurrency: String?
    /// "For Alex and Maya" leaves out whoever paid. "With Alex and Maya" never does.
    public var forExcludesPayer: Bool

    public init(
        speaker: String = YapTripName.you, knownParticipants: [String] = [], defaultCurrency: String? = nil,
        forExcludesPayer: Bool = true
    ) {
        self.speaker = speaker
        self.knownParticipants = knownParticipants
        self.defaultCurrency = defaultCurrency
        self.forExcludesPayer = forExcludesPayer
    }

    /// A parser that knows the people and the currency of `ledger`.
    public init(ledger: YapTripLedger, speaker: String = YapTripName.you) {
        self.init(speaker: speaker, knownParticipants: ledger.participants, defaultCurrency: ledger.baseCurrency)
    }

    public func parse(_ utterance: String) throws -> YapParsedExpenseDraft {
        var reading = YapExpenseReading(parser: self, tokens: YapSpokenLexer.tokens(utterance))
        do {
            return try reading.draft()
        } catch let error as YapMoneyError {
            switch error {
            case .zeroAmount: throw YapExpenseParseError.zeroAmount
            case .negativeAmount: throw YapExpenseParseError.negativeAmount
            case .amountTooLarge, .overflow: throw YapExpenseParseError.amountTooLarge
            case .tooManyDecimals: throw YapExpenseParseError.tooManyDecimals
            case .notANumber: throw YapExpenseParseError.ambiguousAmount
            case .unknownCurrency, .invalidRate, .missingRate: throw YapExpenseParseError.missingCurrency
            }
        }
    }
}
