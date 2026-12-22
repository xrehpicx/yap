import Foundation

// Cards made from a photo of something useful for a while: a Wi-Fi placard, a receipt, a
// menu. They stay in Yap's own vault, never go to Photos, and go away by themselves.
//
// Their descriptions, debug output and mirrors say what kind of card it is and nothing
// else, so a password or a total cannot end up in a log by way of "\(card)" or `dump`.

/// Prints as its kind alone.
public protocol YapUnloggable: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension YapUnloggable {
    public var description: String { "\(Self.self)(private)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

// MARK: - Wi-Fi

public struct YapWiFiCard: Codable, Equatable, Sendable, YapUnloggable {
    /// `nil` when the placard only gives the password.
    public var ssid: String?
    /// `nil` for an open network.
    public var password: String?

    public init(ssid: String?, password: String?) {
        self.ssid = ssid
        self.password = password
    }
}

// MARK: - Receipt

/// Amounts are in hundredths of the currency, whichever it is, so nothing is lost to
/// rounding: $12.50 is 1250, ¥1,200 is 120000.
public struct YapReceiptCard: Codable, Equatable, Sendable, YapUnloggable {
    public struct LineItem: Codable, Equatable, Sendable, YapUnloggable {
        public var name: String
        public var quantity: Int
        /// For the whole line, as printed. Negative for a discount.
        public var amount: Int

        public init(name: String, quantity: Int = 1, amount: Int) {
            self.name = name
            self.quantity = quantity
            self.amount = amount
        }
    }

    public static let maxWays = 100

    public var merchant: String?
    public var items: [LineItem]
    public var subtotal: Int?
    public var tax: Int?
    public var tip: Int?
    /// `nil` when it could not be read. It is not worked out from the rest.
    public var total: Int?
    /// "$", "€". `nil` when none was printed.
    public var currencySymbol: String?

    public init(
        merchant: String? = nil,
        items: [LineItem] = [],
        subtotal: Int? = nil,
        tax: Int? = nil,
        tip: Int? = nil,
        total: Int? = nil,
        currencySymbol: String? = nil
    ) {
        self.merchant = merchant
        self.items = items
        self.subtotal = subtotal
        self.tax = tax
        self.tip = tip
        self.total = total
        self.currencySymbol = currencySymbol
    }

    /// What each of `ways` people pays. The shares add up to the total exactly: what does
    /// not divide goes to the first ones, a cent (or a yen) each. Empty without a total, or
    /// for a number of people that makes no sense.
    public func splitTotal(ways: Int) -> [Int] {
        guard let total, total >= 0, (1...Self.maxWays).contains(ways) else { return [] }
        // "¥" is also the yuan, which does have cents: they are used when they were printed.
        let coin = YapCardAmount.hasCents(currencySymbol) || total % 100 != 0 ? 1 : 100
        let coins = total / coin
        return (0..<ways).map { (coins / ways + ($0 < coins % ways ? 1 : 0)) * coin }
    }
}

// MARK: - Menu

public struct YapMenuCard: Codable, Equatable, Sendable, YapUnloggable {
    public struct Dish: Codable, Equatable, Sendable {
        public var name: String
        /// In hundredths, like a receipt's.
        public var price: Int

        public init(name: String, price: Int) {
            self.name = name
            self.price = price
        }
    }

    public static let heardTermLimit = 40

    public var dishes: [Dish]
    public var currencySymbol: String?

    public init(dishes: [Dish], currencySymbol: String? = nil) {
        self.dishes = dishes
        self.currencySymbol = currencySymbol
    }

    /// The dish names as terms for Yap to listen for while ordering, each once.
    public var heardTerms: [String] {
        var seen = Set<String>()
        let terms = dishes.map(\.name).filter {
            YapLivingMemoryText.fits($0, bytes: YapLivingMemoryText.nameByteLimit)
                && $0.filter(\.isLetter).count >= 3 && $0.split(separator: " ").count <= 6
                && seen.insert(YapLivingMemoryText.key($0)).inserted
        }
        return Array(terms.prefix(Self.heardTermLimit))
    }
}

// MARK: - Card

public struct YapSmartUtilityCard: Identifiable, Codable, Equatable, Sendable, YapUnloggable {
    public enum Content: Codable, Equatable, Sendable, YapUnloggable {
        case wifi(YapWiFiCard)
        case receipt(YapReceiptCard)
        case menu(YapMenuCard)
    }

    public static let defaultLifetime: TimeInterval = 30 * 24 * 3600

    public let id: UUID
    public let createdAt: Date
    /// `nil` for a card the user keeps.
    public var expiresAt: Date?
    public var content: Content

    /// Always `false`, and not something a stored card can claim otherwise: these stay in
    /// Yap's own vault.
    public var savedToPhotos: Bool { false }

    /// - Parameter lifetime: how long it is kept. `nil` to keep it until it is deleted.
    public init(
        id: UUID = UUID(),
        content: Content,
        createdAt: Date = Date(),
        lifetime: TimeInterval? = defaultLifetime
    ) {
        self.id = id
        self.content = content
        self.createdAt = createdAt
        expiresAt = lifetime.map { createdAt.addingTimeInterval($0) }
    }

    public func isExpired(now: Date) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    /// What a screen may show and copy. With Privacy Lock on that is the kind of card, and
    /// there is nothing to copy.
    public func presented(privacyLockEnabled: Bool) -> YapUtilityCardPresentation {
        typealias Row = YapUtilityCardPresentation.Row
        let mask = YapUtilityCardPresentation.mask

        switch content {
        case .wifi(let wifi):
            if privacyLockEnabled {
                return .init(title: "Wi-Fi", rows: [Row("Network", mask), Row("Password", mask)], copyText: nil)
            }
            return .init(
                title: "Wi-Fi",
                rows: [wifi.ssid.map { Row("Network", $0) }, Row("Password", wifi.password ?? "None")].compactMap { $0 },
                copyText: wifi.password ?? wifi.ssid
            )
        case .receipt(let receipt):
            if privacyLockEnabled { return .init(title: "Receipt", rows: [Row("Total", mask)], copyText: nil) }
            let amount = { (value: Int) in YapCardAmount.text(value, symbol: receipt.currencySymbol) }
            let rows = receipt.items.map { Row($0.quantity > 1 ? "\($0.quantity) × \($0.name)" : $0.name, amount($0.amount)) }
                + [("Subtotal", receipt.subtotal), ("Tax", receipt.tax), ("Tip", receipt.tip), ("Total", receipt.total)]
                .compactMap { label, value in value.map { Row(label, amount($0)) } }
            return .init(title: receipt.merchant ?? "Receipt", rows: rows, copyText: receipt.total.map(amount))
        case .menu(let menu):
            if privacyLockEnabled { return .init(title: "Menu", rows: [], copyText: nil) }
            return .init(
                title: "Menu",
                rows: menu.dishes.map { Row($0.name, YapCardAmount.text($0.price, symbol: menu.currencySymbol)) },
                copyText: menu.dishes.map(\.name).joined(separator: "\n")
            )
        }
    }
}

public struct YapUtilityCardPresentation: Equatable, Sendable, YapUnloggable {
    public struct Row: Equatable, Sendable, YapUnloggable {
        public var label: String
        public var value: String

        init(_ label: String, _ value: String) {
            self.label = label
            self.value = value
        }
    }

    /// The same length whatever it stands for.
    public static let mask = "••••••••"

    public var title: String
    public var rows: [Row]
    /// What one tap copies. `nil` when there is nothing to copy.
    public var copyText: String?
}

extension Array where Element == YapSmartUtilityCard {
    /// Takes out the cards whose time is up. Returns their ids, so that the photos they were
    /// made from can be deleted along with them.
    @discardableResult
    public mutating func purgeExpired(now: Date) -> [UUID] {
        let expired = filter { $0.isExpired(now: now) }.map(\.id)
        removeAll { $0.isExpired(now: now) }
        return expired
    }
}

// MARK: - Amounts

enum YapCardAmount {
    /// Yen and won have nothing smaller than one.
    static func hasCents(_ symbol: String?) -> Bool {
        symbol != "¥" && symbol != "₩"
    }

    static func text(_ hundredths: Int, symbol: String?) -> String {
        let value = hundredths.magnitude
        let cents = value % 100
        let number = hasCents(symbol) || cents != 0
            ? "\(value / 100).\(cents < 10 ? "0" : "")\(cents)"
            : "\(value / 100)"
        return (hundredths < 0 ? "-" : "") + (symbol ?? "") + number
    }
}
