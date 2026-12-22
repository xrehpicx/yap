import XCTest
@testable import YapCore

/// Trip expenses: exact money, fair cents, the fewest repayments, what is understood of a
/// spoken expense, and the message that is shared. Every random test has a fixed seed, so
/// a failure comes back the same.
final class YapTripSplitTests: XCTestCase {
    // MARK: Currencies

    func testCurrenciesHaveTheirISODecimals() {
        let expected: [Int: [String]] = [
            0: ["JPY", "KRW", "VND", "ISK", "CLP"],
            2: ["USD", "EUR", "GBP", "CAD", "AUD", "CHF", "INR", "MXN", "THB", "SGD"],
            3: ["KWD", "BHD", "OMR", "JOD", "TND"]
        ]
        for (exponent, codes) in expected {
            for code in codes {
                XCTAssertEqual(YapCurrencyCatalog.currency(code)?.minorUnitExponent, exponent, code)
            }
        }
        XCTAssertEqual(YapCurrencyCatalog.currency(" usd ")?.code, "USD")
        XCTAssertNil(YapCurrencyCatalog.currency("XXX"))
    }

    func testEveryCurrencyHasItsOwnCodeAndSymbolAndARate() {
        let all = YapCurrencyCatalog.all
        XCTAssertEqual(Set(all.map(\.code)).count, all.count)
        XCTAssertEqual(Set(all.map(\.symbol)).count, all.count)
        for currency in all {
            XCTAssertNotNil(YapCurrencyCatalog.bundledRates.rate(for: currency.code), currency.code)
        }
        XCTAssertEqual(YapCurrencyCatalog.bundledRates.ratesAsOf, "2026-12-22")
    }

    func testFormatting() {
        let cases: [(String, Int64, String)] = [
            ("USD", 0, "$0.00"), ("USD", 1, "$0.01"), ("USD", 100, "$1.00"), ("USD", 123_456_789, "$1,234,567.89"),
            ("USD", -5, "-$0.05"), ("JPY", 1_000, "¥1,000"), ("JPY", 0, "¥0"), ("KWD", 1_234, "KWD 1.234"),
            ("KWD", 5, "KWD 0.005"), ("CHF", 1_250, "CHF 12.50"), ("USD", .min, "-$92,233,720,368,547,758.08")
        ]
        for (code, amount, text) in cases {
            XCTAssertEqual(YapCurrencyCatalog.currency(code)?.format(amount), text)
        }
    }

    func testDecimalsBecomeExactMinorUnits() throws {
        let usd = try currency("USD")
        XCTAssertEqual(try usd.minorUnits(major: 0.1), 10)
        XCTAssertEqual(try usd.minorUnits(major: 19.99), 1_999)
        XCTAssertEqual(try usd.minorUnits(major: 1_000_000.07), 100_000_007)
        XCTAssertEqual(try currency("KWD").minorUnits(major: 1.234), 1_234)
        XCTAssertEqual(try currency("JPY").minorUnits(major: 500.0), 500)
    }

    func testNumbersThatAreNoAmountsAreRefused() throws {
        let usd = try currency("USD")
        assertThrows(YapMoneyError.notANumber) { try usd.minorUnits(major: Double.nan) }
        assertThrows(YapMoneyError.notANumber) { try usd.minorUnits(major: Double.infinity) }
        assertThrows(YapMoneyError.notANumber) { try usd.minorUnits(major: -Double.infinity) }
        assertThrows(YapMoneyError.notANumber) { try usd.minorUnits(major: Decimal.nan) }
        assertThrows(YapMoneyError.zeroAmount) { try usd.minorUnits(major: 0.0) }
        assertThrows(YapMoneyError.negativeAmount) { try usd.minorUnits(major: -1.0) }
        assertThrows(YapMoneyError.tooManyDecimals) { try usd.minorUnits(major: 1.005) }
        assertThrows(YapMoneyError.tooManyDecimals) { try currency("JPY").minorUnits(major: 10.5) }
        assertThrows(YapMoneyError.amountTooLarge) { try usd.minorUnits(major: 1e300) }
    }

    func testTheLargestAmountIsAllowedAndOneMoreIsNot() throws {
        let usd = try currency("USD")
        XCTAssertEqual(try usd.minorUnits(major: Decimal(100_000_000)), 100_000_000_00)
        assertThrows(YapMoneyError.amountTooLarge) { try usd.minorUnits(major: Decimal(string: "100000000.01")!) }
    }

    // MARK: Spoken Currency Names

