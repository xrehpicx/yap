import Foundation

// Money for trips: which currencies there are, how many decimals each has, what they are
// called out loud, and how one is turned into another.
//
// Every amount is a whole number of minor units (cents, yen, fils) in an `Int64`. No amount
// is ever held or added up as a `Double`.

// MARK: - Limits and Errors

public enum YapMoneyLimits {
    /// The largest amount one expense or repayment may have, in minor units.
    public static let maximumMinorUnits: Int64 = 100_000_000_00
    /// The most that may be owed on a trip, everybody's debts together. Keeps the payments
    /// it takes to settle, each of at most `maximumMinorUnits`, to a number there is room for.
    public static let maximumOwedMinorUnits: Int64 = maximumMinorUnits * 10_000
}

/// Why an amount, a rate or a conversion was refused. Carries no names and no amounts, so
/// it is safe to log.
public enum YapMoneyError: Error, Equatable, Sendable {
    case unknownCurrency
    case notANumber
    case zeroAmount
    case negativeAmount
    case amountTooLarge
    /// More decimals than the currency has, such as ¥10.50.
    case tooManyDecimals
    case invalidRate
    case missingRate
    case overflow
}

// MARK: - Currency

public struct YapCurrency: Equatable, Hashable, Sendable, Identifiable {
    /// ISO 4217, in capitals.
    public let code: String
    /// How it is written in front of an amount. Never the same for two currencies.
    public let symbol: String
    public let name: String
    /// Decimals: 0 for yen, 2 for dollars, 3 for Kuwaiti dinars.
    public let minorUnitExponent: Int

    public var id: String { code }

    /// Minor units in one major unit: 1, 100 or 1000.
    public var minorUnitsPerMajor: Int64 {
        [1, 10, 100, 1_000][minorUnitExponent]
    }

    /// `1234567` as `$12,345.67`. The same on every iPhone, whatever its region, so that
    /// everyone who gets the message reads the same number.
    public func format(_ amountMinor: Int64) -> String {
        let digits = String(amountMinor.magnitude)
        let padded = String(repeating: "0", count: max(0, minorUnitExponent + 1 - digits.count)) + digits
        let whole = padded.dropLast(minorUnitExponent)
        var grouped = ""
        for (index, digit) in whole.enumerated() {
            if index > 0, (whole.count - index) % 3 == 0 { grouped.append(",") }
            grouped.append(digit)
        }
        if minorUnitExponent > 0 {
            grouped += "." + padded.suffix(minorUnitExponent)
        }
        // "CHF 12.00" and "$12.00": a symbol that ends in a letter needs the space.
        let space = symbol.last?.isLetter == true ? " " : ""
        return (amountMinor < 0 ? "-" : "") + symbol + space + grouped
    }

    /// An amount typed as a decimal, such as `12.5`, in minor units. Refuses one with more
    /// decimals than the currency has instead of rounding it.
    public func minorUnits(major: Decimal) throws -> Int64 {
        guard !major.isNaN, major.isFinite else { throw YapMoneyError.notANumber }
        guard major >= 0 else { throw YapMoneyError.negativeAmount }
        guard major > 0 else { throw YapMoneyError.zeroAmount }
        guard major <= Decimal(YapMoneyLimits.maximumMinorUnits) else { throw YapMoneyError.amountTooLarge }
        var scaled = major * Decimal(minorUnitsPerMajor)
        var whole = Decimal()
        NSDecimalRound(&whole, &scaled, 0, .plain)
        guard whole == scaled else { throw YapMoneyError.tooManyDecimals }
        let amount = NSDecimalNumber(decimal: whole).int64Value
        return try YapMoneyMath.validated(amount)
    }

