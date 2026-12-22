import Foundation

/// Reads a Wi-Fi placard, a receipt or a menu out of the text found in a photo, or out of
/// what a QR code says. Rules only: the same text always gives the same cards.
///
/// Nothing in here logs, and nothing that calls it should log what goes in or comes out.
public enum YapSmartUtilityCardExtractor {
    /// The most that is looked at, whatever is handed over. No photo has this much on it.
    static let maxBytes = 64 * 1024
    static let maxLines = 1_000

    /// The cards in `text`, one line of the photo per line (`YapVisualOCRText.assemble`).
    ///
    /// Usually one or none. A café's receipt with the Wi-Fi password at the bottom gives two.
    /// - Parameter lifetime: how long they are kept. `nil` to keep them until deleted.
    public static func cards(
        from text: String,
        now: Date = Date(),
        lifetime: TimeInterval? = YapSmartUtilityCard.defaultLifetime
    ) -> [YapSmartUtilityCard] {
        var contents: [YapSmartUtilityCard.Content] = []
        let text = bounded(text)
        let lines = lines(text)
        let rows = rows(lines)
        // The code is read before the text is tidied: spaces in a password count.
        if let wifi = wifiCode(in: text) ?? wifiPlacard(in: lines) {
            contents.append(.wifi(wifi))
        }
        if let receipt = receipt(in: rows) {
            contents.append(.receipt(receipt))
        } else if let menu = menu(in: rows, isCalledMenu: lines.contains { menuWord.matches($0) }) {
            contents.append(.menu(menu))
        }
        return contents.map { YapSmartUtilityCard(content: $0, createdAt: now, lifetime: lifetime) }
    }