    func testSpokenCurrencyNames() {
        let expected: [String: [String]] = [
            "EUR": ["euros", "euro", "€", "EUR", " Euros "],
            "USD": ["bucks", "buck", "dollars", "dollar", "$", "US dollars"],
            "GBP": ["pounds", "pound", "quid", "£"], "JPY": ["yen", "¥"], "INR": ["rupees", "₹"],
            "THB": ["baht", "฿"], "KRW": ["won", "₩"], "CAD": ["cad", "CA$", "Canadian  dollars"],
            "AUD": ["aud", "A$", "Aussie dollars"], "CHF": ["chf", "swiss francs"], "MXN": ["pesos", "mexican pesos"]
        ]
        for (code, names) in expected {
            for name in names {
                XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: name)?.code, code, name)
            }
        }
        XCTAssertNil(YapCurrencyCatalog.resolve(spoken: "bananas"))
        XCTAssertNil(YapCurrencyCatalog.resolve(spoken: ""))
    }

    func testNamesOfSeveralCurrenciesFollowTheTrip() {
        XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: "pesos")?.isUncertain, true)
        XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: "dollars")?.isUncertain, false)
        XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: "dollars", preferring: "CAD")?.code, "CAD")
        XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: "pesos", preferring: "PHP")?.code, "PHP")
        XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: "dollars", preferring: "EUR")?.code, "USD")
        XCTAssertEqual(YapCurrencyCatalog.resolve(spoken: "quid", preferring: "EGP")?.code, "GBP")
    }

    // MARK: Conversion

    func testConversionIsExactAcrossDecimals() throws {
        let rates = try snapshot(["JPY": 150, "KWD": Decimal(string: "0.3")!, "EUR": Decimal(string: "0.8")!])
        XCTAssertEqual(try rates.convert(amountMinor: 100, from: "USD", to: "JPY"), 150)
        XCTAssertEqual(try rates.convert(amountMinor: 15_000, from: "JPY", to: "USD"), 10_000)
        XCTAssertEqual(try rates.convert(amountMinor: 1_000, from: "USD", to: "KWD"), 3_000)
        XCTAssertEqual(try rates.convert(amountMinor: 3_000, from: "KWD", to: "JPY"), 1_500)
        XCTAssertEqual(try rates.convert(amountMinor: 8_000, from: "EUR", to: "USD"), 10_000)
        XCTAssertEqual(try rates.convert(amountMinor: 1_234, from: "KWD", to: "kwd"), 1_234)
    }

    func testConversionRoundsHalvesAwayFromZeroOnBothSides() throws {
        // One cent is half a yen at 50, and just under at 49.
        XCTAssertEqual(try snapshot(["JPY": 50]).convert(amountMinor: 1, from: "USD", to: "JPY"), 1)
        XCTAssertEqual(try snapshot(["JPY": 50]).convert(amountMinor: -1, from: "USD", to: "JPY"), -1)
        XCTAssertEqual(try snapshot(["JPY": 49]).convert(amountMinor: 1, from: "USD", to: "JPY"), 0)
        XCTAssertEqual(try snapshot(["JPY": 50]).convert(amountMinor: 0, from: "USD", to: "JPY"), 0)
    }

    /// Checked against `Decimal`, which shares no code with the 128-bit integer path.
    func testConversionAgreesWithDecimalArithmetic() throws {
        var random = SeededRandom(seed: 11)
        let rates = YapCurrencyCatalog.bundledRates
        for _ in 0..<2_000 {
            let from = YapCurrencyCatalog.all.randomElement(using: &random)!
            let to = YapCurrencyCatalog.all.randomElement(using: &random)!
            let amount = Int64.random(in: 1...YapMoneyLimits.maximumMinorUnits, using: &random)
            let converted = try rates.convert(amountMinor: amount, from: from.code, to: to.code)
            let source = Decimal(rates.rate(for: from.code)!.billionthsPerUSD) * Decimal(from.minorUnitsPerMajor)
            let target = Decimal(rates.rate(for: to.code)!.billionthsPerUSD) * Decimal(to.minorUnitsPerMajor)
            let error = Decimal(converted) * source - Decimal(amount) * target
            XCTAssertLessThanOrEqual(abs(error) * 2, source, "\(from.code) to \(to.code)")
            XCTAssertEqual(try rates.convert(amountMinor: -amount, from: from.code, to: to.code), -converted)
        }
    }

    func testThereAndBackIsOffByNoMoreThanTheCoarserCurrency() throws {
        // To a finer currency and back nothing at all is lost.
        for amount: Int64 in [1, 7, 999, 10_000, 1_234_567] {
            let fine = try YapCurrencyCatalog.convert(amountMinor: amount, from: "JPY", to: "KWD")
            XCTAssertEqual(try YapCurrencyCatalog.convert(amountMinor: fine, from: "KWD", to: "JPY"), amount)
        }
        // Through whole yen, up to half a yen is.
        for amount: Int64 in [100, 999, 12_345, 999_999] {
            let yen = try YapCurrencyCatalog.convert(amountMinor: amount, from: "USD", to: "JPY")
            let back = try YapCurrencyCatalog.convert(amountMinor: yen, from: "JPY", to: "USD")
            XCTAssertLessThanOrEqual(abs(back - amount), 1)
        }
    }

    func testRateOverridesWinAndCanBeTakenBack() throws {
        var rates = YapCurrencyCatalog.bundledRates
        let bundled = try rates.convert(amountMinor: 10_000, from: "USD", to: "EUR")
        try rates.setOverride(YapExchangeRate(perUSD: Decimal(string: "0.5")!), for: "eur")
        XCTAssertEqual(try rates.convert(amountMinor: 10_000, from: "USD", to: "EUR"), 5_000)
        rates.removeOverride(for: "EUR")
        XCTAssertEqual(try rates.convert(amountMinor: 10_000, from: "USD", to: "EUR"), bundled)
        assertThrows(YapMoneyError.invalidRate) { try rates.setOverride(YapExchangeRate(perUSD: 2), for: "USD") }
        assertThrows(YapMoneyError.unknownCurrency) { try rates.setOverride(YapExchangeRate(perUSD: 2), for: "XXX") }
    }

    func testBadRatesAndMissingRatesAreRefused() throws {
        for rate in [Decimal.nan, 0, -1, 1_000_001] {
            assertThrows(YapMoneyError.invalidRate) { try YapExchangeRate(perUSD: rate) }
        }
        XCTAssertThrowsError(try JSONDecoder().decode([YapExchangeRate].self, from: Data("[0]".utf8)))
        assertThrows(YapMoneyError.missingRate) {
            try self.snapshot(["EUR": 1]).convert(amountMinor: 1, from: "USD", to: "JPY")
        }
        assertThrows(YapMoneyError.unknownCurrency) {
            try YapCurrencyCatalog.convert(amountMinor: 1, from: "USD", to: "XXX")
        }
    }

    func testAConversionThatDoesNotFitIsRefused() {
        assertThrows(YapMoneyError.overflow) {
            try YapCurrencyCatalog.convert(amountMinor: .max, from: "USD", to: "IDR")
        }
        assertThrows(YapMoneyError.overflow) {
            try YapCurrencyCatalog.convert(amountMinor: .min, from: "USD", to: "IDR")
        }
    }

    // MARK: Splitting

    func testCentsThatDoNotDivide() throws {
        let cases: [(total: Int64, people: Int, parts: [Int64])] = [
            (1_000, 3, [334, 333, 333]),
            (1, 3, [1, 0, 0]),
            (2, 3, [1, 1, 0]),
            (10_000, 7, [1_429, 1_429, 1_429, 1_429, 1_428, 1_428, 1_428]),
            (1_000, 11, [91, 91, 91, 91, 91, 91, 91, 91, 91, 91, 90]),
            (900, 3, [300, 300, 300])
        ]
        for (total, people, parts) in cases {
            let split = try YapMoneySplitter.apportion(total: total, weights: Array(repeating: 1, count: people))
            XCTAssertEqual(split, parts)
            XCTAssertEqual(split.reduce(0, +), total)
        }
    }

    func testTheOddCentGoesByTurns() throws {
        XCTAssertEqual(try YapMoneySplitter.apportion(total: 1_000, weights: [1, 1, 1], turn: 0), [334, 333, 333])
        XCTAssertEqual(try YapMoneySplitter.apportion(total: 1_000, weights: [1, 1, 1], turn: 1), [333, 334, 333])
        XCTAssertEqual(try YapMoneySplitter.apportion(total: 1_000, weights: [1, 1, 1], turn: 2), [333, 333, 334])
        XCTAssertEqual(try YapMoneySplitter.apportion(total: 1_000, weights: [1, 1, 1], turn: 3), [334, 333, 333])
        XCTAssertEqual(try YapMoneySplitter.apportion(total: 1_000, weights: [1, 1, 1], turn: -1), [333, 333, 334])
        XCTAssertEqual(try YapMoneySplitter.apportion(total: 1_001, weights: [1, 1, 1], turn: 2), [334, 333, 334])
    }

    func testTheOrderPeopleAreNamedInDoesNotMoveTheCent() throws {
        let one = try YapMoneySplitter.split(total: 1_000, participants: ["Maya", "Alex", "Zoe"], mode: .equal)
        let other = try YapMoneySplitter.split(total: 1_000, participants: ["zoe", " MAYA", "alex"], mode: .equal)
        XCTAssertEqual(one, other)
        XCTAssertEqual(one, ["alex": 334, "maya": 333, "zoe": 333])
    }

    func testWeightsGiveTheRemainderToWhoeverLostMost() throws {
        // 2:1:1 of 1001 is 500.5, 250.25 and 250.25.
        let split = try YapMoneySplitter.split(
            total: 1_001, participants: ["A", "B", "C"], mode: .shares(["A": 2, "B": 1, "C": 1]), turn: 2
        )
        XCTAssertEqual(split, ["a": 501, "b": 250, "c": 250])
    }

    func testAShareOfNothingNeverPaysTheOddCent() throws {
        for turn in 0..<4 {
            let split = try YapMoneySplitter.split(
                total: 1_000, participants: ["A", "B", "C", "D"],
                mode: .shares(["A": 1, "B": 0, "C": 1, "D": 1]), turn: turn
            )
            XCTAssertEqual(split["b"], 0)
            XCTAssertEqual(split.values.reduce(0, +), 1_000)
        }
    }

    func testPercentagesAreBasisPoints() throws {
        let split = try YapMoneySplitter.split(
            total: 10_001, participants: ["A", "B", "C"], mode: .percentages(["A": 3_333, "B": 3_333, "C": 3_334])
        )
        XCTAssertEqual(split.values.reduce(0, +), 10_001)
        XCTAssertEqual(split, ["a": 3_333, "b": 3_333, "c": 3_335])
        for points in [["A": 5_000, "B": 4_999], ["A": 5_000, "B": 5_001], ["A": 60, "B": 40]] {
            assertThrows(YapTripLedgerError.percentagesDoNotAddUp) {
                try YapMoneySplitter.split(total: 100, participants: ["A", "B"], mode: .percentages(points))
            }
        }
        assertThrows(YapTripLedgerError.negativeShare) {
            try YapMoneySplitter.split(
                total: 100, participants: ["A", "B"], mode: .percentages(["A": 10_001, "B": -1])
            )
        }
    }

    func testExactSharesHaveToAddUp() throws {
        func split(_ shares: [String: Int64]) throws -> [String: Int64] {
            try YapMoneySplitter.split(total: 6_000, participants: ["A", "B"], mode: .exactMinorUnits(shares))
        }
        XCTAssertEqual(try split(["a": 4_000, "B ": 2_000]), ["a": 4_000, "b": 2_000])
        assertThrows(YapTripLedgerError.shareSumMismatch) { try split(["A": 4_000, "B": 1_999]) }
        assertThrows(YapTripLedgerError.negativeShare) { try split(["A": 7_000, "B": -1_000]) }
        assertThrows(YapTripLedgerError.sharesDoNotMatchParticipants) { try split(["A": 6_000]) }
        assertThrows(YapTripLedgerError.sharesDoNotMatchParticipants) { try split(["A": 4_000, "C": 2_000]) }
        assertThrows(YapTripLedgerError.duplicateParticipant) { try split(["A": 4_000, "a": 2_000]) }
        assertThrows(YapMoneyError.overflow) { try split(["A": .max, "B": .max]) }
    }

    func testSplitsThatMakeNoSenseAreRefused() {
        func split(_ total: Int64, _ people: [String], _ mode: YapTripSplit = .equal) throws -> [String: Int64] {
            try YapMoneySplitter.split(total: total, participants: people, mode: mode)
        }
        assertThrows(YapTripLedgerError.noParticipants) { try split(100, []) }
        assertThrows(YapTripLedgerError.duplicateParticipant) { try split(100, ["Alex", " alex "]) }
        assertThrows(YapTripLedgerError.emptyName) { try split(100, ["Alex", "  "]) }
        assertThrows(YapMoneyError.zeroAmount) { try split(0, ["A"]) }
        assertThrows(YapMoneyError.negativeAmount) { try split(-1, ["A"]) }
        assertThrows(YapMoneyError.negativeAmount) { try split(.min, ["A"]) }
        assertThrows(YapMoneyError.amountTooLarge) { try split(100_000_000_01, ["A"]) }
        assertThrows(YapTripLedgerError.invalidWeights) { try split(100, ["A", "B"], .shares(["A": 0, "B": 0])) }
        assertThrows(YapTripLedgerError.invalidWeights) { try split(100, ["A", "B"], .shares(["A": .max, "B": 1])) }
    }

    /// Whatever the weights: the parts add up, and each is within one unit of its exact
    /// share.
    func testRandomSplitsAddUpAndStayWithinOneUnit() throws {
        var random = SeededRandom(seed: 5)
        for _ in 0..<3_000 {
            let weights = (0..<Int.random(in: 1...15, using: &random)).map { _ in Int64.random(in: 0...1_000, using: &random) }
            let sum = weights.reduce(0, +)
            guard sum > 0 else { continue }
            let total = Int64.random(in: 1...YapMoneyLimits.maximumMinorUnits, using: &random)
            let parts = try YapMoneySplitter.apportion(
                total: total, weights: weights, turn: Int.random(in: 0...50, using: &random)
            )
            XCTAssertEqual(parts.reduce(0, +), total)
            for (part, weight) in zip(parts, weights) {
                // |part - total * weight / sum| < 1, without dividing.
                XCTAssertLessThan(abs(part * sum - total * weight), sum)
            }
        }
    }

    // MARK: Names

    func testSpellingsOfOnePerson() {
        for spelling in ["Alex", "alex", " ALEX ", "Alex\u{200B}", "Ａlex", "\u{202A}Alex\u{202C}"] {
            XCTAssertEqual(YapTripName.key(spelling), "alex")
        }
        XCTAssertEqual(YapTripName.display("  Mary   Ann\n"), "Mary Ann")
        XCTAssertEqual(YapTripName.key("Jose\u{301}"), YapTripName.key("José"))
        XCTAssertNotEqual(YapTripName.key("José"), YapTripName.key("Jose"))
    }

    // MARK: The Ledger

    func testEqualSplitWithThePayer() throws {
        var trip = try makeTrip(["You", "Alex", "Maya"])
        try trip.addExpense(expense(9_000, "You", ["You", "Alex", "Maya"]))
        XCTAssertEqual(try trip.netBalances(), ["You": 6_000, "Alex": -3_000, "Maya": -3_000])
        XCTAssertEqual(try trip.totalSpentMinor(), 9_000)
    }

    func testAPayerWhoHasNoShareGetsEverythingBack() throws {
        var trip = try makeTrip(["You", "Alex", "Maya"])
        try trip.addExpense(expense(12_000, "You", ["Alex", "Maya"]))
        XCTAssertEqual(try trip.netBalances(), ["You": 12_000, "Alex": -6_000, "Maya": -6_000])
    }

    func testAnExpenseForPartOfTheGroupLeavesTheOthersAlone() throws {
        var trip = try makeTrip(["You", "Alex", "Maya", "Sam"])
        try trip.addExpense(expense(5_000, "Alex", ["Alex", "Maya"]))
        XCTAssertEqual(try trip.netBalances(), ["You": 0, "Alex": 2_500, "Maya": -2_500, "Sam": 0])
    }

    func testAnExpenseForThePayerAloneOwesNothing() throws {
        var trip = try makeTrip(["You", "Alex"])
        try trip.addExpense(expense(5_000, "You", ["You"]))
        XCTAssertEqual(try trip.netBalances(), ["You": 0, "Alex": 0])
        XCTAssertEqual(try trip.simplifiedSettlements(), [])
    }

    func testMayaPaysBackHalfwayThroughTheTrip() throws {
        var trip = try makeTrip(["You", "Maya"])
        try trip.addExpense(expense(10_000, "You", ["You", "Maya"]))
        let draft = try YapVoiceExpenseParser(ledger: trip).parse("Maya paid me back 30 dollars")
        try trip.addSettlement(XCTUnwrap(draft.makeSettlement()))
        XCTAssertEqual(try trip.netBalances(), ["You": 2_000, "Maya": -2_000])
        try trip.addExpense(expense(6_000, "Maya", ["You", "Maya"]))
        XCTAssertEqual(try trip.netBalances(), ["You": -1_000, "Maya": 1_000])
        // Paying back is not spending.
        XCTAssertEqual(try trip.totalSpentMinor(), 16_000)
    }

    func testPayingBackTooMuchTurnsTheDebtAround() throws {
        var trip = try makeTrip(["You", "Maya"])
        try trip.addExpense(expense(1_000, "You", ["You", "Maya"]))
        try trip.addSettlement(YapTripSettlement(from: "Maya", to: "You", amountMinor: 700, currencyCode: "USD"))
        XCTAssertEqual(
            try trip.simplifiedSettlements(), [YapTripTransfer(from: "You", to: "Maya", amountMinor: 200)]
        )
    }

    func testTheOddCentGoesRoundTheTable() throws {
        let people = ["You", "Alex", "Maya"]
        var trip = try makeTrip(people)
        for _ in 0..<30 { try trip.addExpense(expense(1_000, "You", people)) }
        let shares = try trip.balances().map(\.shareMinor)
        XCTAssertEqual(shares, [10_000, 10_000, 10_000])
    }

    func testExpensesThatDivideEvenlyDoNotUseUpATurn() throws {
        // Every second expense is odd: counting all of them would always pick the same one.
        var trip = try makeTrip(["A", "B"])
        for _ in 0..<10 {
            try trip.addExpense(expense(101, "A", ["A", "B"]))
            try trip.addExpense(expense(100, "A", ["A", "B"]))
        }
        XCTAssertEqual(try trip.balances().map(\.shareMinor), [1_005, 1_005])
    }

    func testWhoPaysDoesNotDecideWhoGetsTheOddCent() throws {
        for payer in ["A", "B", "C"] {
            var trip = try makeTrip(["A", "B", "C"])
            let item = expense(1_000, payer, ["A", "B", "C"])
            try trip.addExpense(item)
            XCTAssertEqual(try trip.shares(of: trip.expenses[0]), ["A": 334, "B": 333, "C": 333])
        }
    }

    func testAForeignExpenseIsConvertedOnceAndKeepsEveryCent() throws {
        // ¥1000 at 150 is $6.67. A third of the yen each, converted alone, would be $2.23,
        // $2.22 and $2.22 or lose a cent, depending on the rate.
        var trip = try makeTrip(["A", "B", "C"], rates: snapshot(["JPY": 150]))
        try trip.addExpense(expense(1_000, "A", ["A", "B", "C"], currency: "JPY"))
        XCTAssertEqual(try trip.balances().map(\.shareMinor), [223, 222, 222])
        XCTAssertEqual(try trip.netBalances().values.reduce(0, +), 0)
        XCTAssertEqual(try trip.shares(of: trip.expenses[0]), ["A": 334, "B": 333, "C": 333])
    }

    func testTripsInYenAndDinars() throws {
        for (code, amount, parts) in [("JPY", 1_000, [334, 333, 333]), ("KWD", 10_000, [3_334, 3_333, 3_333])] {
            var trip = try makeTrip(["A", "B", "C"], currency: code)
            try trip.addExpense(expense(Int64(amount), "A", ["A", "B", "C"], currency: code))
            XCTAssertEqual(try trip.balances().map(\.shareMinor), parts.map(Int64.init), code)
        }
    }

    func testAnAmountTooSmallToConvertOwesNothing() throws {
        var trip = try makeTrip(["A", "B"])
        try trip.addExpense(expense(1, "A", ["A", "B"], currency: "KRW"))
        XCTAssertEqual(try trip.netBalances(), ["A": 0, "B": 0])
    }

    func testEditingAnExpenseWorksEverythingOutAgain() throws {
        var trip = try makeTrip(["You", "Alex", "Maya"])
        var dinner = expense(9_000, "You", ["You", "Alex", "Maya"])
        try trip.addExpense(dinner)
        dinner.amountMinor = 6_000
        dinner.payer = "alex"
        dinner.participants = ["Alex", "Maya"]
        try trip.updateExpense(dinner)
        XCTAssertEqual(try trip.netBalances(), ["You": 0, "Alex": 3_000, "Maya": -3_000])
        XCTAssertEqual(trip.expenses[0].payer, "Alex")
        try trip.deleteExpense(id: dinner.id)
        XCTAssertEqual(try trip.netBalances(), ["You": 0, "Alex": 0, "Maya": 0])
    }

    func testChangingOneExpenseMovesNoCentInAnother() throws {
        var trip = try makeTrip(["A", "B", "C"])
        for _ in 0..<5 { try trip.addExpense(expense(1_000, "A", ["A", "B", "C"])) }
        let before = try trip.expenses.map { try trip.shares(of: $0) }
        var second = trip.expenses[1]
        second.title = "Breakfast"
        try trip.updateExpense(second)
        try trip.deleteExpense(id: trip.expenses[0].id)
        XCTAssertEqual(try trip.expenses.map { try trip.shares(of: $0) }, Array(before.dropFirst()))
    }

    func testUndoTakesBackEveryKindOfChange() throws {
        var trip = try makeTrip(["You", "Alex"])
        var states = [trip]
        let dinner = expense(1_001, "You", ["You", "Alex"])
        let payback = YapTripSettlement(from: "Alex", to: "You", amountMinor: 100, currencyCode: "USD")
        try trip.addExpense(dinner)
        states.append(trip)
        try trip.addExpense(expense(333, "Priya", ["You", "Priya"]))
        states.append(trip)
        var edited = dinner
        edited.amountMinor = 55
        try trip.updateExpense(edited)
        states.append(trip)
        try trip.addSettlement(payback)
        states.append(trip)
        try trip.deleteExpense(id: dinner.id)
        states.append(trip)
        try trip.deleteSettlement(id: payback.id)

        for state in states.reversed() {
            try trip.undo()
            XCTAssertTrue(trip == state)
        }
        XCTAssertEqual(trip.participants, ["You", "Alex"])
        XCTAssertFalse(trip.canUndo)
        assertThrows(YapTripLedgerError.nothingToUndo) { try trip.undo() }
    }

    func testUndoKeepsPeopleAddedByHand() throws {
        var trip = try makeTrip(["You"])
        try trip.addExpense(expense(100, "You", ["You", "Alex"]))
        try trip.addParticipant("Maya")
        try trip.undo()
        XCTAssertEqual(trip.participants, ["You", "Maya"])
    }

    func testUndoGoesBackALimitedNumberOfSteps() throws {
        var trip = try makeTrip(["You", "Alex"])
        for _ in 0..<(YapTripLedger.undoLimit + 5) { try trip.addExpense(expense(100, "You", ["You", "Alex"])) }
        for _ in 0..<YapTripLedger.undoLimit { try trip.undo() }
        XCTAssertFalse(trip.canUndo)
        XCTAssertEqual(trip.expenses.count, 5)
    }

    func testOnePersonInManySpellingsStaysOne() throws {
        var trip = try makeTrip(["You", "Alex"])
        try trip.addExpense(expense(1_000, " ALEX", ["you", "aLeX "]))
        try trip.addExpense(YapTripExpense(
            title: "Gas", amountMinor: 1_000, currencyCode: "usd", payer: "YOU", participants: ["alex", "You"],
            split: .exactMinorUnits(["ALEX": 700, "you": 300])
        ))
        XCTAssertEqual(trip.participants, ["You", "Alex"])
        XCTAssertEqual(try trip.netBalances(), ["You": 200, "Alex": -200])
        assertThrows(YapTripLedgerError.duplicateParticipant) { try trip.addParticipant(" alex") }
        assertThrows(YapTripLedgerError.duplicateParticipant) { try self.makeTrip(["Alex", "alex"]) }
        assertThrows(YapTripLedgerError.noParticipants) { try self.makeTrip([]) }
    }

    func testAChangeThatIsRefusedLeavesNothingBehind() throws {
        var trip = try makeTrip(["You", "Alex"])
        let dinner = expense(1_000, "You", ["You", "Alex"])
        try trip.addExpense(dinner)
        let before = trip
        assertThrows(YapTripLedgerError.duplicateIdentifier) { try trip.addExpense(dinner) }
        assertThrows(YapMoneyError.zeroAmount) { try trip.addExpense(self.expense(0, "Zoe", ["Zoe"])) }
        assertThrows(YapTripLedgerError.noParticipants) { try trip.addExpense(self.expense(10, "Zoe", [])) }
        assertThrows(YapTripLedgerError.emptyName) { try trip.addExpense(self.expense(10, " ", ["You"])) }
        assertThrows(YapMoneyError.unknownCurrency) {
            try trip.addExpense(self.expense(10, "Zoe", ["You"], currency: "XXX"))
        }
        assertThrows(YapTripLedgerError.expenseNotFound) { try trip.deleteExpense(id: UUID()) }
        assertThrows(YapTripLedgerError.settlementNotFound) { try trip.deleteSettlement(id: UUID()) }
        assertThrows(YapTripLedgerError.samePerson) {
            try trip.addSettlement(YapTripSettlement(from: "Alex", to: "alex", amountMinor: 5, currencyCode: "USD"))
        }
        assertThrows(YapMoneyError.negativeAmount) {
            try trip.addSettlement(YapTripSettlement(from: "Alex", to: "You", amountMinor: -5, currencyCode: "USD"))
        }
        XCTAssertTrue(trip == before)
        XCTAssertEqual(trip.participants, ["You", "Alex"])
        try trip.undo()
        XCTAssertTrue(trip.expenses.isEmpty)
    }

    func testAnotherBaseCurrencyStillAddsUpToZero() throws {
        var trip = try makeTrip(["A", "B", "C"])
        try trip.addExpense(expense(1_000, "A", ["A", "B", "C"], currency: "EUR"))
        try trip.addExpense(expense(77_777, "B", ["A", "C"], currency: "JPY"))
        for code in ["JPY", "KWD", "EUR", "INR"] {
            try trip.recalculate(baseCurrency: code)
            XCTAssertEqual(trip.baseCurrency, code)
            XCTAssertEqual(try trip.netBalances().values.reduce(0, +), 0)
        }
        assertThrows(YapMoneyError.missingRate) { try trip.recalculate(fxSnapshot: self.snapshot(["EUR": 1])) }
        XCTAssertEqual(trip.fxSnapshot, YapCurrencyCatalog.bundledRates)
    }

    // MARK: Settling Up

    func testAChainOfDebtsBecomesOnePayment() throws {
        var trip = try makeTrip(["A", "B", "C"])
        try trip.addExpense(expense(1_000, "B", ["A"]))
        try trip.addExpense(expense(1_000, "C", ["B"]))
        XCTAssertEqual(try trip.simplifiedSettlements(), [YapTripTransfer(from: "A", to: "C", amountMinor: 1_000)])
    }

    func testGroupsThatCancelOutAreFoundWhereLargestFirstMissesThem() throws {
        // Largest against largest needs five payments. {A, C, D} and {B, E, F} need four.
        let balances: [String: Int64] = ["A": 700, "B": 600, "C": -400, "D": -300, "E": -500, "F": -100]
        let transfers = try YapTripSettler.minimumTransfers(balances: balances)
        XCTAssertEqual(transfers.count, 4)
        assertSettles(transfers, balances)
    }

    /// Against every way there is to cut the group up.
    func testSettlementsAreTheTrueMinimum() throws {
        var random = SeededRandom(seed: 21)
        for _ in 0..<400 {
            let count = Int.random(in: 2...7, using: &random)
            var amounts = (1..<count).map { _ in Int64.random(in: -6...6, using: &random) }
            amounts.append(-amounts.reduce(0, +))
            let balances = Dictionary(uniqueKeysWithValues: amounts.enumerated().map { ("P\($0)", $1) })
            let transfers = try YapTripSettler.minimumTransfers(balances: balances)
            assertSettles(transfers, balances)
            let open = amounts.filter { $0 != 0 }
            XCTAssertEqual(transfers.count, open.count - mostZeroSumGroups(open), "\(amounts)")
        }
    }

    func testLargeGroupsSettleInFewerPaymentsThanPeople() throws {
        var random = SeededRandom(seed: 8)
        for count in [12, 13, 14, 25, 60] {
            var amounts = (1..<count).map { _ in Int64.random(in: -50_000...50_000, using: &random) }
            amounts.append(-amounts.reduce(0, +))
            let balances = Dictionary(uniqueKeysWithValues: amounts.enumerated().map { ("P\($0)", $1) })
            let transfers = try YapTripSettler.minimumTransfers(balances: balances)
            XCTAssertLessThan(transfers.count, count)
            assertSettles(transfers, balances)
        }
    }

    func testPairsThatCancelOutAreTakenInLargeGroups() throws {
        var balances: [String: Int64] = [:]
        for index in 1...10 {
            balances["In\(index)"] = Int64(index * 7)
            balances["Out\(index)"] = Int64(index * -7)
        }
        let transfers = try YapTripSettler.minimumTransfers(balances: balances)
        XCTAssertEqual(transfers.count, 10)
        assertSettles(transfers, balances)
    }

    func testSettlementsAreTheSameEveryTime() throws {
        let balances: [String: Int64] = ["D": 5, "A": 5, "C": -5, "B": -5]
        let first = try YapTripSettler.minimumTransfers(balances: balances)
        XCTAssertEqual(first.count, 2)
        for _ in 0..<20 {
            let again = Dictionary(uniqueKeysWithValues: balances.shuffled().map { ($0.key, $0.value) })
            XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: again), first)
        }
    }

    func testBalancesThatDoNotAddUpAreRefused() {
        assertThrows(YapTripLedgerError.unbalanced) { try YapTripSettler.minimumTransfers(balances: ["A": 2, "B": -1]) }
        assertThrows(YapMoneyError.overflow) { try YapTripSettler.minimumTransfers(balances: ["A": .max, "B": 1]) }
        XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: [:]), [])
        XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: ["A": 0, "B": 0]), [])
    }

    // MARK: 500 Trips

    /// Whole trips at random: several currencies, payers and kinds of split, repayments,
    /// edits, deletions and undo. The books balance to the last unit after each change, and
    /// the payments suggested at the end bring everybody to exactly zero.
    func testFiveHundredRandomTripsNeverLoseACent() throws {
        var random = SeededRandom(seed: 2_026)
        let codes = ["USD", "EUR", "GBP", "JPY", "KRW", "KWD", "BHD", "INR", "THB", "CHF", "MXN"]
        var kinds: Set<Int> = []
        var cutPayments = 0
        for scenario in 0..<500 {
            // Some trips are of amounts up to the limit, whose debts are above it.
            let most = scenario % 20 == 0 ? YapMoneyLimits.maximumMinorUnits : 2_000_000
            let people = (0..<Int.random(in: 2...14, using: &random)).map { "P\($0)" }
            var trip = try makeTrip(people, currency: codes.randomElement(using: &random)!)
            for _ in 0..<Int.random(in: 1...18, using: &random) {
                let action = Int.random(in: 0..<10, using: &random)
                kinds.insert(action)
                switch action {
                case 0:
                    let pair = people.shuffled(using: &random)
                    try trip.addSettlement(YapTripSettlement(
                        from: pair[0], to: pair[1], amountMinor: Int64.random(in: 1...500_000, using: &random),
                        currencyCode: codes.randomElement(using: &random)!
                    ))
                case 1 where !trip.expenses.isEmpty:
                    try trip.deleteExpense(id: trip.expenses.randomElement(using: &random)!.id)
                case 2 where !trip.expenses.isEmpty:
                    var edited = randomExpense(people, codes, upTo: most, &random)
                    edited.id = trip.expenses.randomElement(using: &random)!.id
                    try trip.updateExpense(edited)
                case 3 where trip.canUndo:
                    try trip.undo()
                default:
                    try trip.addExpense(randomExpense(people, codes, upTo: most, &random))
                }
                XCTAssertEqual(try trip.netBalances().values.reduce(0, +), 0, "Trip \(scenario)")
            }
            let rows = try trip.balances()
            XCTAssertEqual(rows.reduce(0) { $0 + $1.paidMinor }, try trip.totalSpentMinor(), "Trip \(scenario)")
            XCTAssertEqual(rows.reduce(0) { $0 + $1.shareMinor }, try trip.totalSpentMinor(), "Trip \(scenario)")
            for item in trip.expenses {
                XCTAssertEqual(try trip.shares(of: item).values.reduce(0, +), item.amountMinor, "Trip \(scenario)")
            }

            let transfers = try trip.simplifiedSettlements()
            let pairs = Set(transfers.map { [$0.from, $0.to] }).count
            XCTAssertLessThanOrEqual(pairs, people.count - 1, "Trip \(scenario)")
            cutPayments += transfers.count - pairs
            assertSettles(transfers, try trip.netBalances())
            for transfer in transfers {
                try trip.addSettlement(YapTripSettlement(
                    from: transfer.from, to: transfer.to, amountMinor: transfer.amountMinor,
                    currencyCode: trip.baseCurrency
                ))
            }
            XCTAssertTrue(try trip.netBalances().values.allSatisfy { $0 == 0 }, "Trip \(scenario)")
            XCTAssertEqual(try trip.simplifiedSettlements(), [], "Trip \(scenario)")
        }
        XCTAssertEqual(kinds.count, 10)
        XCTAssertGreaterThan(cutPayments, 0)
    }

    func testTripsOfTheLargestAmountsStillAddUp() throws {
        var trip = try makeTrip(["A", "B", "C"], currency: "IDR")
        for payer in ["A", "B", "B"] {
            try trip.addExpense(expense(YapMoneyLimits.maximumMinorUnits, payer, ["A", "B", "C"], currency: "KWD"))
        }
        XCTAssertEqual(try trip.netBalances().values.reduce(0, +), 0)
        assertSettles(try trip.simplifiedSettlements(), try trip.netBalances())
    }

    func testADebtAboveTheLimitIsSuggestedInPaymentsThatCanBeRecorded() throws {
        let limit = YapMoneyLimits.maximumMinorUnits
        var trip = try makeTrip(["You", "Alex"])
        try trip.addExpense(expense(limit, "You", ["Alex"]))
        try trip.addExpense(expense(1, "You", ["Alex"]))
        let transfers = try trip.simplifiedSettlements()
        XCTAssertEqual(transfers.map(\.amountMinor), [limit, 1])
        // Said as one, recorded as two.
        XCTAssertTrue(try YapTripLedgerExporter.message(for: trip, isPrivacyLocked: false)
            .hasSuffix("To settle up:\n• Alex pays me $100,000,000.01"))
        for transfer in transfers {
            try trip.addSettlement(YapTripSettlement(
                from: transfer.from, to: transfer.to, amountMinor: transfer.amountMinor, currencyCode: "USD"
            ))
        }
        XCTAssertEqual(try trip.netBalances(), ["You": 0, "Alex": 0])

        for (owed, parts) in [(limit, [limit]), (limit * 2, [limit, limit]), (limit * 2 + 7, [limit, limit, 7])] {
            let balances = ["A": owed, "B": -owed]
            let transfers = try YapTripSettler.minimumTransfers(balances: balances)
            XCTAssertEqual(transfers.map(\.amountMinor), parts)
            assertSettles(transfers, balances)
        }
    }

    func testDebtsTooLargeToEverSettleAreRefused() throws {
        let most = YapMoneyLimits.maximumOwedMinorUnits
        XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: ["A": most, "B": -most]).count, 10_000)
        for owed in [most + 1, .max] {
            assertThrows(YapMoneyError.amountTooLarge) {
                try YapTripSettler.minimumTransfers(balances: ["A": owed, "B": -owed])
            }
        }
    }

    func testNobodyIsToldToPayThemselves() throws {
        XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: ["Alex": 10, " alex ": -10]), [])
        XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: ["Alex": 10, "ALEX\u{200B}": 5, "Maya": -15]), [
            YapTripTransfer(from: "Maya", to: "ALEX", amountMinor: 15)
        ])
        // Alex is owed 4 in all, whatever the spellings say one by one.
        XCTAssertEqual(try YapTripSettler.minimumTransfers(balances: ["Alex": 10, "alex": -6, "Maya": -4]), [
            YapTripTransfer(from: "Maya", to: "Alex", amountMinor: 4)
        ])
        assertThrows(YapTripLedgerError.emptyName) {
            try YapTripSettler.minimumTransfers(balances: [" ": 10, "Alex": -10])
        }
        assertThrows(YapMoneyError.overflow) {
            try YapTripSettler.minimumTransfers(balances: ["Alex": .max, "alex": 1])
        }
    }

    // MARK: On Disk

    func testATripComesBackFromDiskAsItWas() throws {
        let store = try makeStore()
        var trip = try makeTrip(["You", "Alex", "Maya"], currency: "EUR")
        trip.ambientTimelineID = "2026-12-22"
        try trip.addExpense(expense(1_000, "You", ["You", "Alex", "Maya"], currency: "JPY"))
        try trip.addExpense(YapTripExpense(
            title: "Hotel", amountMinor: 999, currencyCode: "USD", payer: "Maya", participants: ["You", "Maya"],
            split: .percentages(["You": 2_500, "Maya": 7_500]), note: "Late"
        ))
        try trip.addSettlement(YapTripSettlement(from: "Alex", to: "You", amountMinor: 5, currencyCode: "EUR"))
        try store.save(trip)
        var loaded = try XCTUnwrap(store.load(id: trip.id))
        XCTAssertTrue(loaded == trip)
        XCTAssertEqual(try loaded.balances(), try trip.balances())
        // What could be undone still can be.
        try loaded.undo()
        XCTAssertTrue(loaded.settlements.isEmpty)
        // One file and the lock, and no half-written one next to them.
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: store.directory.path)),
            ["\(trip.id.uuidString).json", YapTripLedgerStore.lockName]
        )
    }

    func testTheStoreListsNewestFirstAndDeletes() throws {
        let store = try makeStore()
        XCTAssertEqual(try store.loadAll().ledgers.count, 0)
        let old = try YapTripLedger(
            name: "Old", baseCurrency: "USD", participants: ["A"], createdAt: Date(timeIntervalSince1970: 1)
        )
        let new = try YapTripLedger(
            name: "New", baseCurrency: "USD", participants: ["A"], createdAt: Date(timeIntervalSince1970: 2)
        )
        try store.save(old)
        try store.save(new)
        XCTAssertEqual(try store.loadAll().ledgers.map(\.name), ["New", "Old"])
        try store.delete(id: new.id)
        try store.delete(id: new.id)
        XCTAssertNil(try store.load(id: new.id))
        XCTAssertEqual(try store.loadAll().ledgers.map(\.name), ["Old"])
    }

    func testADamagedFileIsReportedAndKept() throws {
        let store = try makeStore()
        let trip = try makeTrip(["A"])
        try store.save(trip)
        let broken = store.directory.appendingPathComponent("\(UUID().uuidString).json")
        try Data("{".utf8).write(to: broken)
        let all = try store.loadAll()
        XCTAssertEqual(all.ledgers.count, 1)
        XCTAssertEqual(all.unreadable, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
    }

    func testAFileWhoseSharesDoNotAddUpIsRefused() throws {
        var trip = try makeTrip(["A", "B"])
        try trip.addExpense(YapTripExpense(
            title: "Gas", amountMinor: 1_000, currencyCode: "USD", payer: "A", participants: ["A", "B"],
            split: .exactMinorUnits(["A": 600, "B": 400])
        ))
        let json = String(decoding: try JSONEncoder().encode(trip), as: UTF8.self)
        XCTAssertNoThrow(try JSONDecoder().decode(YapTripLedger.self, from: Data(json.utf8)))
        for (from, to) in [("600", "601"), ("\"amountMinor\":1000", "\"amountMinor\":-1000"), ("\"version\":1", "\"version\":2")] {
            let changed = json.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, json)
            XCTAssertThrowsError(try JSONDecoder().decode(YapTripLedger.self, from: Data(changed.utf8)), to)
        }
    }

    func testAnUpdateThatFailsSavesNothing() throws {
        let store = try makeStore()
        let trip = try makeTrip(["You", "Alex"])
        try store.save(trip)
        XCTAssertThrowsError(try store.update(id: trip.id) {
            try $0.addExpense(self.expense(100, "You", ["You", "Alex"]))
            try $0.addExpense(self.expense(0, "You", ["You"]))
        })
        XCTAssertEqual(try store.load(id: trip.id)?.expenses.count, 0)
        XCTAssertNil(try store.update(id: UUID()) { _ in })
    }

    func testUpdatesAtTheSameTimeAreAllKept() throws {
        let store = try makeStore()
        let trip = try makeTrip(["You", "Alex"])
        try store.save(trip)
        DispatchQueue.concurrentPerform(iterations: 40) { _ in
            _ = try? store.update(id: trip.id) { try $0.addExpense(self.expense(101, "You", ["You", "Alex"])) }
        }
        XCTAssertEqual(try store.load(id: trip.id)?.expenses.count, 40)
    }

    func testOnlyTheVersionThatIsKnownIsRead() throws {
        let json = String(decoding: try JSONEncoder().encode(makeTrip(["A"])), as: UTF8.self)
        for version in ["-1", "0", "2", "\(Int.min)", "\(Int.max)"] {
            let changed = json.replacingOccurrences(of: "\"version\":1", with: "\"version\":\(version)")
            XCTAssertNotEqual(changed, json)
            assertThrows(YapTripLedgerError.unsupportedVersion, version) {
                try JSONDecoder().decode(YapTripLedger.self, from: Data(changed.utf8))
            }
        }
    }

    #if os(macOS)
    /// Several processes change one trip at the same time and no change is lost. The others
    /// run this same test, and know by the environment that they are to help.
    func testUpdatesFromSeveralProcessesAreAllKept() throws {
        func addTwenty(to id: UUID, in directory: URL) throws {
            let store = YapTripLedgerStore(directory: directory, lockTimeout: 300)
            for _ in 0..<20 {
                try store.update(id: id) { try $0.addExpense(self.expense(101, "You", ["You", "Alex"])) }
            }
        }
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["YAP_TRIP_STORE"], let id = environment["YAP_TRIP_ID"].flatMap(UUID.init) {
            return try addTwenty(to: id, in: URL(fileURLWithPath: path))
        }
        let store = try makeStore()
        let trip = try makeTrip(["You", "Alex"])
        try store.save(trip)
        let helpers = try (0..<3).map { _ in
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
            helper.arguments = [
                "-XCTest", "YapCoreTests.YapTripSplitTests/testUpdatesFromSeveralProcessesAreAllKept",
                Bundle(for: Self.self).bundlePath
            ]
            helper.environment = environment.merging(
                ["YAP_TRIP_STORE": store.directory.path, "YAP_TRIP_ID": trip.id.uuidString]
            ) { $1 }
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
            return helper
        }
        let own = Result { try addTwenty(to: trip.id, in: store.directory) }
        for helper in helpers {
            helper.waitUntilExit()
            XCTAssertEqual(helper.terminationStatus, 0)
        }
        XCTAssertNoThrow(try own.get())
        XCTAssertEqual(try store.load(id: trip.id)?.expenses.count, 80)
    }
    #endif

    func testEveryStepWaitsForTheLockAndGivesUpInTheEnd() throws {
        let store = YapTripLedgerStore(directory: try makeStore().directory, lockTimeout: 0.05)
        let trip = try makeTrip(["You"])
        try store.save(trip)
        let path = store.directory.appendingPathComponent(YapTripLedgerStore.lockName).path
        let other = open(path, O_RDWR)
        XCTAssertGreaterThanOrEqual(other, 0)
        XCTAssertEqual(flock(other, LOCK_EX), 0)
        assertThrows(YapTripLedgerStoreError.busy) { try store.save(trip) }
        assertThrows(YapTripLedgerStoreError.busy) { try store.load(id: trip.id) }
        assertThrows(YapTripLedgerStoreError.busy) { try store.loadAll() }
        assertThrows(YapTripLedgerStoreError.busy) { try store.update(id: trip.id) { _ in } }
        assertThrows(YapTripLedgerStoreError.busy) { try store.delete(id: trip.id) }
        close(other)
        XCTAssertNotNil(try store.load(id: trip.id))
    }

    /// The folder itself or one above it, leading somewhere or nowhere.
    func testAFolderBehindALinkIsRefused() throws {
        let files = FileManager.default
        let base = try makeStore().directory
        let outside = base.appendingPathComponent("outside")
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: base.appendingPathComponent("live"), withDestinationURL: outside)
        let nowhere = base.appendingPathComponent("nowhere")
        try files.createSymbolicLink(at: base.appendingPathComponent("dangling"), withDestinationURL: nowhere)
        let trip = try makeTrip(["You"])
        for path in ["live", "live/trips", "live/a/b", "dangling", "dangling/trips"] {
            let store = YapTripLedgerStore(directory: base.appendingPathComponent(path))
            assertThrows(YapTripLedgerStoreError.unsafeLocation, path) { try store.save(trip) }
            assertThrows(YapTripLedgerStoreError.unsafeLocation, path) { try store.load(id: trip.id) }
            assertThrows(YapTripLedgerStoreError.unsafeLocation, path) { try store.loadAll() }
            assertThrows(YapTripLedgerStoreError.unsafeLocation, path) { try store.delete(id: trip.id) }
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertFalse(files.fileExists(atPath: nowhere.path))
    }

    func testAFileThatIsALinkIsNeitherReadNorReplacedNorDeleted() throws {
        let files = FileManager.default
        let store = try makeStore()
        let trip = try makeTrip(["You"])
        try store.save(trip)
        let file = store.directory.appendingPathComponent("\(trip.id.uuidString).json")
        let outside = store.directory.appendingPathComponent("outside")
        try files.moveItem(at: file, to: outside)
        let content = try Data(contentsOf: outside)
        for target in [outside, store.directory.appendingPathComponent("nowhere")] {
            try files.createSymbolicLink(at: file, withDestinationURL: target)
            assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.load(id: trip.id) }
            assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.save(trip) }
            assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.update(id: trip.id) { _ in } }
            assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.delete(id: trip.id) }
            XCTAssertEqual(try store.loadAll().unreadable, 1)
            XCTAssertNoThrow(try files.destinationOfSymbolicLink(atPath: file.path))
            try files.removeItem(at: file)
        }
        XCTAssertEqual(try Data(contentsOf: outside), content)
        XCTAssertFalse(files.fileExists(atPath: store.directory.appendingPathComponent("nowhere").path))
    }

    func testALockThatIsALinkIsRefused() throws {
        let files = FileManager.default
        let store = try makeStore()
        let trip = try makeTrip(["You"])
        try files.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let outside = store.directory.appendingPathComponent("outside")
        let lock = store.directory.appendingPathComponent(YapTripLedgerStore.lockName)
        try files.createSymbolicLink(at: lock, withDestinationURL: outside)
        assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.save(trip) }
        XCTAssertFalse(files.fileExists(atPath: outside.path))
        try Data().write(to: outside)
        assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.save(trip) }
    }

    func testWhatIsNotAPlainFileIsRefusedWithoutWaiting() throws {
        let store = try makeStore()
        let trip = try makeTrip(["You"])
        try store.save(trip)
        let file = store.directory.appendingPathComponent("\(trip.id.uuidString).json")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.load(id: trip.id) }
        assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.save(trip) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.load(id: trip.id) }
        assertThrows(YapTripLedgerStoreError.unsafeLocation) { try store.delete(id: trip.id) }
    }

    func testATripUnderAnotherTripsNameIsRefused() throws {
        let store = try makeStore()
        let (one, other) = (try makeTrip(["You"]), try makeTrip(["You"]))
        try store.save(one)
        try FileManager.default.moveItem(
            at: store.directory.appendingPathComponent("\(one.id.uuidString).json"),
            to: store.directory.appendingPathComponent("\(other.id.uuidString).json")
        )
        assertThrows(YapTripLedgerStoreError.identifierMismatch) { try store.load(id: other.id) }
        assertThrows(YapTripLedgerStoreError.identifierMismatch) { try store.update(id: other.id) { _ in } }
        XCTAssertNil(try store.load(id: one.id))
        let all = try store.loadAll()
        XCTAssertEqual(all.ledgers.count, 0)
        XCTAssertEqual(all.unreadable, 1)
        // Nor can an update turn one trip into another.
        try store.save(one)
        assertThrows(YapTripLedgerStoreError.identifierMismatch) { try store.update(id: one.id) { $0 = other } }
    }

    func testAFileThatIsTooLargeIsNotRead() throws {
        let store = try makeStore()
        let trip = try makeTrip(["You"])
        try store.save(trip)
        let file = store.directory.appendingPathComponent("\(trip.id.uuidString).json")
        // A trip that is fine but for the spaces behind it.
        var data = try Data(contentsOf: file)
        data.append(Data(repeating: 0x20, count: YapTripLedgerStore.maximumFileBytes - data.count))
        try data.write(to: file)
        XCTAssertNotNil(try store.load(id: trip.id))
        data.append(0x20)
        try data.write(to: file)
        assertThrows(YapTripLedgerStoreError.fileTooLarge) { try store.load(id: trip.id) }
        XCTAssertEqual(try store.loadAll().unreadable, 1)
    }

    func testATripTooLargeToReadAgainIsNotSaved() throws {
        let store = try makeStore()
        let trip = try makeTrip(["You"])
        try store.save(trip)
        assertThrows(YapTripLedgerStoreError.fileTooLarge) {
            try store.update(id: trip.id) {
                $0.rename(to: String(repeating: "x", count: YapTripLedgerStore.maximumFileBytes))
            }
        }
        XCTAssertEqual(try store.load(id: trip.id)?.name, "")
    }

    func testEveryFileIsProtectedUnlessOpen() throws {
        XCTAssertEqual(YapTripLedgerStore.protection, .completeUnlessOpen)
        let store = try makeStore()
        let trip = try makeTrip(["You", "Alex"])
        try store.save(trip)
        for _ in 0..<2 {
            for name in ["\(trip.id.uuidString).json", YapTripLedgerStore.lockName] {
                let path = store.directory.appendingPathComponent(name).path
                let type = try FileManager.default.attributesOfItem(atPath: path)[.protectionKey] as? FileProtectionType
                XCTAssertEqual(type, .completeUnlessOpen, name)
            }
            // The file that replaces it is too.
            try store.update(id: trip.id) { try $0.addExpense(self.expense(100, "You", ["Alex"])) }
        }
    }

    // MARK: Spoken Expenses

    private struct Heard {
        var say: String
        var payer = "You"
        var amount: Int64
        var currency = "USD"
        var purpose: String
        var people: [String]
        var warnings: [YapExpenseParseWarning] = []
        var line: UInt = #line
    }

    private func check(_ heard: [Heard], with parser: YapVoiceExpenseParser = YapVoiceExpenseParser()) {
        for item in heard {
            do {
                let draft = try parser.parse(item.say)
                XCTAssertEqual(draft.kind, .expense, item.say, line: item.line)
                XCTAssertEqual(draft.payer, item.payer, item.say, line: item.line)
                XCTAssertEqual(draft.amountMinor, item.amount, item.say, line: item.line)
                XCTAssertEqual(draft.currencyCode, item.currency, item.say, line: item.line)
                XCTAssertEqual(draft.description, item.purpose, item.say, line: item.line)
                XCTAssertEqual(draft.participants, item.people, item.say, line: item.line)
                XCTAssertTrue(draft.split == .equal, item.say, line: item.line)
                XCTAssertTrue(draft.warnings == item.warnings, item.say, line: item.line)
            } catch {
                XCTFail("\(item.say): \(error)", line: item.line)
            }
        }
    }

    func testEverydaySentences() {
        check([
            Heard(say: "paid 84 euros for dinner with Alex and Maya", amount: 8_400, currency: "EUR",
                  purpose: "dinner", people: ["You", "Alex", "Maya"]),
            Heard(say: "Alex paid $125.50 for uber for me, Alex, Maya, and Sam", payer: "Alex", amount: 12_550,
                  purpose: "uber", people: ["You", "Alex", "Maya", "Sam"]),
            Heard(say: "Paid $1,234.56 for the villa with Alex, Maya & Sam!", amount: 123_456,
                  purpose: "villa", people: ["You", "Alex", "Maya", "Sam"]),
            Heard(say: "Dinner with Alex and Maya, I paid 84 euros", amount: 8_400, currency: "EUR",
                  purpose: "Dinner", people: ["You", "Alex", "Maya"]),
            Heard(say: "84 euros dinner, Alex paid, split three ways with me and Maya", payer: "Alex", amount: 8_400,
                  currency: "EUR", purpose: "dinner", people: ["Alex", "You", "Maya"]),
            Heard(say: "paid 84 euros for dinner with Alex and Maya last night at Nobu", amount: 8_400,
                  currency: "EUR", purpose: "dinner", people: ["You", "Alex", "Maya"]),
            Heard(say: "paid by Alex 40 euros for lunch with me", payer: "Alex", amount: 4_000, currency: "EUR",
                  purpose: "lunch", people: ["Alex", "You"]),
            Heard(say: "paid 100 dollars split 50/50 with Alex for gas", amount: 10_000,
                  purpose: "gas", people: ["You", "Alex"]),
            Heard(say: "paid 45 dollars for Alex's birthday cake with Maya", amount: 4_500,
                  purpose: "Alex's birthday cake", people: ["You", "Maya"]),
            Heard(say: "Bought 3 beers for 18 euros with Sam", amount: 1_800, currency: "EUR",
                  purpose: "beers", people: ["You", "Sam"]),
            Heard(say: "my wife paid 60 euros for dinner with me", payer: "My wife", amount: 6_000, currency: "EUR",
                  purpose: "dinner", people: ["My wife", "You"])
        ])
    }

    func testSpokenNumbers() {
        check([
            Heard(say: "paid eighty four euros for sushi with Alex and Maya", amount: 8_400, currency: "EUR",
                  purpose: "sushi", people: ["You", "Alex", "Maya"]),
            Heard(say: "paid eighty-four euros for sushi with Alex", amount: 8_400, currency: "EUR",
                  purpose: "sushi", people: ["You", "Alex"]),
            Heard(say: "paid twelve thousand five hundred yen for ramen with Alex", amount: 12_500, currency: "JPY",
                  purpose: "ramen", people: ["You", "Alex"]),
            Heard(say: "paid a hundred twenty bucks for gas with Sam", amount: 12_000,
                  purpose: "gas", people: ["You", "Sam"]),
            Heard(say: "paid a hundred and twenty quid for gas with Sam", amount: 12_000, currency: "GBP",
                  purpose: "gas", people: ["You", "Sam"]),
            Heard(say: "paid twelve point five dollars for tea with Sam", amount: 1_250,
                  purpose: "tea", people: ["You", "Sam"]),
            Heard(say: "paid twelve dollars and fifty cents for tea with Sam", amount: 1_250,
                  purpose: "tea", people: ["You", "Sam"]),
            Heard(say: "paid two lakh rupees for the resort with Sam", amount: 20_000_000, currency: "INR",
                  purpose: "resort", people: ["You", "Sam"]),
            Heard(say: "paid 5k yen for a taxi with Sam", amount: 5_000, currency: "JPY",
                  purpose: "taxi", people: ["You", "Sam"])
        ])
    }

    func testFortyTwoFifty() throws {
        let trip = YapVoiceExpenseParser(knownParticipants: ["You", "Alex"], defaultCurrency: "USD")
        let draft = try trip.parse("paid forty two fifty for lunch with Alex")
        XCTAssertEqual(draft.amountMinor, 4_250)
        XCTAssertTrue(draft.warnings == [.currencyAssumed("USD"), .ambiguousAmount(alternativeMinor: 425_000)])
        XCTAssertTrue(draft.needsConfirmation)
        XCTAssertLessThanOrEqual(draft.confidence, 0.5)
        // There is no half yen.
        XCTAssertEqual(try trip.parse("paid forty two fifty yen for lunch with Alex").amountMinor, 4_250)
    }

    func testSeparatorsAndSymbolsInAmounts() {
        let cases: [(String, Int64, String)] = [
            ("12,50 euros", 1_250, "EUR"), ("1.234,50 euros", 123_450, "EUR"), ("€84", 8_400, "EUR"),
            ("84€", 8_400, "EUR"), ("EUR 84", 8_400, "EUR"), ("1,00,000 rupees", 10_000_000, "INR"),
            ("$.99", 99, "USD"), ("2,400 baht", 240_000, "THB"), ("CA$20", 2_000, "CAD"),
            ("$20 Canadian", 2_000, "CAD"), ("25 Canadian dollars", 2_500, "CAD"), ("30 KWD", 30_000, "KWD"),
            ("1.234 KWD", 1_234, "KWD"), ("50 pence", 50, "GBP"), ("50,000 won", 50_000, "KRW")
        ]
        for (amount, minor, code) in cases {
            check([Heard(say: "paid \(amount) for coffee with Alex", amount: minor, currency: code,
                         purpose: "coffee", people: ["You", "Alex"])])
        }
    }

    func testForLeavesOutWhoeverPaidAndWithDoesNot() throws {
        let say = "paid 120 dollars for concert tickets for Alex and Maya"
        check([
            Heard(say: say, amount: 12_000, purpose: "concert tickets", people: ["Alex", "Maya"],
                  warnings: [.payerExcluded]),
            Heard(say: "paid 120 dollars for concert tickets with Alex and Maya", amount: 12_000,
                  purpose: "concert tickets", people: ["You", "Alex", "Maya"])
        ])
        let including = try YapVoiceExpenseParser(forExcludesPayer: false).parse(say)
        XCTAssertEqual(including.participants, ["You", "Alex", "Maya"])
        XCTAssertTrue(including.warnings.isEmpty)
    }

    func testExactSharesInASentence() throws {
        for say in [
            "paid 60 bucks for groceries, 40 for Alex and 20 for Maya",
            "paid sixty bucks for groceries, forty for Alex and twenty for Maya",
            "paid 60 dollars for groceries, Alex 40, Maya 20",
            "paid $60 for groceries, $40 for Alex and the rest for Maya"
        ] {
            let draft = try YapVoiceExpenseParser().parse(say)
            XCTAssertEqual(draft.amountMinor, 6_000, say)
            XCTAssertEqual(draft.description, "groceries", say)
            XCTAssertEqual(draft.participants, ["Alex", "Maya"], say)
            XCTAssertTrue(draft.split == .exactMinorUnits(["Alex": 4_000, "Maya": 2_000]), say)
            XCTAssertEqual(draft.confidence, 1, say)
        }
    }

    func testPercentagesInASentence() throws {
        for say in [
            "paid 100 dollars for the hotel, 60% me, 40% Alex",
            "paid 100 dollars for the hotel, me 60 percent, Alex 40 percent",
            "paid 100 dollars for the hotel, sixty percent for me and the rest for Alex"
        ] {
            let draft = try YapVoiceExpenseParser().parse(say)
            XCTAssertEqual(draft.description, "hotel", say)
            XCTAssertTrue(draft.split == .percentages(["You": 6_000, "Alex": 4_000]), say)
        }
        let thirds = try YapVoiceExpenseParser().parse("paid $90 for gas, 33.33% me, 33.33% Alex, 33.34% Maya")
        XCTAssertTrue(thirds.split == .percentages(["You": 3_333, "Alex": 3_333, "Maya": 3_334]))
    }

    func testRepaymentsInASentence() throws {
        let cases: [(say: String, from: String, to: String, amount: Int64, isCertain: Bool)] = [
            ("Maya paid me back 30 dollars", "Maya", "You", 3_000, true),
            ("I paid Maya back 30 dollars for the taxi", "You", "Maya", 3_000, true),
            ("paid back Alex $12.50", "You", "Alex", 1_250, true),
            ("Alex paid back 30 dollars", "Alex", "You", 3_000, true),
            ("Alex paid back 30 dollars to Maya", "Alex", "Maya", 3_000, true),
            ("got 30 dollars back from Maya", "Maya", "You", 3_000, true),
            ("Alex reimbursed Maya 20 bucks", "Alex", "Maya", 2_000, true),
            ("Alex paid me 30 dollars", "Alex", "You", 3_000, false),
            ("Sent Maya 25 dollars", "You", "Maya", 2_500, false),
            ("received 500 dollars from Maya", "Maya", "You", 50_000, false)
        ]
        for item in cases {
            let draft = try YapVoiceExpenseParser().parse(item.say)
            XCTAssertEqual(draft.kind, .settlement, item.say)
            XCTAssertEqual(draft.payer, item.from, item.say)
            XCTAssertEqual(draft.recipient, item.to, item.say)
            XCTAssertEqual(draft.amountMinor, item.amount, item.say)
            XCTAssertTrue(draft.warnings == (item.isCertain ? [] : [.repaymentAssumed]), item.say)
            XCTAssertNil(draft.makeExpense(), item.say)
        }
    }

    func testWhoOwesWhomInASentence() {
        check([
            Heard(say: "Alex owes me 20 dollars for lunch", amount: 2_000, purpose: "lunch", people: ["Alex"]),
            Heard(say: "I owe Maya 15 quid for the pub", payer: "Maya", amount: 1_500, currency: "GBP",
                  purpose: "pub", people: ["You"])
        ])
    }

    func testSentencesOnATrip() {
        let trip = YapVoiceExpenseParser(knownParticipants: ["You", "Alex", "Maya", "Sam"], defaultCurrency: "EUR")
        let all = ["You", "Alex", "Maya", "Sam"]
        check([
            Heard(say: "Paid 40 for gas", amount: 4_000, currency: "EUR", purpose: "gas", people: all,
                  warnings: [.currencyAssumed("EUR"), .everyoneAssumed]),
            Heard(say: "Alex covered the 2,400 baht hotel for all of us", payer: "Alex", amount: 240_000,
                  currency: "THB", purpose: "hotel", people: all),
            Heard(say: "paid 90 euros for sushi for everyone except Sam", amount: 9_000, currency: "EUR",
                  purpose: "sushi", people: ["You", "Alex", "Maya"]),
            Heard(say: "paid 20 euros for beers with alex and maya", amount: 2_000, currency: "EUR",
                  purpose: "beers", people: ["You", "Alex", "Maya"]),
            Heard(say: "Priya paid 50 euros for snacks for everyone", payer: "Priya", amount: 5_000,
                  currency: "EUR", purpose: "snacks", people: all + ["Priya"], warnings: [.newParticipant("Priya")]),
            Heard(say: "paid 100 euros for the boat split 3 ways", amount: 10_000, currency: "EUR", purpose: "boat",
                  people: all, warnings: [.everyoneAssumed, .headcountMismatch(said: 3, named: 4)])
        ], with: trip)
    }

    func testNumbersThatAreNotTheAmount() throws {
        check([
            Heard(say: "paid 45 euros for 2 pizzas with Alex", amount: 4_500, currency: "EUR",
                  purpose: "2 pizzas", people: ["You", "Alex"]),
            Heard(say: "at 7 pm paid 45 euros for pizza with Alex", amount: 4_500, currency: "EUR",
                  purpose: "pizza", people: ["You", "Alex"], warnings: [.payerAssumed]),
            Heard(say: "paid 45 euros for pizza with a 20% tip with Alex", amount: 4_500, currency: "EUR",
                  purpose: "pizza with a 20 % tip", people: ["You", "Alex"])
        ])
        let trip = YapVoiceExpenseParser(knownParticipants: ["You", "Alex"], defaultCurrency: "EUR")
        XCTAssertEqual(try trip.parse("room 12, paid 84 for dinner with Alex").amountMinor, 8_400)
        assertThrows(YapExpenseParseError.multipleAmounts) { try trip.parse("room 12, dinner 84 with Alex") }
    }

    func testWhatIsUnsureIsSaid() {
        check([
            Heard(say: "Dinner was 84 euros, split with Alex and Maya.", amount: 8_400, currency: "EUR",
                  purpose: "Dinner", people: ["You", "Alex", "Maya"], warnings: [.payerAssumed]),
            Heard(say: "paid 500 pesos for tacos with Alex", amount: 50_000, currency: "MXN", purpose: "tacos",
                  people: ["You", "Alex"], warnings: [.ambiguousCurrency("MXN")]),
            Heard(say: "paid 50 euros for Disneyland", amount: 5_000, currency: "EUR", purpose: "Disneyland",
                  people: ["You"], warnings: [.uncertainName("Disneyland"), .participantsMissing]),
            Heard(say: "Alex paid 50 euros for lunch with Maya", payer: "Alex", amount: 5_000, currency: "EUR",
                  purpose: "lunch", people: ["Alex", "Maya"], warnings: [.speakerNotIncluded]),
            Heard(say: "paid 20 bucks with Alex", amount: 2_000, purpose: "", people: ["You", "Alex"],
                  warnings: [.descriptionMissing]),
            Heard(say: "paid 20 bucks for coffee with maya", amount: 2_000, purpose: "coffee",
                  people: ["You", "Maya"], warnings: [.uncertainName("Maya")])
        ])
    }

    func testSentencesThatAreRefusedInsteadOfGuessed() {
        let cases: [(String, YapExpenseParseError)] = [
            ("", .emptyUtterance), (" ... ", .emptyUtterance),
            ("paid for dinner with Alex", .missingAmount), ("how much did Alex pay", .missingAmount),
            ("paid 84 for dinner with Alex", .missingCurrency), ("paid 50 cents for gum", .missingCurrency),
            ("paid $84 euros for lunch", .conflictingCurrencies),
            ("paid 30 euros for lunch and 20 dollars for gas with Alex", .conflictingCurrencies),
            ("paid 1.234 euros for the villa", .ambiguousAmount), ("paid five six dollars for gum", .ambiguousAmount),
            ("paid 1,2,3 dollars for gum", .ambiguousAmount), ("paid 12 34 dollars for gum", .ambiguousAmount),
            ("paid five six seven dollars for gum", .ambiguousAmount), ("paid one oh five dollars for gum", .ambiguousAmount),
            ("paid 5 thousand 200 yen for gum", .ambiguousAmount), ("paid forty two fifty ten dollars", .ambiguousAmount),
            ("paid 84 euros no wait 94 for dinner", .multipleAmounts),
            ("paid 84 euros for dinner plus 10 tip", .multipleAmounts),
            ("paid 84 euros for dinner, tip 10, with Alex", .multipleAmounts),
            ("paid 84 euros plus 10 for dinner with Alex", .multipleAmounts),
            ("paid 20 euros each for me and Alex", .amountPerPerson),
            ("paid zero dollars for lunch", .zeroAmount), ("paid $0.00 for lunch", .zeroAmount),
            ("paid -50 dollars for lunch", .negativeAmount), ("paid minus fifty dollars for lunch", .negativeAmount),
            ("paid -$50 for lunch", .negativeAmount), ("paid $-50 for lunch", .negativeAmount),
            ("paid 200 million dollars for a yacht", .amountTooLarge),
            ("paid $100,000,000.01 for a yacht", .amountTooLarge),
            ("paid 99999999999999999999999 dollars for lunch", .amountTooLarge),
            ("paid 10.50 yen for gum", .tooManyDecimals), ("paid 10.555 dollars for gum", .ambiguousAmount),
            ("paid 10.5555 dollars for gum", .tooManyDecimals),
            ("Alex and I paid 50 euros for dinner", .multiplePayers),
            ("He paid 50 euros for dinner", .unclearPerson), ("paid 60 dollars for lunch with him", .unclearPerson),
            ("Alex hasn't paid 20 dollars", .notAnExpense), ("Alex didn't pay 20 dollars", .notAnExpense),
            ("Got a 20 dollar refund from the hotel", .notAnExpense),
            ("paid 60 bucks for groceries, 40 for Alex and 10 for Maya", .sharesDoNotAddUp),
            ("paid 60 dollars for tacos, 60% me, 30% Alex", .percentagesDoNotAddUp)
        ]
        for (say, expected) in cases {
            assertThrows(expected, say) { try YapVoiceExpenseParser().parse(say) }
        }
    }

    func testAnyNumberOfDecimalsIsReadOrRefusedAndNeverCrashes() throws {
        for zeros in [3, 9, 14, 17, 18, 19, 20, 40, 400] {
            let tiny = "0." + String(repeating: "0", count: zeros) + "1"
            for amount in ["$\(tiny)", "\(tiny) KWD", "\(tiny) yen", "$5\(tiny.dropFirst())", "$123456789012345\(tiny.dropFirst())"] {
                assertThrows(YapExpenseParseError.tooManyDecimals, amount) {
                    try YapVoiceExpenseParser().parse("paid \(amount) for dinner with Alex")
                }
            }
            // Zeros at the end say nothing, however many.
            let long = "12.5" + String(repeating: "0", count: zeros)
            XCTAssertEqual(try YapVoiceExpenseParser().parse("paid $\(long) for dinner with Alex").amountMinor, 1_250)
            assertThrows(YapExpenseParseError.zeroAmount) {
                try YapVoiceExpenseParser().parse("paid $0.\(String(repeating: "0", count: zeros)) for dinner")
            }
        }
        assertThrows(YapExpenseParseError.percentagesDoNotAddUp) {
            try YapVoiceExpenseParser().parse("paid $10 for gas, 60.0000000000000000000000% me, 30% Alex")
        }
        assertThrows(YapExpenseParseError.tooManyDecimals) {
            try YapVoiceExpenseParser().parse("paid $10 for gas, 60.0000000000000000000001% me, 40% Alex")
        }
        assertThrows(YapMoneyError.overflow) { try YapMoneyMath.powerOfTen(19) }
        XCTAssertEqual(try YapMoneyMath.powerOfTen(18), 1_000_000_000_000_000_000)
    }

    /// Every kind of dash, with and without spaces, in front of and behind every way to say
    /// a currency.
    func testNoNegativeAmountBecomesPositive() {
        let parser = YapVoiceExpenseParser(knownParticipants: ["You", "Alex"], defaultCurrency: "USD")
        for sign in ["-", "\u{2212}", "–", "—", "\u{2011}", "\u{FE63}", "\u{FF0D}", "\u{2796}", "\u{2796}\u{FE0F}", "minus ", "negative "] {
            for amount in [
                "\(sign)50", "\(sign) 50", "\(sign)50 dollars", "\(sign) 50 dollars", "\(sign).50 dollars",
                "\(sign) .50 dollars", "\(sign)₩5000", "\(sign) ₩5000", "₩\(sign)5000", "₩ \(sign) 5000",
                "\(sign)$50", "$\(sign)50", "$\(sign).50", "\(sign)$.50", "\(sign)CA$50", "\(sign)฿50", "\(sign)KWD 50",
                "\(sign) KWD 50", "\(sign)kwd 50", "KWD \(sign)50", "KWD \(sign) 50", "\(sign)KWD50", "\(sign)Rs. 50",
                "\(sign)fifty dollars", "\(sign) fifty dollars", "\(sign)a hundred dollars", "\(sign)\(sign)50 dollars",
                "\(sign)(50 dollars)", "\(sign)US $50", "\(sign) US $50", "\(sign)USD $50", "\(sign)USD $ 50", "\(sign)U.S. $50",
                "\(sign)CA $50", "\(sign)AU $50", "\(sign)NZ $50", "\(sign)SG $50", "\(sign)Australian $50", "US $\(sign)50",
                "US \(sign)$50", "USD $\(sign)50", "\(sign)point five dollars", "\(sign) point five dollars",
                "\(sign)$ point five", "\(sign)USD point five", "\(sign)about 50 dollars"
            ] {
                assertThrows(YapExpenseParseError.negativeAmount, amount) {
                    try parser.parse("paid \(amount) for dinner with Alex")
                }
            }
        }
        assertThrows(YapExpenseParseError.negativeAmount) { try parser.parse("Alex paid me back - 50 dollars") }
        assertThrows(YapExpenseParseError.negativeAmount) {
            try parser.parse("paid 60 bucks for groceries, - 40 for Alex and 100 for me")
        }
        for say in ["paid 84 euros for dinner minus 10", "paid 84 euros-10", "paid 84 euros - 10"] {
            assertThrows(YapExpenseParseError.multipleAmounts, say) { try parser.parse(say) }
            assertThrows(YapExpenseParseError.negativeAmount, say) { try parser.parse(say + " for Alex") }
        }
    }

    /// The sentences of the second audit, word for word.
    func testNoSignIsLostInFrontOfACurrencyOrAPoint() {
        for say in [
            "I paid -US $50 for lunch with Alex", "I paid \u{2212}USD $50 for lunch with Alex",
            "I paid minus point five dollars for lunch with Alex", "I paid \u{2796}\u{FE0F}50 dollars for lunch with Alex",
            "I paid \u{2796}50 dollars for lunch with Alex"
        ] {
            assertThrows(YapExpenseParseError.negativeAmount, say) { try YapVoiceExpenseParser().parse(say) }
        }
    }

    func testNoDashIsLostAroundARepayment() throws {
        let trip = YapVoiceExpenseParser(knownParticipants: ["You", "Alex", "Maya"], defaultCurrency: "USD")
        for parser in [YapVoiceExpenseParser(), trip] {
            for dash in ["-", "\u{2212}", "–", "—", "\u{2796}\u{FE0F}"] {
                for say in [
                    "Alex paid me back \(dash) 50 dollars", "Alex paid me \(dash) 50 dollars", "Alex paid Maya back \(dash) $50",
                    "got \(dash) 50 dollars back from Alex", "Dinner with Alex \(dash) 50 dollars"
                ] {
                    assertThrows(YapExpenseParseError.negativeAmount, say) { try parser.parse(say) }
                }
                for say in [
                    "Alex paid me back 30 dollars \(dash) 10", "Alex paid me back 30 dollars \(dash) and 10",
                    "Alex paid me back 30 dollars \(dash) about 10", "Alex paid me back 30 dollars\(dash)10",
                    "Alex paid me back $30 \(dash) $10", "Alex paid me back 30 dollars for dinner \(dash) 10",
                    "got 30 dollars back from Alex \(dash) 10", "paid 84 euros for dinner \(dash) 10"
                ] {
                    assertThrows(YapExpenseParseError.multipleAmounts, say) { try parser.parse(say) }
                }
                // Less than nothing for Alex, or 10 off the total: refused as either.
                XCTAssertThrowsError(try parser.parse("paid 84 euros for dinner with Alex \(dash) 10"), dash)
            }
            for say in ["Alex paid me back 30 dollars, 10", "Alex paid me back 30 dollars less 10",
                        "Alex paid me back 30 dollars and then 10", "10 Alex paid me back 30 dollars"] {
                assertThrows(YapExpenseParseError.multipleAmounts, say) { try parser.parse(say) }
            }
            // Numbers in passing are still fine.
            XCTAssertEqual(try parser.parse("Alex paid me back 30 dollars for 2 beers").amountMinor, 3_000)
        }
    }

    func testCentsThatCannotBeReadAreNotLeftOut() throws {
        let cases: [(String, YapExpenseParseError)] = [
            ("12 dollars and 1000000000000000 cents", .amountTooLarge), ("12 dollars 1000000000000000 cents", .amountTooLarge),
            ("12 dollars and 99999999999999999999999999 cents", .amountTooLarge),
            ("12 dollars 1000000000000000", .amountTooLarge), ("1000000000000000 cents", .amountTooLarge),
            ("12 dollars and 150 cents", .ambiguousAmount), ("12 dollars and 5.5 cents", .ambiguousAmount),
            ("12 dollars and 0.00000000000000000001 cents", .ambiguousAmount),
            ("12 dollars and five six cents", .ambiguousAmount), ("12 dollars and 50 pence", .conflictingCurrencies)
        ]
        let parser = YapVoiceExpenseParser(knownParticipants: ["You", "Alex"], defaultCurrency: "USD")
        for (amount, expected) in cases {
            assertThrows(expected, amount) { try parser.parse("I paid \(amount) for lunch with Alex") }
        }
        for amount in ["12 dollars and 50 cents", "12 dollars and 50¢", "12 dollars 50"] {
            XCTAssertEqual(try parser.parse("I paid \(amount) for lunch with Alex").amountMinor, 1_250, amount)
        }
    }

    func testDecimalsSaidAsPoint() throws {
        let cases: [(String, Int64)] = [
            ("point five dollars", 50), ("$ point five", 50), ("zero point five dollars", 50), ("12 point 5 dollars", 1_250),
            ("12 point five dollars", 1_250), ("twelve point oh five dollars", 1_205), ("US $50", 5_000), ("U.S. $50", 5_000)
        ]
        for (amount, minor) in cases {
            check([Heard(say: "paid \(amount) for gum with Alex", amount: minor, purpose: "gum", people: ["You", "Alex"])])
        }
    }

    func testAnAmountWithMoreToItIsNotCutShort() {
        let parser = YapVoiceExpenseParser(knownParticipants: ["You", "Alex"], defaultCurrency: "JPY")
        for amount in [
            "one point five million yen", "one point five million", "1 point 5 million yen", "point five million yen",
            "half a million yen", "two dollars and a half", "twelve and a half dollars", "1½ dollars", "a dollar fifty"
        ] {
            assertThrows(YapExpenseParseError.ambiguousAmount, amount) {
                try parser.parse("paid \(amount) for the car with Alex")
            }
        }
    }

    func testDashesThatAreNoMinus() throws {
        check([
            Heard(say: "paid eighty-four euros for sushi with Alex", amount: 8_400, currency: "EUR",
                  purpose: "sushi", people: ["You", "Alex"]),
            Heard(say: "paid 84 euros for dinner - with Alex", amount: 8_400, currency: "EUR",
                  purpose: "dinner", people: ["You", "Alex"]),
            Heard(say: "paid 40 euros for a covid-19 test with Alex", amount: 4_000, currency: "EUR",
                  purpose: "covid-19 test", people: ["You", "Alex"]),
            Heard(say: "Dinner with Alex — I paid 84 euros", amount: 8_400, currency: "EUR",
                  purpose: "Dinner", people: ["You", "Alex"])
        ])
        for dash in ["—", " — ", " – "] {
            let draft = try YapVoiceExpenseParser().parse("paid 60 bucks for groceries\(dash)40 for Alex and 20 for Maya")
            XCTAssertTrue(draft.split == .exactMinorUnits(["Alex": 4_000, "Maya": 2_000]), dash)
        }
        // A range is not an amount.
        for range in ["10-20 dollars", "$10-20", "$40-$50", "10–20 dollars"] {
            XCTAssertThrowsError(try YapVoiceExpenseParser().parse("paid \(range) for gum with Alex"), range)
        }
    }

    func testNobodyPaysThemselvesBack() throws {
        let named = YapVoiceExpenseParser(speaker: "Priya", knownParticipants: ["priya ", "Maya"], defaultCurrency: "USD")
        for say in [
            "I received $50 from me", "I got $50 back from me", "I got $50 back from myself", "received $50 from myself",
            "Maya got $50 back from Maya", "Maya got $50 back from maya", "Maya received $50 from MAYA",
            "I paid myself back 50 dollars", "I sent me 50 dollars", "Maya paid Maya back 50 dollars",
            "Maya paid back 50 dollars to maya", "Maya sent maya 50 dollars", "I owe me 50 dollars",
            "Maya owes Maya 50 dollars"
        ] {
            assertThrows(YapExpenseParseError.unclearPerson, say) { try YapVoiceExpenseParser().parse(say) }
            assertThrows(YapExpenseParseError.unclearPerson, say) { try named.parse(say) }
        }
        // "Me" and the speaker's own name are one person.
        for say in ["Priya paid me back 50 dollars", "I got $50 back from priya", "I sent Priya 50 dollars"] {
            assertThrows(YapExpenseParseError.unclearPerson, say) { try named.parse(say) }
        }
        XCTAssertEqual(try named.parse("I got $50 back from maya").payer, "Maya")
    }

    func testAnyJumbleOfWordsIsReadOrRefusedAndNeverCrashes() {
        var random = SeededRandom(seed: 77)
        let words = [
            "paid", "Alex", "Maya", "me", "for", "with", "and", ",", ".", "$", "€", "84", "1,2", "-", "%", "fifty",
            "hundred", "point", "a", "the", "rest", "back", "to", "by", "owes", "everyone", "except", "split", "ways",
            "3", "percent", "bucks", "dinner", "from", "got", "million", "👩‍👩‍👧", "9999999999999999", "0.0000000000000000000001", "—", "KWD", "half", "in", "50", "50",
            "minus", "\u{2796}\u{FE0F}", "US", "cents", "½", "dollars"
        ]
        var read = 0
        let parser = YapVoiceExpenseParser(knownParticipants: ["You", "Alex", "Maya"], defaultCurrency: "USD")
        for _ in 0..<5_000 {
            let say = (0..<Int.random(in: 1...14, using: &random)).map { _ in words.randomElement(using: &random)! }
                .joined(separator: " ")
            guard let draft = try? parser.parse(say) else { continue }
            read += 1
            // Whatever it made of it can be added to a trip as it is.
            var trip = try? makeTrip(["You", "Alex", "Maya"])
            XCTAssertNoThrow(try {
                if let expense = draft.makeExpense() { try trip?.addExpense(expense) }
                if let settlement = draft.makeSettlement() { try trip?.addSettlement(settlement) }
            }(), say)
            XCTAssertEqual(try trip?.netBalances().values.reduce(0, +), 0, say)
        }
        XCTAssertGreaterThan(read, 100)
    }

    func testASpokenTripFromStartToFinish() throws {
        var trip = try makeTrip(["You", "Alex", "Maya"], currency: "EUR")
        for say in [
            "paid 84 euros for dinner with Alex and Maya",
            "Alex paid 45 euros for the taxi for me, Alex and Maya",
            "paid 60 euros for groceries, 40 for Alex and 20 for Maya",
            "Maya paid me back 30 euros"
        ] {
            let draft = try YapVoiceExpenseParser(ledger: trip).parse(say)
            XCTAssertFalse(draft.needsConfirmation, say)
            if let expense = draft.makeExpense() { try trip.addExpense(expense) }
            if let settlement = draft.makeSettlement() { try trip.addSettlement(settlement) }
        }
        XCTAssertEqual(try trip.netBalances(), ["You": 7_100, "Alex": -3_800, "Maya": -3_300])
        XCTAssertEqual(try trip.simplifiedSettlements(), [
            YapTripTransfer(from: "Alex", to: "You", amountMinor: 3_800),
            YapTripTransfer(from: "Maya", to: "You", amountMinor: 3_300)
        ])
    }

    // MARK: The Message

    func testTheMessage() throws {
        let trip = try lisbon()
        XCTAssertEqual(try YapTripLedgerExporter.message(for: trip, isPrivacyLocked: false), """
        🧳 Lisbon
        Total spent: €1,290.00

        Per person:
        • I paid €1,200.00, share €430.00: get back €770.00
        • Alex paid €90.00, share €430.00: owes €340.00
        • Maya paid €0.00, share €430.00: owes €430.00

        To settle up:
        • Alex pays me €340.00
        • Maya pays me €430.00
        """)
    }

    func testTheMessageWithEveryItem() throws {
        var trip = try lisbon(rates: snapshot(["EUR": 1, "JPY": 100]))
        try trip.addExpense(YapTripExpense(
            title: "", amountMinor: 1_000, currencyCode: "JPY", payer: "Maya", participants: ["You", "Maya"],
            split: .shares(["You": 3, "Maya": 1]), note: "Secret note"
        ))
        try trip.addSettlement(YapTripSettlement(from: "Maya", to: "You", amountMinor: 5_000, currencyCode: "EUR"))
        let message = try YapTripLedgerExporter.message(
            for: trip, isPrivacyLocked: false, senderName: "Priya", includesItems: true
        )
        XCTAssertTrue(message.hasSuffix("""
        To settle up:
        • Alex pays Priya €340.00
        • Maya pays Priya €372.50

        Expenses:
        • Hotel: €1,200.00, paid by Priya, for Priya, Alex and Maya
        • Taxi: €90.00, paid by Alex, for Priya, Alex and Maya
        • Expense: ¥1,000, paid by Maya, for Priya ¥750 and Maya ¥250

        Paid back:
        • Maya paid Priya €50.00

        Converted to EUR at rates of 2026-01-01.
        """), message)
        XCTAssertFalse(message.contains("Secret note"))
    }

    func testTheMessageWhenNobodyOwesAnything() throws {
        let message = try YapTripLedgerExporter.message(for: makeTrip(["You", "Alex"]), isPrivacyLocked: false)
        XCTAssertEqual(message, "🧳 Trip\nTotal spent: $0.00\n\n✅ All settled up, nobody owes anything.")
    }

    func testASenderNamedLikeSomeoneElseStaysMe() throws {
        let message = try YapTripLedgerExporter.message(for: lisbon(), isPrivacyLocked: false, senderName: " alex")
        XCTAssertTrue(message.contains("Alex pays me €340.00"))
    }

    func testTheMessageSaysWhenRatesWereSetByHand() throws {
        var trip = try makeTrip(["You", "Alex"])
        try trip.addExpense(expense(1_000, "You", ["You", "Alex"], currency: "JPY"))
        var rates = trip.fxSnapshot
        try rates.setOverride(YapExchangeRate(perUSD: 100), for: "JPY")
        try trip.recalculate(fxSnapshot: rates)
        let message = try YapTripLedgerExporter.message(for: trip, isPrivacyLocked: false)
        XCTAssertTrue(message.hasSuffix("Converted to USD at rates of 2026-12-22, some set by hand."))
        XCTAssertTrue(message.contains("Total spent: $10.00"))
    }

    // MARK: Privacy Lock

    func testUnderPrivacyLockNothingOfTheTripIsExported() throws {
        for includesItems in [false, true] {
            let message = try YapTripLedgerExporter.message(
                for: lisbon(), isPrivacyLocked: true, senderName: "Priya", includesItems: includesItems
            )
            XCTAssertEqual(message, YapTripLedgerExporter.lockedMessage)
        }
        // The same for every trip, so not even its size shows.
        XCTAssertEqual(
            try YapTripLedgerExporter.message(for: makeTrip(["Zoe"]), isPrivacyLocked: true),
            YapTripLedgerExporter.lockedMessage
        )
    }

    func testUnderPrivacyLockTheOverviewIsEmpty() throws {
        let locked = try YapTripOverview(ledger: lisbon(), isPrivacyLocked: true)
        XCTAssertEqual(locked, try YapTripOverview(ledger: makeTrip(["Zoe"]), isPrivacyLocked: true))
        XCTAssertEqual(locked.title, "Trip")
        XCTAssertNil(locked.totalSpentMinor)
        XCTAssertNil(locked.baseCurrency)
        XCTAssertTrue(locked.balances.isEmpty && locked.transfers.isEmpty)
        XCTAssertTrue(locked.expenses.isEmpty && locked.settlements.isEmpty)

        let open = try YapTripOverview(ledger: lisbon(), isPrivacyLocked: false)
        XCTAssertEqual(open.title, "Lisbon")
        XCTAssertEqual(open.transfers.count, 2)
    }

    func testPrintingATripOrADraftSaysNothingAboutIt() throws {
        let trip = try lisbon()
        let draft = try YapVoiceExpenseParser().parse("paid 84 euros for Lisbon hotel with Alex")
        let values: [Any] = [
            trip, trip.expenses, trip.expenses[0].split, try trip.balances(), try trip.simplifiedSettlements(),
            try YapTripOverview(ledger: trip, isPrivacyLocked: false), draft, Optional(draft) as Any,
            YapExpenseParseWarning.uncertainName("Alex"), YapTripSplit.exactMinorUnits(["Alex": 8_400])
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                for secret in ["Alex", "Maya", "Lisbon", "otel", "8400", "120000"] {
                    XCTAssertFalse(text.contains(secret), "\(type(of: value))")
                }
            }
        }
    }

    // MARK: Helpers

    private func currency(_ code: String) throws -> YapCurrency {
        try XCTUnwrap(YapCurrencyCatalog.currency(code))
    }

    private func snapshot(_ perUSD: [String: Decimal]) throws -> YapFXSnapshot {
        YapFXSnapshot(ratesAsOf: "2026-01-01", rates: try perUSD.mapValues { try YapExchangeRate(perUSD: $0) })
    }

    private func makeTrip(
        _ people: [String], currency: String = "USD", rates: YapFXSnapshot = YapCurrencyCatalog.bundledRates
    ) throws -> YapTripLedger {
        try YapTripLedger(name: "", baseCurrency: currency, participants: people, fxSnapshot: rates)
    }

    private func lisbon(rates: YapFXSnapshot = YapCurrencyCatalog.bundledRates) throws -> YapTripLedger {
        let people = ["You", "Alex", "Maya"]
        var trip = try YapTripLedger(name: " Lisbon ", baseCurrency: "EUR", participants: people, fxSnapshot: rates)
        try trip.addExpense(YapTripExpense(
            title: "Hotel", amountMinor: 120_000, currencyCode: "EUR", payer: "You", participants: people
        ))
        try trip.addExpense(YapTripExpense(
            title: "Taxi", amountMinor: 9_000, currencyCode: "EUR", payer: "Alex", participants: people
        ))
        return trip
    }

    private func expense(
        _ amount: Int64, _ payer: String, _ people: [String], currency: String = "USD"
    ) -> YapTripExpense {
        YapTripExpense(title: "Dinner", amountMinor: amount, currencyCode: currency, payer: payer, participants: people)
    }

    private func randomExpense(
        _ people: [String], _ codes: [String], upTo most: Int64, _ random: inout SeededRandom
    ) -> YapTripExpense {
        let sharing = Array(people.shuffled(using: &random).prefix(Int.random(in: 1...people.count, using: &random)))
        let amount = Int64.random(in: 1...most, using: &random)
        /// `total` cut at random into one part each.
        func cut(_ total: Int64) -> [Int64] {
            let marks = ((1..<sharing.count).map { _ in Int64.random(in: 0...total, using: &random) } + [0, total]).sorted()
            return zip(marks.dropFirst(), marks).map { $0 - $1 }
        }
        let split: YapTripSplit
        switch Int.random(in: 0..<4, using: &random) {
        case 0: split = .equal
        case 1: split = .exactMinorUnits(Dictionary(uniqueKeysWithValues: zip(sharing, cut(amount))))
        case 2: split = .percentages(Dictionary(uniqueKeysWithValues: zip(sharing, cut(10_000).map { Int($0) })))
        default:
            split = .shares(Dictionary(uniqueKeysWithValues: sharing.map { ($0, Int.random(in: 1...9, using: &random)) }))
        }
        return YapTripExpense(
            title: "Item", amountMinor: amount, currencyCode: codes.randomElement(using: &random)!,
            payer: people.randomElement(using: &random)!, participants: sharing, split: split
        )
    }

    private func makeStore() throws -> YapTripLedgerStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapTripSplitTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return YapTripLedgerStore(directory: directory)
    }

    /// Every payment is real, and together they bring every balance to zero.
    private func assertSettles(
        _ transfers: [YapTripTransfer], _ balances: [String: Int64], line: UInt = #line
    ) {
        var left = balances
        for transfer in transfers {
            XCTAssertGreaterThan(transfer.amountMinor, 0, line: line)
            XCTAssertNotEqual(transfer.from, transfer.to, line: line)
            left[transfer.from, default: 0] += transfer.amountMinor
            left[transfer.to, default: 0] -= transfer.amountMinor
        }
        XCTAssertTrue(left.values.allSatisfy { $0 == 0 }, line: line)
    }

    /// The most groups that add up to zero, by trying every one that holds the first person.
    private func mostZeroSumGroups(_ amounts: [Int64]) -> Int {
        guard let first = amounts.first else { return 0 }
        let others = Array(amounts.dropFirst())
        var most = 0
        for choice in 0..<(1 << others.count) {
            let inside = others.indices.filter { choice & (1 << $0) != 0 }.map { others[$0] }
            guard first + inside.reduce(0, +) == 0 else { continue }
            let outside = others.indices.filter { choice & (1 << $0) == 0 }.map { others[$0] }
            most = max(most, 1 + mostZeroSumGroups(outside))
        }
        return most
    }

    private func assertThrows<Failure: Error & Equatable, Value>(
        _ expected: Failure, _ message: String = "", line: UInt = #line, _ body: () throws -> Value
    ) {
        XCTAssertThrowsError(try body(), message, line: line) {
            XCTAssertEqual($0 as? Failure, expected, "\(message) \($0)", line: line)
        }
    }

    /// SplitMix64.
    private struct SeededRandom: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }
}