    /// For a caller that only has a `Double`. It is read by its shortest decimal form, so
    /// `0.1` is ten cents exactly, and NaN and infinity are refused.
    public func minorUnits(major: Double) throws -> Int64 {
        guard major.isFinite else { throw YapMoneyError.notANumber }
        guard major >= 0 else { throw YapMoneyError.negativeAmount }
        // Past what a `Decimal` can hold.
        guard major <= Double(YapMoneyLimits.maximumMinorUnits) else { throw YapMoneyError.amountTooLarge }
        guard let decimal = Decimal(string: "\(major)", locale: Locale(identifier: "en_US_POSIX")) else {
            throw YapMoneyError.notANumber
        }
        return try minorUnits(major: decimal)
    }
}

// MARK: - Exact Arithmetic

enum YapMoneyMath {
    /// Throws when it does not fit, from 10^19 on.
    static func powerOfTen(_ exponent: Int) throws -> Int64 {
        var result: Int64 = 1
        for _ in 0..<max(0, exponent) { result = try multiply(result, 10) }
        return result
    }

    /// The amount itself, if it is one an expense may have.
    @discardableResult
    static func validated(_ amountMinor: Int64) throws -> Int64 {
        guard amountMinor >= 0 else { throw YapMoneyError.negativeAmount }
        guard amountMinor > 0 else { throw YapMoneyError.zeroAmount }
        guard amountMinor <= YapMoneyLimits.maximumMinorUnits else { throw YapMoneyError.amountTooLarge }
        return amountMinor
    }

    static func add(_ a: Int64, _ b: Int64) throws -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw YapMoneyError.overflow }
        return sum
    }

    static func subtract(_ a: Int64, _ b: Int64) throws -> Int64 {
        let (difference, overflow) = a.subtractingReportingOverflow(b)
        guard !overflow else { throw YapMoneyError.overflow }
        return difference
    }

    static func multiply(_ a: Int64, _ b: Int64) throws -> Int64 {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        guard !overflow else { throw YapMoneyError.overflow }
        return product
    }

    /// `a * b / divisor` through a 128-bit product, so nothing is lost on the way.
    static func multiplyDivide(
        _ a: UInt64, _ b: UInt64, by divisor: UInt64
    ) throws -> (quotient: UInt64, remainder: UInt64) {
        let product = a.multipliedFullWidth(by: b)
        guard divisor > 0, product.high < divisor else { throw YapMoneyError.overflow }
        return divisor.dividingFullWidth(product)
    }
}

// MARK: - Exchange Rates

/// How many units of a currency one US dollar buys, as a whole number of billionths.
public struct YapExchangeRate: Equatable, Hashable, Codable, Sendable {
    public static let scale: Int64 = 1_000_000_000
    /// From 0.000001 to 1,000,000 per dollar: wide enough for every currency in use.
    public static let allowedBillionths: ClosedRange<Int64> = 1_000...1_000_000_000_000_000

    public let billionthsPerUSD: Int64

    public init(billionthsPerUSD: Int64) throws {
        guard Self.allowedBillionths.contains(billionthsPerUSD) else { throw YapMoneyError.invalidRate }
        self.billionthsPerUSD = billionthsPerUSD
    }

    /// `perUSD` rounded to nine decimals. Refuses NaN, zero and negative rates.
    public init(perUSD: Decimal) throws {
        guard !perUSD.isNaN, perUSD.isFinite, perUSD > 0, perUSD <= 1_000_000 else {
            throw YapMoneyError.invalidRate
        }
        var scaled = perUSD * Decimal(Self.scale)
        var whole = Decimal()
        NSDecimalRound(&whole, &scaled, 0, .plain)
        try self.init(billionthsPerUSD: NSDecimalNumber(decimal: whole).int64Value)
    }

