import Foundation

// What a QR code is, and what may be done with it. Anybody can print one and stick it over
// another, so nothing in a code is trusted: only a short list of links is ever opened, each
// checked and put together again here, and everything else is text to be copied.
//
// Nothing of a code is logged or kept, but for its `Kind`.

public enum YapQRCodeAction: Equatable, Sendable {
    case upi(YapUPIPayload)
    /// `http` and `https` only. `hostLabel` is where it really leads.
    case webLink(URL, hostLabel: String, knownAppName: String?)
    /// Its password is not in here: `wifiPassword(in:)`, once the user asks for it.
    case wifi(ssid: String, security: String, hasPassword: Bool)
    case contactAction(kind: Contact, url: URL, displayValue: String)
    /// Copied, and never opened.
    case plainText(String)

    public enum Contact: String, Equatable, Sendable {
        case email
        case phone
        case sms
        case facetime
    }

    /// All that a log may say about a code.
    public enum Kind: String, Equatable, Sendable {
        case upi
        case web
        case wifi
        case contact
        case text
    }

    public var kind: Kind {
        switch self {
        case .upi: return .upi
        case .webLink: return .web
        case .wifi: return .wifi
        case .contactAction: return .contact
        case .plainText: return .text
        }
    }

    // MARK: - Telling Them Apart

    public init(scanned: String) {
        let text = scanned.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = text.prefix { $0 != ":" }.lowercased()
        let found: YapQRCodeAction?
        switch scheme {
        case "upi": found = YapUPIPayload(text).map(YapQRCodeAction.upi)
        case "http", "https": found = Self.web(text)
        case "wifi": found = Self.wifi(text)
        case "mailto", "tel", "sms", "smsto", "facetime", "facetime-audio":
            found = Self.contact(scheme, String(text.dropFirst(scheme.count + 1)))
        default: found = nil
        }
        self = found ?? .plainText(scanned)
    }

    // MARK: Web

    private static func web(_ text: String) -> YapQRCodeAction? {
        // A space, a backslash or an invisible mark makes a link that reads as one site and is
        // another. So does a name before the host: `https://bank.com@example.com`.
        guard !text.contains("\\"), !text.unicodeScalars.contains(where: { isInvisible($0) || $0.properties.isWhitespace }),
              var parts = URLComponents(string: text), parts.user == nil, parts.password == nil,
              let host = parts.encodedHost?.lowercased(),
              host.range(of: "^([a-z0-9_-]+\\.)*[a-z0-9_-]+\\.?$|^\\[[0-9a-f:.]+\\]$", options: .regularExpression) != nil
        else { return nil }
        // The name of the site in capitals is common in codes: they are smaller that way.
        parts.scheme = parts.scheme?.lowercased()
        parts.encodedHost = host
        guard let url = parts.url else { return nil }
        // A name in another alphabet is shown in its `xn--` form: it can look just like a known one.
        var label = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if let port = parts.port { label += ":\(port)" }
        return .webLink(url, hostLabel: label, knownAppName: knownSite(host: host, path: parts.path)?.name)
    }

    private struct Site {
        let name: String
        let symbol: String
        let hosts: [String]
    }

    /// Sites whose app usually opens the link. No link shorteners: those lead anywhere.
    private static let sites = [
        Site(name: "YouTube", symbol: "play.rectangle.fill", hosts: ["youtube.com", "youtu.be"]),
        Site(name: "Instagram", symbol: "camera", hosts: ["instagram.com"]),
        Site(name: "Spotify", symbol: "music.note", hosts: ["spotify.com"]),
        Site(name: "X", symbol: "bubble.left", hosts: ["x.com", "twitter.com"]),
        Site(name: "WhatsApp", symbol: "message", hosts: ["whatsapp.com", "wa.me"]),
        Site(name: "Apple Maps", symbol: "map", hosts: ["maps.apple.com"]),
        Site(name: "Google Maps", symbol: "map", hosts: ["maps.google.com", "maps.app.goo.gl"]),
        Site(name: "GitHub", symbol: "chevron.left.forwardslash.chevron.right", hosts: ["github.com"]),
        Site(name: "LinkedIn", symbol: "person.2", hosts: ["linkedin.com"]),
        Site(name: "Notion", symbol: "doc.text", hosts: ["notion.so", "notion.com"]),
        Site(name: "Linear", symbol: "checklist", hosts: ["linear.app"]),
        Site(name: "Figma", symbol: "paintbrush.pointed", hosts: ["figma.com"]),
        Site(name: "Slack", symbol: "number", hosts: ["slack.com"]),
        Site(name: "Zoom", symbol: "video", hosts: ["zoom.us", "zoom.com"]),
        Site(name: "TestFlight", symbol: "airplane", hosts: ["testflight.apple.com"]),
        Site(name: "App Store", symbol: "app.badge", hosts: ["apps.apple.com"])
    ]