    /// The start of `text`, at most `maxBytes` and `maxLines` of it. Takes no longer for a
    /// text of many megabytes than for one just over the limit.
    static func bounded(_ text: String) -> String {
        let head = text.utf8.prefix(maxBytes + 1)
        var kept = text[...]
        if head.count > maxBytes {
            kept = String(decoding: head.prefix(maxBytes), as: UTF8.self)[...]
            // The line it was cut in goes too: half a password is worse than none.
            kept = kept.lastIndex(where: \.isNewline).map { kept[..<$0] } ?? ""
        }
        let lines = kept.split(maxSplits: maxLines, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count > maxLines else { return String(kept) }
        return String(kept[..<lines[maxLines - 1].endIndex])
    }

    private static func lines(_ bounded: String) -> [String] {
        guard let text = YapVisualOCRText.clean(bounded) else { return [] }
        var lines = text.components(separatedBy: "\n")
        // Cut off by `clean`, most likely in the middle of a line.
        if text.count >= YapVisualOCRText.maxCharacters { lines.removeLast() }
        // Nothing on a placard, a receipt or a menu is a paragraph. A character can be any
        // number of bytes, so those are counted as well.
        return lines.filter { $0.utf8.count <= 800 && $0.count <= 200 }
    }

    // MARK: - Wi-Fi QR code

    /// `WIFI:T:WPA;S:Cafe;P:beans\;123;;`, with the fields in any order.
    static func wifiCode(in text: String) -> YapWiFiCard? {
        guard let scheme = text.range(of: "WIFI:", options: .caseInsensitive) else { return nil }
        var fields: [String: String] = [:]
        var key: String?
        var value = ""
        var isEscaped = false

        for character in text[scheme.upperBound...] {
            if isEscaped {
                value.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character.isNewline {
                break
            } else if character == ":", key == nil {
                key = value.uppercased()
                value = ""
            } else if character == ";" {
                // An empty field is the end of the code.
                guard let name = key else { break }
                if fields[name] == nil { fields[name] = value }
                key = nil
                value = ""
            } else {
                value.append(character)
            }
        }
        // A field that does not end was cut off, and may be half a password.
        guard key == nil, let ssid = fields["S"].map(unquotedHex), !ssid.isEmpty else { return nil }
        let security = fields["T"]?.lowercased() ?? ""
        let password = security == "nopass" ? nil : fields["P"].map(unquotedHex).flatMap { $0.isEmpty ? nil : $0 }
        // A protected network without its password is not an open one.
        guard password != nil || security.isEmpty || security == "nopass" else { return nil }
        return YapWiFiCard(ssid: ssid, password: password)
    }

    /// A name that could be mistaken for hexadecimal is written in quotes, which are not
    /// part of it. Any other quotes are.
    private static func unquotedHex(_ value: String) -> String {
        guard value.count > 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        let inner = value.dropFirst().dropLast()
        return inner.allSatisfy(\.isHexDigit) ? String(inner) : value
    }

    // MARK: - Wi-Fi placard

    private static let networkLabel =
        #"(?:(?:wi-?\s?fi\s+)?(?:network(?:\s+name)?|ssid)|wi-?\s?fi(?:\s+name)?)"#
    private static let passwordLabel =
        #"(?:(?:wi-?\s?fi\s+|network\s+|wpa[23]?\s+|security\s+)?(?:password|passcode|passphrase|passwort|pass|pwd|pw|key)|wpa[23]?)"#

    private static let networkLine = Pattern("^\(networkLabel)\\s*(?:[:=]|\\s[-–—]\\s)\\s*(.*)$")
    private static let passwordLine = Pattern("^\(passwordLabel)\\s*(?:[:=]|\\s[-–—]\\s)\\s*(.*)$")
    private static let bareNetwork = Pattern("^\(networkLabel)$")
    private static let barePassword = Pattern("^\(passwordLabel)$")
    /// "SSID CafeGuest", "Password beans123": no colon, so only one word is believed.
    private static let looseNetwork = Pattern(#"^ssid\s+(\S+)$"#)
    private static let loosePassword = Pattern(#"^(?:wi-?\s?fi\s+)?password\s+(\S+)$"#)
    /// A second label further along the same row: "Network: Cafe Password: beans123".
    private static let innerLabel = Pattern("(?:[,;/|]\\s+|\\s[\\s,;/|]*)((?:\(networkLabel)|\(passwordLabel))\\s*[:=]\\s*\\S.*)$")
    private static let remark = Pattern(#"\s*\((?:all\s+)?(?:lower\s?-?case|upper\s?-?case|case[-\s]sensitive|no\s+spaces)[^)]*\)$"#)

    private static let notAValue: Set<String> = [
        "required", "protected", "needed", "below", "above", "only", "available", "reset", "personal", "enterprise", "psk",
    ]
    private static let noPassword: Set<String> = ["none", "no password", "open", "n/a", "not required", "not needed"]

    static func wifiPlacard(in given: [String]) -> YapWiFiCard? {
        var ssid: String?
        var password: String?
        var isOpen = false
        var isNamedNetwork = false

        var lines = given
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            // Passwords first: "Wi-Fi Password: x" also starts like a network's name.
            let isPassword: Bool
            var value: String
            if let found = passwordLine.first(in: line) ?? loosePassword.first(in: line) {
                (isPassword, value) = (true, found)
            } else if let found = networkLine.first(in: line) ?? looseNetwork.first(in: line) {
                (isPassword, value) = (false, found)
            } else if barePassword.matches(line) || bareNetwork.matches(line) {
                (isPassword, value) = (barePassword.matches(line), "")
            } else {
                continue
            }
            if let second = innerLabel.first(in: value) {
                value = String(value.dropLast(second.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ,;/|"))
                lines.insert(second, at: index)
            }
            if value.isEmpty {
                // The value is on the line below, unless that is a label too. "WPA2" and
                // "Wi-Fi" on their own are only a heading.
                let isHeading = Pattern.heading.matches(line)
                guard !isHeading, index < lines.count, !isLabelled(lines[index]) else { continue }
                value = lines[index]
                index += 1
            }
            value = unquoted(remark.removed(from: value))
            guard !value.isEmpty, !notAValue.contains(value.lowercased()) else { continue }

            if isPassword {
                if noPassword.contains(value.lowercased()) {
                    isOpen = true
                } else if password == nil {
                    password = value
                }
            } else if ssid == nil {
                ssid = value
                isNamedNetwork = Pattern.namedNetwork.matches(line)
            }
        }

        let mentionsWiFi = given.contains { Pattern.wifi.matches($0) }
        // A password alone could be to anything, and "Network: Visa" is on every receipt.
        if let password, ssid != nil || mentionsWiFi { return YapWiFiCard(ssid: ssid, password: password) }
        if let ssid, isOpen || (isNamedNetwork && mentionsWiFi) { return YapWiFiCard(ssid: ssid, password: nil) }
        return nil
    }

    private static func isLabelled(_ line: String) -> Bool {
        [networkLine, passwordLine, bareNetwork, barePassword, looseNetwork, loosePassword].contains { $0.matches(line) }
    }

    private static func unquoted(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 2, let first = trimmed.first, let last = trimmed.last,
              ["\"\"", "“”", "''", "‘’"].contains("\(first)\(last)") else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }

    // MARK: - Priced lines

    private struct PricedLine {
        var name: String
        var amount: Int
        var symbol: String?
    }

    private static let symbols = "[$€£¥₹₩]"
    /// The amount a line ends with. Without a currency it needs its two decimals, and must
    /// not be the end of a date, a time or a phone number.
    private static let endAmount: Pattern = {
        let grouped = #"\d{1,3}(?:[,.]\d{3}){1,2}"#
        let decimals = #"(?:"# + grouped + #"|\d{1,7})[.,]\d{2}"#
        let whole = "(?:\(grouped)|\\d{1,7})"
        let before = #"(?<!\d)(?<!\d[.,:/\-])"#
        let after = #"\s?(?:[A-Z*]{1,2})?$"#
        return Pattern(
            "(?:([-−]?\(symbols)\\s?[-−]?)(\(decimals)|\(whole))"
                + "|\(before)([-−]?)(\(decimals)|\(whole))\\s?(\(symbols))"
                + "|\(before)([-−]?)(\(decimals)))\(after)",
            isCaseSensitive: true
        )
    }()

    private static func priced(_ line: String) -> PricedLine? {
        guard let match = endAmount.groups(in: line) else { return nil }
        let groups = match.groups
        guard let digits = groups[2] ?? groups[4] ?? groups[7] else { return nil }
        let sign = (groups[1] ?? "") + (groups[3] ?? "") + (groups[6] ?? "")
        let name = line[..<match.range.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " .…·:=-–—_/|\t"))
        let isNegative = sign.contains("-") || sign.contains("−")
        return PricedLine(
            name: name,
            amount: hundredths(digits) * (isNegative ? -1 : 1),
            symbol: (sign + (groups[5] ?? "")).first { "$€£¥₹₩".contains($0) }.map(String.init)
        )
    }

    /// "1,234.50", "1.234,50" and "1234.50" are all 123450. "1,200" is 120000.
    private static func hundredths(_ digits: String) -> Int {
        let number = Int(digits.filter(\.isNumber)) ?? 0
        let tail = digits.reversed().prefix { $0.isNumber }.count
        return tail == 2 && tail < digits.count ? number : number * 100
    }

    private typealias Row = (text: String, priced: PricedLine?)

    /// The lines with an amount, and the name for one that stands on a line of its own.
    private static func rows(_ lines: [String]) -> [Row] {
        var rows: [Row] = []
        for given in lines {
            var line = given
            guard var found = priced(line) else {
                rows.append((line, nil))
                continue
            }
            if found.name.isEmpty, let previous = rows.last, previous.priced == nil {
                found.name = previous.text.trimmingCharacters(in: CharacterSet(charactersIn: " .…:"))
                line = previous.text + " " + line
                rows.removeLast()
            }
            rows.append((line, found))
        }
        return rows
    }

    // MARK: - Receipt

    private enum ReceiptLabel: CaseIterable {
        case subtotal, totalTax, tax, tip, total, balance, ignored

        private static let patterns: [ReceiptLabel: Pattern] = {
            let rate = #"(?:\s*[(@]?\s*\d+(?:[.,]\d+)?\s*%\s*\)?)?"#
            return [
                .subtotal: Pattern(#"^(?:sub[\s-]?total|net\s+total|zwischensumme)$"#),
                .totalTax: Pattern(#"^total\s+(?:sales\s+)?(?:tax(?:es)?|vat|gst)"# + rate + "$"),
                .tax: Pattern(
                    #"^(?:(?:sales|state|city|local|county|food)\s+)?(?:tax(?:es)?|vat|gst|hst|pst|qst|cgst|sgst|igst|iva|tva|mwst)"#
                        + rate + "$"
                ),
                .tip: Pattern(#"^(?:tip|gratuity|service(?:\s+charge)?)"# + rate + "$"),
                .total: Pattern(#"^(?:(?:grand|order|final|bill|check)\s+)?total(?:\s+(?:due|amount|to\s+pay|paid|incl.*))?$|^amount\s+due$|^summe$"#),
                .balance: Pattern(#"^balance(?:\s+due)?$"#),
                .ignored: Pattern(
                    #"^(?:total\b|cash|change|visa|master\s?card|amex|american\s+express|discover|credit|debit|card|"#
                        + #"tender(?:ed)?|paid|payment|auth|approval|you\s+saved|savings|suggested|"#
                        + #"table|order|check|tel|phone|invoice|server|guests?)\b|^\d+(?:[.,]\d+)?\s*%"#
                ),
            ]
        }()

        static func of(_ name: String) -> ReceiptLabel? {
            allCases.first { patterns[$0]?.matches(name) ?? false }
        }
    }

    private static let suggestion = Pattern(#"\bsuggest(?:ed|ions?)\b"#)
    private static let quantity = Pattern(#"^(\d{1,2})\s*(?:[x×]\s*|\s)(.*\p{L}.*)$"#)
    /// "Latte 2 @ 4.50", once the price of the whole line is off the end.
    private static let unitPrice = Pattern(#"^(.*\p{L}.*?)\s+(\d{1,2})\s*[@x×]\s*\S*\d$"#)
    private static let greeting = Pattern(#"^welcome\s+to\s+(?:the\s+)?(.+)$"#)
    private static let notAMerchant = Pattern(
        #"^(?:(?:customer\s+|sales\s+)?(?:receipt|copy)|tax\s+invoice|invoice|thank\s+you|welcome|order|date|time|table|server|check|guests?|tel|phone)\b"#
    )

    private static func receipt(in rows: [Row]) -> YapReceiptCard? {
        var card = YapReceiptCard()
        var taxes: [Int] = []
        var totalTax: Int?
        var balance: Int?
        var header: [String] = []
        var isPastItems = false

        for row in rows {
            // "Suggested tip": what follows is what could be paid, not what was.
            if suggestion.matches(row.text) { break }
            guard let priced = row.priced else {
                if card.items.isEmpty, !isPastItems { header.append(row.text) }
                continue
            }
            card.currencySymbol = card.currencySymbol ?? priced.symbol
            let label = ReceiptLabel.of(priced.name)
            switch label {
            case .subtotal: card.subtotal = priced.amount
            case .totalTax: totalTax = priced.amount
            case .tax: taxes.append(priced.amount)
            case .tip: card.tip = priced.amount
            // The last one: a tip can come between two totals.
            case .total: if priced.amount > 0 { card.total = priced.amount }
            case .balance: if priced.amount > 0 { balance = priced.amount }
            case .ignored: break
            case nil:
                guard !isPastItems, priced.name.contains(where: \.isLetter) else { break }
                let leading = quantity.groups(in: priced.name)?.groups
                let trailing = leading == nil ? unitPrice.groups(in: priced.name)?.groups : nil
                let count = (leading?[1] ?? trailing?[2]).flatMap { Int($0) } ?? 1
                guard let name = YapLivingMemoryText.line(leading?[2] ?? trailing?[1] ?? priced.name, limit: 80)
                else { break }
                card.items.append(.init(name: name, quantity: max(1, count), amount: priced.amount))
            }
            if let label, label != .ignored { isPastItems = true }
        }

        card.total = card.total ?? balance
        card.tax = totalTax ?? (taxes.isEmpty ? nil : taxes.reduce(0, +))
        card.merchant = merchant(in: header)

        let hasBreakdown = card.subtotal != nil || card.tax != nil || card.tip != nil
        let isReceipt = card.total != nil ? hasBreakdown || !card.items.isEmpty : card.subtotal != nil && card.tax != nil
        return isReceipt ? card : nil
    }

    private static func merchant(in header: [String]) -> String? {
        for line in header {
            let name = greeting.first(in: line) ?? line
            guard name.filter(\.isLetter).count >= 2, !notAMerchant.matches(name), !isLabelled(name) else { continue }
            return YapLivingMemoryText.line(name, limit: 60)
        }
        return nil
    }

    // MARK: - Menu

    private static let menuWord = Pattern(
        #"\b(?:menu|starters?|appetizers?|small\s+plates|mains|main\s+courses?|entr[eé]es?|desserts?|drinks|beverages|sides|"#
            + #"salads|soups|antipasti|primi|secondi|dolci|breakfast|brunch|lunch|dinner|specials)\b"#
    )
    /// "Cacio e Pepe 19". Only believed on what calls itself a menu and prints no price in
    /// any other way: on one that does, it is "Open until 10".
    private static let barePrice = Pattern(#"[\s.…·\-–—](\d{1,3})$"#)
    private static let dietaryMark = Pattern(#"\s*[(\[](?:v|vg|ve|gf|df|n|vegan|vegetarian|gluten[-\s]free)(?:\s*[,/]\s*(?:v|vg|ve|gf|df|n))*[)\]]\s*$"#)
    private static let description = Pattern(#"\s+[-–—|]\s+.*$"#)
    private static let numbering = Pattern(#"^\d{1,3}[.)]\s*"#)

    private static func menu(in rows: [Row], isCalledMenu: Bool) -> YapMenuCard? {
        var card = YapMenuCard(dishes: [])
        var seen = Set<String>()
        let hasBarePrices = isCalledMenu && !rows.contains { $0.priced != nil }

        for row in rows {
            var line: PricedLine
            if let found = row.priced {
                line = found
            } else if hasBarePrices, let match = barePrice.groups(in: row.text),
                      let price = match.groups[1].flatMap({ Int($0) }) {
                line = PricedLine(name: String(row.text[..<match.range.lowerBound]), amount: price * 100, symbol: nil)
            } else {
                continue
            }
            // "Latte 4.50 / 5.50": the first price is the one for the usual size.
            while let earlier = priced(line.name), !earlier.name.isEmpty { line = earlier }
            // With a total or a tax on it, it is a receipt that could not be read.
            if let label = ReceiptLabel.of(line.name) {
                if label == .ignored { continue }
                return nil
            }
            guard line.amount > 0, let name = dishName(line.name),
                  seen.insert(YapLivingMemoryText.key(name)).inserted else { continue }
            card.currencySymbol = card.currencySymbol ?? line.symbol
            card.dishes.append(.init(name: name, price: line.amount))
        }
        return card.dishes.count >= (isCalledMenu ? 2 : 3) ? card : nil
    }

    private static func dishName(_ raw: String) -> String? {
        var name = numbering.removed(from: raw)
        name = description.removed(from: name)
        name = dietaryMark.removed(from: name)
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " .…·:*•-–—_|,"))
        guard name.filter(\.isLetter).count >= 2, name.count <= 60, name.split(separator: " ").count <= 8 else { return nil }
        guard name == name.uppercased(), name != name.lowercased() else { return name }
        // Shouted on the menu, but not said that way. "BLT" has no vowel and stays.
        return name.split(separator: " ").map { word in
            word.contains { "AEIOUÀÁÂÄÈÉÊËÌÍÎÏÒÓÔÖÙÚÛÜ".contains($0) }
                ? word.prefix(1) + word.dropFirst().lowercased()
                : word
        }.joined(separator: " ")
    }

    // MARK: - Patterns

    private struct Pattern: @unchecked Sendable {
        static let wifi = Pattern(#"\b(?:wi-?\s?fi|ssid|wlan)\b"#)
        static let namedNetwork = Pattern(#"\b(?:network|ssid)\b"#)
        static let heading = Pattern(#"^(?:wpa[23]?|wi-?\s?fi)$"#)

        private let expression: NSRegularExpression

        /// Every pattern is a constant, so one that does not compile is a mistake in this file.
        init(_ pattern: String, isCaseSensitive: Bool = false) {
            expression = try! NSRegularExpression(pattern: pattern, options: isCaseSensitive ? [] : .caseInsensitive)
        }

        func matches(_ text: String) -> Bool {
            expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }

        func groups(in text: String) -> (range: Range<String.Index>, groups: [String?])? {
            guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range, in: text) else { return nil }
            return (range, (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } })
        }

        /// The first group.
        func first(in text: String) -> String? {
            groups(in: text)?.groups[1]
        }

        func removed(from text: String) -> String {
            expression.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
            )
        }
    }
}
