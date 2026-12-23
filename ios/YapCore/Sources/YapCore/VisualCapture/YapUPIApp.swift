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
    /// `am`. `nil` when the code leaves it open, as `0` does.
    public let amount: Decimal?
    /// `cu`.
    public let currency: String
    /// `tn`, fit to be shown.
    public let note: String?
    /// All that was after the `?`, in its order and as it was written: `tr`, `mc`, `sign` and the
    /// rest matter to the payment app. Only what may not be in a link at all, such as a bare
    /// space, is escaped.
    let query: String

    /// `nil` for everything that is not a UPI payment or mandate to somebody. A code that says
    /// twice whom to pay, or how much, is refused as well: Yap could show one of them and the
    /// payment app take the other.
    public init?(_ scanned: String) {
        let text = scanned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("upi:"),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              let mark = text.firstIndex(of: "?") else { return nil }
        var verb = text[..<mark].dropFirst(4).lowercased()[...]
        if verb.hasPrefix("//") { verb = verb.dropFirst(2) }
        if verb.hasSuffix("/") { verb = verb.dropLast() }
        guard let kind = Kind(rawValue: String(verb)) else { return nil }

        let rawQuery = text[text.index(after: mark)...]
        var values: [String: String] = [:]
        for item in rawQuery.split(separator: "&") {
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = String(parts[0]).removingPercentEncoding?.lowercased() else { continue }
            guard Self.readNames.contains(name) else { continue }
            guard values[name] == nil else { return nil }
            values[name] = parts.count == 2 ? String(parts[1]) : ""
        }
        guard let address = values["pa"]?.removingPercentEncoding, Self.isAddress(address) else { return nil }

        self.kind = kind
        payeeAddress = address
        payeeName = Self.shown(values["pn"], limit: 40)
        amount = values["am"]?.removingPercentEncoding.flatMap(Self.amount)
        let code = values["cu"]?.removingPercentEncoding?.uppercased() ?? ""
        currency = code.range(of: "^[A-Z]{3}$", options: .regularExpression) == nil ? "INR" : code
        note = Self.shown(values["tn"], limit: 80)
        query = Self.escaped(rawQuery)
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

    /// `name@bank`: one `@`, with letters, digits, dots, dashes and underscores round it.
    private static func isAddress(_ text: String) -> Bool {
        text.count <= 255 && text.range(of: "^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+$", options: .regularExpression) != nil
    }

    /// Plain digits with at most two decimals, and more than nothing.
    private static func amount(_ text: String) -> Decimal? {
        guard text.range(of: "^[0-9]{1,10}(\\.[0-9]{1,2})?$", options: .regularExpression) != nil,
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

    private static func escaped(_ query: Substring) -> String {
        let bytes = Array(query.utf8)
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