    private static func knownSite(host: String, path: String) -> Site? {
        if ["google.com", "www.google.com", "google.co.in", "www.google.co.in"].contains(host),
           path == "/maps" || path.hasPrefix("/maps/") {
            return sites.first { $0.name == "Google Maps" }
        }
        // The site itself or a part of it, and not `notyoutube.com` or `youtube.com.example.org`.
        return sites.first { $0.hosts.contains { host == $0 || host.hasSuffix(".\($0)") } }
    }

    // MARK: Wi-Fi

    private static func wifi(_ text: String) -> YapQRCodeAction? {
        guard let fields = wifiFields(text), let name = fields["S"].map({ oneLine($0, limit: 40) }), !name.isEmpty else { return nil }
        let hasPassword = !(fields["P"] ?? "").isEmpty
        let type = (fields["T"] ?? "").uppercased()
        let security: String
        switch type {
        case "", "NOPASS": security = hasPassword ? "Password" : "Open"
        case "WPA", "WPA2", "WPA3", "WEP", "SAE", "WPA2-EAP": security = type == "SAE" ? "WPA3" : type
        // Not shown as it is: whatever is in a code that is put together wrongly.
        default: security = "Secured"
        }
        return .wifi(ssid: name, security: security, hasPassword: hasPassword)
    }

    /// The password of a Wi-Fi code, for the clipboard. For nothing that is shown.
    public static func wifiPassword(in scanned: String) -> String? {
        let password = wifiFields(scanned.trimmingCharacters(in: .whitespacesAndNewlines))?["P"] ?? ""
        return password.isEmpty ? nil : password
    }

    /// `WIFI:T:WPA;S:Cafe;P:secret;;`, where a backslash keeps the mark after it. `nil` when it is
    /// no such code, or has a field twice.
    private static func wifiFields(_ text: String) -> [String: String]? {
        guard text.lowercased().hasPrefix("wifi:") else { return nil }
        var fields: [String: String] = [:]
        var key: String?
        var part = ""
        var isEscaped = false
        for character in text.dropFirst(5) {
            if isEscaped {
                part.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character == ":", key == nil {
                key = part.uppercased()
                part = ""
            } else if character == ";" {
                if let name = key {
                    guard fields[name] == nil else { return nil }
                    fields[name] = part
                }
                key = nil
                part = ""
            } else {
                part.append(character)
            }
        }
        // The last field of a code that leaves its `;` out.
        if let name = key {
            guard fields[name] == nil else { return nil }
            fields[name] = part
        }
        return fields.mapValues { value in
            value.count > 2 && value.hasPrefix("\"") && value.hasSuffix("\"") ? String(value.dropFirst().dropLast()) : value
        }
    }

    // MARK: Contacts

    /// Each link is made anew from the parts that were understood. What else is in it is left out.
    private static func contact(_ scheme: String, _ rest: String) -> YapQRCodeAction? {
        let target = rest.hasPrefix("//") ? String(rest.dropFirst(2)) : rest
        switch scheme {
        case "mailto":
            let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard let address = parts.first?.removingPercentEncoding, isEmail(address) else { return nil }
            var link = URLComponents()
            link.scheme = "mailto"
            link.path = address
            // No copies to people the user is not told about.
            let kept = URLComponents(string: "mailto:?\(parts.count > 1 ? parts[1] : "")")?.queryItems?.filter {
                ["subject", "body"].contains($0.name.lowercased())
            } ?? []
            if !kept.isEmpty { link.queryItems = kept }
            return link.url.map { .contactAction(kind: .email, url: $0, displayValue: address) }
        case "tel":
            guard let number = phoneNumber(target) else { return nil }
            return URL(string: "tel:\(number)").map { .contactAction(kind: .phone, url: $0, displayValue: number) }
        case "sms", "smsto":
            // `sms:+123?body=Hi`, and `SMSTO:+123:Hi`. The message is seen before it is sent.
            let split = target.firstIndex { "?&;:".contains($0) } ?? target.endIndex
            guard let number = phoneNumber(String(target[..<split])) else { return nil }
            var body: String?
            if split < target.endIndex {
                let tail = String(target[target.index(after: split)...])
                body = target[split] == ":" ? tail
                    : tail.split(separator: "&").first { $0.lowercased().hasPrefix("body=") }
                        .map { String($0.dropFirst(5)).removingPercentEncoding ?? "" }
            }
            var link = "sms:\(number)"
            if let body, !body.isEmpty,
               let escaped = body.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                link += "&body=\(escaped)"
            }
            return URL(string: link).map { .contactAction(kind: .sms, url: $0, displayValue: number) }
        default:
            guard let plain = target.removingPercentEncoding,
                  let person = isEmail(plain) ? plain : phoneNumber(plain) else { return nil }
            return URL(string: "\(scheme)://\(person)").map { .contactAction(kind: .facetime, url: $0, displayValue: person) }
        }
    }

    private static func isEmail(_ text: String) -> Bool {
        text.count <= 254 && text.range(
            of: "^[A-Za-z0-9._+-]+@([A-Za-z0-9-]+\\.)+[A-Za-z]{2,}$", options: .regularExpression
        ) != nil
    }

