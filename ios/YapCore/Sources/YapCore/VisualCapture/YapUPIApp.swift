import Foundation

// UPI, India's instant payments: what a payment QR code asks for, and which app on this iPhone
// is to be handed it. Yap never pays anybody. It opens a payment app with the code's own
// contents, and the app shows who is paid, and asks for the PIN.
//
// Nothing read here is logged or kept.

// MARK: - Apps

/// The payment apps Yap can hand a UPI code to, in the order they are tried.
public enum YapUPIApp: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Whichever of the others is installed, the first in order.
    case automatic
    case googlePay
    case phonePe
    case paytm
    case cred
    case bhim
    case amazonPay
    /// The app iOS itself opens for `upi://`.
    case systemUPI

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: return "Automatic (First Installed)"
        case .systemUPI: return "System Default (upi://)"
        default: return name
        }
    }

    /// As it is said in a sentence: `Open in Google Pay`.
    public var name: String {
        switch self {
        case .automatic: return "Automatic"
        case .googlePay: return "Google Pay"
        case .phonePe: return "PhonePe"
        case .paytm: return "Paytm"
        case .cred: return "CRED"
        case .bhim: return "BHIM"
        case .amazonPay: return "Amazon Pay"
        case .systemUPI: return "System Default"
        }
    }

    /// For the badge on the camera's pill.
    public var badge: String {
        switch self {
        case .googlePay: return "GPay"
        case .automatic, .systemUPI: return "UPI"
        default: return name
        }
    }

    /// The real apps and then `upi://`, in the order Automatic tries them.
    public static let priority: [YapUPIApp] = [
        .googlePay, .phonePe, .paytm, .cred, .bhim, .amazonPay, .systemUPI
    ]

    /// Everything up to the query of a payment, the one to use first first. Google Pay has had two
    /// schemes.
    private var payPrefixes: [String] {
        switch self {
        case .automatic: return []
        case .googlePay: return ["tez://upi/pay", "gpay://upi/pay"]
        case .phonePe: return ["phonepe://pay"]
        case .paytm: return ["paytmmp://pay"]
        case .cred: return ["credpay://upi/pay"]
        case .bhim: return ["bhim://upi/pay"]
        case .amazonPay: return ["amazonpay://upi/pay"]
        case .systemUPI: return ["upi://pay"]
        }
    }

    /// Every scheme that is asked about. iOS answers only for those in `LSApplicationQueriesSchemes`.
    public static let queriedSchemes: [String] = priority.flatMap(\.payPrefixes).compactMap { URL(string: $0)?.scheme }

    public func isInstalled(canOpen: (URL) -> Bool) -> Bool {
        installedPrefix(canOpen) != nil
    }

    /// Asked without anything of the code in the question.
    private func installedPrefix(_ canOpen: (URL) -> Bool) -> String? {
        payPrefixes.first { URL(string: $0).map(canOpen) ?? false }
    }

    /// `payload` as a link of this app's, with every item of the code as it was. `nil` for
    /// Automatic, and for a mandate anywhere but in `upi://`: the links above are for payments, and
    /// a mandate must never be passed on as one.
    public func url(for payload: YapUPIPayload) -> URL? {
        guard payload.kind == .pay else {
            return self == .systemUPI ? URL(string: "upi://mandate?\(payload.query)") : nil
        }
        return payPrefixes.first.flatMap { URL(string: "\($0)?\(payload.query)") }
    }

    private func installedURL(for payload: YapUPIPayload, canOpen: (URL) -> Bool) -> URL? {
        guard let prefix = installedPrefix(canOpen) else { return nil }
        guard payload.kind == .pay else { return url(for: payload) }
        return URL(string: "\(prefix)?\(payload.query)")
    }

    // MARK: Routing

    /// Where `payload` goes: to `preferredApp` when that is installed, or else to the first app that
    /// is. When none says it is, `upi://` is still tried: iOS may know better.
    public static func targetURL(
        for payload: YapUPIPayload, preferredApp: YapUPIApp, canOpen: (URL) -> Bool
    ) -> (url: URL, app: YapUPIApp)? {
        for app in [preferredApp] + priority {
            if let url = app.installedURL(for: payload, canOpen: canOpen) { return (url, app) }
        }
        return YapUPIApp.systemUPI.url(for: payload).map { ($0, .systemUPI) }
    }

    /// Every installed app `payload` can be handed to, in order.
    public static func installedAlternatives(
        for payload: YapUPIPayload, canOpen: (URL) -> Bool
    ) -> [(url: URL, app: YapUPIApp)] {
        priority.compactMap { app in app.installedURL(for: payload, canOpen: canOpen).map { ($0, app) } }
    }
}