    public init(from decoder: Decoder) throws {
        try self.init(billionthsPerUSD: decoder.singleValueContainer().decode(Int64.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(billionthsPerUSD)
    }
}

/// The rates a trip is worked out with. A ledger keeps its own copy, so an old trip's
/// balances do not move when an app update brings newer rates.
public struct YapFXSnapshot: Equatable, Codable, Sendable {
    /// The day the rates are from, as `2026-12-22`.
    public private(set) var ratesAsOf: String
    private var rates: [String: YapExchangeRate]
    /// Rates set by hand or fetched later. Each wins over the snapshot's own.
    public private(set) var overrides: [String: YapExchangeRate]

    public init(ratesAsOf: String, rates: [String: YapExchangeRate]) {
        self.ratesAsOf = ratesAsOf
        self.rates = rates
        self.overrides = [:]
    }

    /// The rate for `code`. The dollar is the anchor: always exactly 1.
    public func rate(for code: String) -> YapExchangeRate? {
        guard let currency = YapCurrencyCatalog.currency(code) else { return nil }
        if currency.code == "USD" { return try? YapExchangeRate(billionthsPerUSD: YapExchangeRate.scale) }
        return overrides[currency.code] ?? rates[currency.code]
    }

    public mutating func setOverride(_ rate: YapExchangeRate, for code: String) throws {
        guard let currency = YapCurrencyCatalog.currency(code) else { throw YapMoneyError.unknownCurrency }
        guard currency.code != "USD" else { throw YapMoneyError.invalidRate }
        overrides[currency.code] = rate
    }

    public mutating func removeOverride(for code: String) {
        overrides[code.uppercased()] = nil
    }

    /// `amountMinor` in another currency, to the nearest minor unit, halves away from zero.
    ///
    /// Whole numbers all the way: minor units, times the two rates and the two decimal
    /// places as one fraction, divided once. `convert(-x) == -convert(x)`, and the same
    /// currency gives back the same amount.
    public func convert(amountMinor: Int64, from: String, to: String) throws -> Int64 {
        guard let source = YapCurrencyCatalog.currency(from), let target = YapCurrencyCatalog.currency(to) else {
            throw YapMoneyError.unknownCurrency
        }
        guard source != target else { return amountMinor }
        guard let sourceRate = rate(for: source.code), let targetRate = rate(for: target.code) else {
            throw YapMoneyError.missingRate
        }
        let numerator = try YapMoneyMath.multiply(targetRate.billionthsPerUSD, target.minorUnitsPerMajor)
        let denominator = try YapMoneyMath.multiply(sourceRate.billionthsPerUSD, source.minorUnitsPerMajor)
        let (quotient, remainder) = try YapMoneyMath.multiplyDivide(
            amountMinor.magnitude, numerator.magnitude, by: denominator.magnitude
        )
        let roundsUp = remainder >= denominator.magnitude - remainder
        guard quotient < UInt64(Int64.max) else { throw YapMoneyError.overflow }
        let magnitude = Int64(quotient) + (roundsUp ? 1 : 0)
        return amountMinor < 0 ? -magnitude : magnitude
    }
}

// MARK: - Catalog

public enum YapCurrencyCatalog {
    public static let all: [YapCurrency] = [
        YapCurrency(code: "USD", symbol: "$", name: "US dollar", minorUnitExponent: 2),
        YapCurrency(code: "EUR", symbol: "€", name: "Euro", minorUnitExponent: 2),
        YapCurrency(code: "GBP", symbol: "£", name: "British pound", minorUnitExponent: 2),
        YapCurrency(code: "JPY", symbol: "¥", name: "Japanese yen", minorUnitExponent: 0),
        YapCurrency(code: "KRW", symbol: "₩", name: "South Korean won", minorUnitExponent: 0),
        YapCurrency(code: "CAD", symbol: "CA$", name: "Canadian dollar", minorUnitExponent: 2),
        YapCurrency(code: "AUD", symbol: "A$", name: "Australian dollar", minorUnitExponent: 2),
        YapCurrency(code: "NZD", symbol: "NZ$", name: "New Zealand dollar", minorUnitExponent: 2),
        YapCurrency(code: "CHF", symbol: "CHF", name: "Swiss franc", minorUnitExponent: 2),
        YapCurrency(code: "INR", symbol: "₹", name: "Indian rupee", minorUnitExponent: 2),
        YapCurrency(code: "MXN", symbol: "MX$", name: "Mexican peso", minorUnitExponent: 2),
        YapCurrency(code: "THB", symbol: "฿", name: "Thai baht", minorUnitExponent: 2),
        YapCurrency(code: "SGD", symbol: "S$", name: "Singapore dollar", minorUnitExponent: 2),
        YapCurrency(code: "HKD", symbol: "HK$", name: "Hong Kong dollar", minorUnitExponent: 2),
        YapCurrency(code: "CNY", symbol: "CN¥", name: "Chinese yuan", minorUnitExponent: 2),
        YapCurrency(code: "TWD", symbol: "NT$", name: "New Taiwan dollar", minorUnitExponent: 2),
        YapCurrency(code: "SEK", symbol: "SEK", name: "Swedish krona", minorUnitExponent: 2),
        YapCurrency(code: "NOK", symbol: "NOK", name: "Norwegian krone", minorUnitExponent: 2),
        YapCurrency(code: "DKK", symbol: "DKK", name: "Danish krone", minorUnitExponent: 2),
        YapCurrency(code: "ISK", symbol: "ISK", name: "Icelandic króna", minorUnitExponent: 0),
        YapCurrency(code: "PLN", symbol: "PLN", name: "Polish złoty", minorUnitExponent: 2),
        YapCurrency(code: "CZK", symbol: "CZK", name: "Czech koruna", minorUnitExponent: 2),
        YapCurrency(code: "HUF", symbol: "HUF", name: "Hungarian forint", minorUnitExponent: 2),
        YapCurrency(code: "TRY", symbol: "₺", name: "Turkish lira", minorUnitExponent: 2),
        YapCurrency(code: "ZAR", symbol: "ZAR", name: "South African rand", minorUnitExponent: 2),
        YapCurrency(code: "BRL", symbol: "R$", name: "Brazilian real", minorUnitExponent: 2),
        YapCurrency(code: "AED", symbol: "AED", name: "UAE dirham", minorUnitExponent: 2),
        YapCurrency(code: "SAR", symbol: "SAR", name: "Saudi riyal", minorUnitExponent: 2),
        YapCurrency(code: "ILS", symbol: "₪", name: "Israeli shekel", minorUnitExponent: 2),
        YapCurrency(code: "EGP", symbol: "EGP", name: "Egyptian pound", minorUnitExponent: 2),
        YapCurrency(code: "MAD", symbol: "MAD", name: "Moroccan dirham", minorUnitExponent: 2),
        YapCurrency(code: "KWD", symbol: "KWD", name: "Kuwaiti dinar", minorUnitExponent: 3),
        YapCurrency(code: "BHD", symbol: "BHD", name: "Bahraini dinar", minorUnitExponent: 3),
        YapCurrency(code: "OMR", symbol: "OMR", name: "Omani rial", minorUnitExponent: 3),
        YapCurrency(code: "JOD", symbol: "JOD", name: "Jordanian dinar", minorUnitExponent: 3),
        YapCurrency(code: "TND", symbol: "TND", name: "Tunisian dinar", minorUnitExponent: 3),
        YapCurrency(code: "IDR", symbol: "IDR", name: "Indonesian rupiah", minorUnitExponent: 2),
        YapCurrency(code: "VND", symbol: "₫", name: "Vietnamese dong", minorUnitExponent: 0),
        YapCurrency(code: "PHP", symbol: "₱", name: "Philippine peso", minorUnitExponent: 2),
        YapCurrency(code: "MYR", symbol: "RM", name: "Malaysian ringgit", minorUnitExponent: 2),
        YapCurrency(code: "CLP", symbol: "CLP", name: "Chilean peso", minorUnitExponent: 0),
        YapCurrency(code: "COP", symbol: "COP", name: "Colombian peso", minorUnitExponent: 2)
    ]

    private static let byCode = Dictionary(uniqueKeysWithValues: all.map { ($0.code, $0) })

    /// The currency with this ISO code, in any case.
    public static func currency(_ code: String) -> YapCurrency? {
        byCode[code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()]
    }

    // MARK: Offline Rates

    /// Market rates of 2026-12-22 (00:02 UTC) from exchangerate-api.com, checked against
    /// the European Central Bank's of the day before. For working offline: a trip can
    /// override any of them.
    public static let bundledRates: YapFXSnapshot = {
        let millionthsPerUSD: [String: Int64] = [
            "USD": 1_000_000, "EUR": 934_632, "GBP": 782_516, "JPY": 161_686_261,
            "KRW": 1_333_076_404, "CAD": 1_438_659, "AUD": 1_541_426, "NZD": 1_862_517,
            "CHF": 866_399, "INR": 92_496_665, "MXN": 19_968_167, "THB": 34_170_915,
            "SGD": 1_301_263, "HKD": 7_831_261, "CNY": 6_712_050, "TWD": 33_043_897,
            "SEK": 10_504_915, "NOK": 9_953_319, "DKK": 6_985_288, "ISK": 127_342_066,
            "PLN": 4_135_826, "CZK": 22_866_194, "HUF": 341_518_161, "TRY": 51_469_660,
            "ZAR": 17_726_679, "BRL": 5_674_338, "AED": 3_672_500, "SAR": 3_750_000,
            "ILS": 3_324_246, "EGP": 53_931_851, "MAD": 10_339_771, "KWD": 311_548,
            "BHD": 376_000, "OMR": 384_497, "JOD": 709_000, "TND": 3_096_228,
            "IDR": 18_406_251_570, "VND": 26_082_433_176, "PHP": 64_249_196, "MYR": 4_187_060,
            "CLP": 1_012_772_804, "COP": 3_421_164_343
        ]
        return YapFXSnapshot(
            ratesAsOf: "2026-12-22",
            rates: millionthsPerUSD.compactMapValues { try? YapExchangeRate(billionthsPerUSD: $0 * 1_000) }
        )
    }()

    public static func convert(
        amountMinor: Int64, from: String, to: String, using snapshot: YapFXSnapshot = bundledRates
    ) throws -> Int64 {
        try snapshot.convert(amountMinor: amountMinor, from: from, to: to)
    }

    // MARK: Spoken Names

    /// What a spoken or written currency name stands for.
    public struct SpokenCurrency: Equatable, Sendable {
        /// The one to use.
        public var code: String
        /// More than one currency goes by this name and nothing settled which: "pesos" with
        /// no trip to go by, or "dollars" on a trip in Canada. Worth a glance to confirm.
        public var isUncertain: Bool
    }

    /// The currency someone means by `alias`, such as "quid", "€", "Canadian dollars" or
    /// "thb".
    ///
    /// - Parameter preferred: the trip's own currency. "Dollars" on a trip counted in
    ///   Canadian dollars are Canadian.
    public static func resolve(spoken alias: String, preferring preferred: String? = nil) -> SpokenCurrency? {
        let key = alias.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !key.isEmpty else { return nil }
        if let shared = sharedNames[key] {
            let home = preferred.flatMap { currency($0)?.code }
            if let home, shared.codes.contains(home) {
                return SpokenCurrency(code: home, isUncertain: home != shared.codes[0])
            }
            return SpokenCurrency(code: shared.codes[0], isUncertain: !shared.hasClearDefault)
        }
        if let code = ownNames[key] { return SpokenCurrency(code: code, isUncertain: false) }
        if let currency = byCode[key.uppercased()] { return SpokenCurrency(code: currency.code, isUncertain: false) }
        return nil
    }

    /// Names more than one currency goes by, the usual one first.
    private static let sharedNames: [String: (codes: [String], hasClearDefault: Bool)] = {
        var names: [String: (codes: [String], hasClearDefault: Bool)] = [:]
        for name in ["$", "dollar", "dollars", "buck", "bucks"] {
            names[name] = (["USD", "CAD", "AUD", "NZD", "SGD", "HKD", "TWD"], true)
        }
        for name in ["£", "pound", "pounds"] { names[name] = (["GBP", "EGP"], true) }
        names["¥"] = (["JPY", "CNY"], true)
        for name in ["peso", "pesos"] { names[name] = (["MXN", "PHP", "CLP", "COP"], false) }
        for name in ["dinar", "dinars"] { names[name] = (["KWD", "BHD", "JOD", "TND"], false) }
        for name in ["dirham", "dirhams"] { names[name] = (["AED", "MAD"], false) }
        for name in ["riyal", "riyals", "rial", "rials"] { names[name] = (["SAR", "OMR"], false) }
        for name in ["kr", "krona", "kronor", "krone", "kroner", "crown", "crowns"] {
            names[name] = (["SEK", "NOK", "DKK", "ISK", "CZK"], false)
        }
        return names
    }()

    private static let ownNames: [String: String] = [
        "us$": "USD", "us dollar": "USD", "us dollars": "USD", "u.s. dollars": "USD",
        "american dollar": "USD", "american dollars": "USD",
        "€": "EUR", "euro": "EUR", "euros": "EUR",
        "quid": "GBP", "sterling": "GBP", "pound sterling": "GBP", "pounds sterling": "GBP",
        "british pound": "GBP", "british pounds": "GBP",
        "yen": "JPY", "jp¥": "JPY", "japanese yen": "JPY",
        "₩": "KRW", "won": "KRW", "korean won": "KRW",
        "ca$": "CAD", "c$": "CAD", "canadian": "CAD", "canadian dollar": "CAD", "canadian dollars": "CAD",
        "loonie": "CAD", "loonies": "CAD",
        "a$": "AUD", "au$": "AUD", "australian dollar": "AUD", "australian dollars": "AUD",
        "aussie dollar": "AUD", "aussie dollars": "AUD",
        "nz$": "NZD", "new zealand dollar": "NZD", "new zealand dollars": "NZD", "kiwi dollars": "NZD",
        "franc": "CHF", "francs": "CHF", "swiss franc": "CHF", "swiss francs": "CHF",
        "₹": "INR", "rupee": "INR", "rupees": "INR", "indian rupees": "INR", "rs": "INR",
        "mx$": "MXN", "mexican peso": "MXN", "mexican pesos": "MXN",
        "฿": "THB", "baht": "THB", "bahts": "THB", "thai baht": "THB",
        "s$": "SGD", "sg$": "SGD", "singapore dollar": "SGD", "singapore dollars": "SGD", "sing dollars": "SGD",
        "hk$": "HKD", "hong kong dollar": "HKD", "hong kong dollars": "HKD",
        "nt$": "TWD", "taiwan dollars": "TWD", "taiwanese dollars": "TWD",
        "cn¥": "CNY", "yuan": "CNY", "rmb": "CNY", "renminbi": "CNY", "chinese yuan": "CNY",
        "swedish krona": "SEK", "swedish kronor": "SEK", "norwegian krone": "NOK", "norwegian kroner": "NOK",
        "danish krone": "DKK", "danish kroner": "DKK", "icelandic krona": "ISK", "icelandic kronur": "ISK",
        "zloty": "PLN", "zlotys": "PLN", "złoty": "PLN", "zł": "PLN",
        "koruna": "CZK", "korunas": "CZK", "czech crowns": "CZK",
        "forint": "HUF", "forints": "HUF", "₺": "TRY", "lira": "TRY", "liras": "TRY", "turkish lira": "TRY",
        "rand": "ZAR", "rands": "ZAR", "r$": "BRL", "reais": "BRL", "brazilian reais": "BRL",
        "₪": "ILS", "shekel": "ILS", "shekels": "ILS",
        "egyptian pounds": "EGP", "moroccan dirhams": "MAD", "emirati dirhams": "AED", "uae dirhams": "AED",
        "saudi riyals": "SAR", "omani rials": "OMR",
        "kuwaiti dinar": "KWD", "kuwaiti dinars": "KWD", "bahraini dinar": "BHD", "bahraini dinars": "BHD",
        "jordanian dinars": "JOD", "tunisian dinars": "TND",
        "rupiah": "IDR", "₫": "VND", "dong": "VND", "vietnamese dong": "VND",
        "₱": "PHP", "philippine pesos": "PHP", "filipino pesos": "PHP", "ringgit": "MYR", "rm": "MYR",
        "chilean pesos": "CLP", "colombian pesos": "COP"
    ]
}