    /// Digits with an optional `+`. No `*`, `#` or pauses: those are commands to the network.
    private static func phoneNumber(_ text: String) -> String? {
        guard let plain = text.removingPercentEncoding,
              plain.range(of: "^\\+?[0-9 ().-]+$", options: .regularExpression) != nil else { return nil }
        let number = plain.filter { "+0123456789".contains($0) }
        return (3...16).contains(number.count) ? number : nil
    }

    // MARK: - What Is Shown

    /// `Pay Cafe Coffee · ₹180`, `YouTube`, `example.com`, `Cafe Wi-Fi`.
    public var title: String { [name, amountLabel].compactMap { $0 }.joined(separator: " · ") }

    /// How much a payment is. On its own, so that a long name is cut short and the amount never is.
    public var amountLabel: String? {
        if case .upi(let payload) = self { return payload.amountLabel }
        return nil
    }

    /// The title without the amount.
    public var name: String {
        switch self {
        case .upi(let payload): return "\(payload.kind == .pay ? "Pay" : "AutoPay for") \(payload.payeeLabel)"
        case .webLink(_, let host, let name): return name ?? host
        case .wifi(let ssid, _, _): return ssid
        case .contactAction(_, _, let value): return value
        case .plainText(let text): return Self.secretName(text) ?? Self.oneLine(text, limit: 80)
        }
    }

    /// The line under it: what a tap does. `app` is where a UPI code would go.
    public func subtitle(upiApp app: YapUPIApp?) -> String {
        switch self {
        case .upi: return app.map { $0 == .systemUPI ? "Open in your UPI app" : "Open in \($0.name)" } ?? "Open in your UPI app"
        case .webLink(_, let host, let name): return name == nil ? "Open link" : host
        case .wifi(_, let security, let hasPassword):
            return "Wi-Fi · \(security) · " + (hasPassword ? "Copy password" : "Copy name")
        case .contactAction(let kind, _, _):
            switch kind {
            case .email: return "Write an email"
            case .phone: return "Call"
            case .sms: return "Write a message"
            case .facetime: return "FaceTime"
            }
        case .plainText: return "Copy text"
        }
    }

    public var symbolName: String {
        switch self {
        case .upi: return "indianrupeesign.circle.fill"
        case .webLink(_, _, let name): return Self.sites.first { $0.name == name }?.symbol ?? "safari"
        case .wifi: return "wifi"
        case .contactAction(let kind, _, _):
            switch kind {
            case .email: return "envelope"
            case .phone: return "phone"
            case .sms: return "message"
            case .facetime: return "video"
            }
        case .plainText: return "text.alignleft"
        }
    }

    /// A tap opens something, and does not copy.
    public var opensSomething: Bool {
        switch self {
        case .upi, .webLink, .contactAction: return true
        case .wifi, .plainText: return false
        }
    }

    /// The code holds a password or a key. It is not shown word for word, nor left for the keyboard.
    public static func holdsSecret(_ scanned: String) -> Bool { secretName(scanned) != nil }

    private static func secretName(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("wifi:") { return "Wi-Fi code" }
        return ["otpauth:", "otpauth-migration:", "fido:"].contains { text.hasPrefix($0) } ? "Sign-in code" : nil
    }

    /// `text` in one line, without the marks that are not seen, or that turn the rest around.
    static func oneLine(_ text: String, limit: Int) -> String {
        var visible = String.UnicodeScalarView()
        for scalar in text.unicodeScalars
        // Joiners are part of how names are written in Hindi and other Indian languages.
        where !isInvisible(scalar) || scalar.properties.isWhitespace || scalar == "\u{200C}" || scalar == "\u{200D}" {
            visible.append(scalar.properties.isWhitespace ? " " : scalar)
        }
        let line = String(visible).split(separator: " ").joined(separator: " ")
        return line.count <= limit ? line : line.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func isInvisible(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: return true
        default: return false
        }
    }

    // MARK: - Opening It

    /// One link to ask iOS to open.
    public struct Opening: Equatable, Sendable {
        public let url: URL
        /// Only in an app that has the site as its own, and not in a browser.
        public let universalLinksOnly: Bool
    }

    /// The links to try, one after the other, until iOS opens one. Empty for what is only copied.
    public func openings(preferredUPIApp: YapUPIApp, canOpen: (URL) -> Bool) -> [Opening] {
        switch self {
        case .upi(let payload):
            // One only. iOS may ask first, and No must not lead to the next payment app.
            return YapUPIApp.targetURL(for: payload, preferredApp: preferredUPIApp, canOpen: canOpen)
                .map { [Opening(url: $0.url, universalLinksOnly: false)] } ?? []
        case .webLink(let url, _, _):
            return [Opening(url: url, universalLinksOnly: true), Opening(url: url, universalLinksOnly: false)]
        case .contactAction(_, let url, _):
            return [Opening(url: url, universalLinksOnly: false)]
        case .wifi, .plainText:
            return []
        }
    }
}