// MARK: - The Code

/// A UPI QR code: `upi://pay?pa=cafe@okaxis&pn=Cafe%20Coffee&am=180&cu=INR`.
public struct YapUPIPayload: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case pay
        /// Permission for payments to come (AutoPay).
        case mandate
    }

    public let kind: Kind
    /// `pa`: the UPI ID that is paid.
    public let payeeAddress: String
    /// `pn`, fit to be shown. The code says so itself: only the payment app knows whose the ID is.
    public let payeeName: String?
    /// `am`. `nil` when the code leaves it open.
    public let amount: Decimal?
    /// `cu`.
    public let currency: String
    /// `tn`, fit to be shown.
    public let note: String?
    /// All that was after the `?`, in its order and as it was written: `tr`, `mc`, `sign` and the
    /// rest matter to the payment app. These are the very items that were checked, so what is
    /// passed on cannot say anything that was not read here.
    private let items: [Item]

    /// `items` as the end of a link.
    var query: String { items.map(\.text).joined(separator: "&") }

    /// `nil` for everything that is not a UPI payment or mandate to somebody. Refused as well, since
    /// Yap could show one thing and the payment app take another: a code that says twice whom to pay
    /// or how much, one with an amount or a currency that is none, and one with a mark in it that is
    /// not seen, at its very end too.
    public init?(_ scanned: String) {
        // Before anything is trimmed, or a line break at the end would be gone and not refused.
        guard !scanned.unicodeScalars.contains(where: YapQRCodeAction.isHiddenMark) else { return nil }
        // In bytes, as the payment app reads it. To Swift an `&` with an accent after it is one
        // character, and no `&`.
        let bytes = Array(scanned.trimmingCharacters(in: .whitespaces).utf8)
        guard let mark = bytes.firstIndex(of: UInt8(ascii: "?")) else { return nil }
        let start = String(decoding: bytes[..<mark], as: UTF8.self).lowercased()
        guard start.hasPrefix("upi://") else { return nil }
        var verb = start.dropFirst(6)
        if verb.hasSuffix("/") { verb = verb.dropLast() }
        guard let kind = Kind(rawValue: String(verb)) else { return nil }

        let items = bytes[(mark + 1)...].split(separator: UInt8(ascii: "&")).map(Item.init)
        var read: [String: (raw: String, plain: String)] = [:]
        for item in items {
            let raw = item.value ?? ""
            // Looked at before it is put in small letters: the Kelvin sign has a plain `k` for its small one.
            guard let rawKey = Self.plain(item.name), Self.isName(rawKey), let value = Self.plain(raw) else { return nil }
            let name = rawKey.lowercased()
            guard Self.readNames.contains(name) else { continue }
            guard read.updateValue((raw, value), forKey: name) == nil else { return nil }
        }
        guard let address = read["pa"]?.plain, Self.isAddress(address) else { return nil }
        var amount: Decimal?
        if let text = read["am"]?.plain {
            guard let value = Self.amount(text) else { return nil }
            amount = value
        }
        let currency = read["cu"]?.plain ?? "INR"
        guard currency.range(of: "^[A-Za-z]{3}\\z", options: .regularExpression) != nil else { return nil }

        self.kind = kind
        self.items = items
        payeeAddress = address
        payeeName = Self.shown(read["pn"]?.raw, limit: 40)
        self.amount = amount
        self.currency = currency.uppercased()
        note = Self.shown(read["tn"]?.raw, limit: 80)
    }

    /// One `name=value`, escaped where a link needs it and otherwise as it was written.
    private struct Item: Equatable, Sendable {
        let name: String
        /// After the first `=`. `nil` when there is none.
        let value: String?

        init(_ bytes: ArraySlice<UInt8>) {
            let parts = bytes.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            name = YapUPIPayload.escaped(parts[0])
            value = parts.count == 2 ? YapUPIPayload.escaped(parts[1]) : nil
        }

        var text: String { value.map { "\(name)=\($0)" } ?? name }
    }

    /// The items Yap reads. Each may be there once.
    private static let readNames: Set<String> = ["pa", "pn", "am", "cu", "tn"]

    /// The payee's name, or the UPI ID when the code has none.
    public var payeeLabel: String { payeeName ?? payeeAddress }

    /// `₹250`, `₹1,25,000.50`, `USD 12`.
    public var amountLabel: String? {
        guard let amount else { return nil }
        let isWhole = (amount as NSDecimalNumber).doubleValue.truncatingRemainder(dividingBy: 1) == 0
        let format = NumberFormatter()
        format.locale = Locale(identifier: "en_IN")
        format.numberStyle = .decimal
        format.minimumFractionDigits = isWhole ? 0 : 2
        format.maximumFractionDigits = 2
        guard let number = format.string(from: amount as NSDecimalNumber) else { return nil }
        return currency == "INR" ? "₹\(number)" : "\(currency) \(number)"
    }

    // MARK: Reading It

    /// What an escaped `text` says. `nil` when that is no text, or has a line break, a control or a
    /// mark in it that is not seen or turns the rest around.
    private static func plain(_ text: String) -> String? {
        guard let plain = text.removingPercentEncoding,
              !plain.unicodeScalars.contains(where: YapQRCodeAction.isHiddenMark) else { return nil }
        return plain
    }

    /// What an item may be called: `pa`, `tr`, `QRexpire`. No joiner, and no letter that looks like another.
    private static func isName(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z0-9._-]+\\z", options: .regularExpression) != nil
    }

    /// `name@bank`: one `@`, with letters, digits, dots, dashes and underscores round it.
    private static func isAddress(_ text: String) -> Bool {
        text.count <= 255 && text.range(of: "^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+\\z", options: .regularExpression) != nil
    }

    /// Plain digits with at most two decimals, and more than nothing.
    private static func amount(_ text: String) -> Decimal? {
        guard text.range(of: "^[0-9]{1,10}(\\.[0-9]{1,2})?\\z", options: .regularExpression) != nil,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), value > 0 else { return nil }
        return value
    }

    private static func shown(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        // Many codes are not escaped properly. A `+` is a space in most that have one.
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        let text = YapQRCodeAction.oneLine(spaced.removingPercentEncoding ?? spaced, limit: limit)
        return text.isEmpty ? nil : text
    }

    private static func escaped(_ slice: ArraySlice<UInt8>) -> String {
        let bytes = Array(slice)
        func isHex(_ index: Int) -> Bool {
            index < bytes.count && Character(UnicodeScalar(bytes[index])).isHexDigit && bytes[index] < 0x80
        }
        var result = ""
        for (index, byte) in bytes.enumerated() {
            let isEscape = byte == UInt8(ascii: "%") && isHex(index + 1) && isHex(index + 2)
            if isEscape || allowed.contains(byte) {
                result.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    /// What may stand in a link's query as it is (RFC 3986).
    private static let allowed = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?".utf8
    )
}
