import Foundation

// Which lines of text must not leave the photo or the page they were found on: passwords,
// Wi-Fi keys, tokens, card numbers. Whiteboard text goes through this before it reaches a
// meeting, the keyboard or Spotlight.
//
// It errs towards leaving a line out. A lost line is still in the photo; a leaked password
// is in the keyboard.

/// Small text helpers the Ecosystem files share.
enum YapEcosystemText {
    /// Patterns are literals in this folder, so one that does not compile is a bug that the
    /// first test to touch it finds.
    static func regex(_ pattern: String, caseSensitive: Bool = false) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
    }

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func firstRange(of regex: NSRegularExpression, in text: String) -> Range<String.Index>? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { Range($0.range, in: text) }
    }

    static func strings(_ regex: NSRegularExpression, in text: String) -> [String] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    static func replace(_ regex: NSRegularExpression, in text: String, with replacement: String) -> String {
        regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement)
        )
    }

    /// One line, single spaces, without control characters or the invisible ones that turn
    /// text around.
    static func singleLine(_ text: String) -> String {
        var visible = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                visible.append(" ")
            case .format where scalar.value != 0x200C && scalar.value != 0x200D:
                // Joiners stay: they are part of how some scripts and emoji are written.
                continue
            default:
                visible.append(scalar)
            }
        }
        return String(visible).split(separator: " ").joined(separator: " ")
    }

    /// The lines of a text, blank ones included, reading no more than `maxBytes` and
    /// `maxLines` of it. A line the limit cuts through is left out whole: half a card number
    /// is not recognized as one.
    static func lines(of text: String, maxBytes: Int, maxLines: Int) -> [String] {
        let head = text.utf8.prefix(maxBytes + 1)
        let isCut = head.count > maxBytes
        // Windows and old Mac line ends too: "\r\n" is one, not one and a blank line.
        var lines = String(decoding: head.prefix(maxBytes), as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: .newlines)
        if isCut { lines.removeLast() }
        return Array(lines.prefix(maxLines))
    }

    /// At most `limit` characters, cut between words.
    static func shortened(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(max(1, limit - 1))
        let end = cut.lastIndex(of: " ") ?? cut.endIndex
        return String(cut[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: " ,;:·-–—")) + "…"
    }
}

public enum YapSensitiveText {
    /// What is looked at of one text. The rest is left out: nothing goes on unread.
    public static let maxBytes = 64 * 1024
    public static let maxLines = 1_000
    /// A longer line than this is not judged, and is left out.
    static let maxLineBytes = 4 * 1024
    /// So is one with more ASCII characters than this and no space between them: a key, a
    /// link full of them, or nothing anybody wrote. Scripts without spaces are not ASCII.
    static let maxUnbrokenBytes = 256
    /// Of a longer line than this, only the end is looked at for a label.
    private static let maxLabelBytes = 512

    /// The lines that hold no secret, in order.
    ///
    /// Lines are judged together: a password is often written on the line under "Wi-Fi", and
    /// a card number over two. Blank lines and rules between them make no difference.
    public static func safeLines(_ lines: [String]) -> [String] {
        var bytes = 0
        let lines = Array(lines.prefix(maxLines).prefix { line in
            bytes += line.utf8.count
            return bytes <= maxBytes
        })
        let written = lines.indices.filter { !isSpacer(lines[$0]) }
        let rejected = Set(rejectedLines(written.map { lines[$0] }).map { written[$0] })
        return lines.indices.filter { !rejected.contains($0) }.map { lines[$0] }
    }

    /// The text without the lines that hold a secret, or `nil` when nothing is left.
    ///
    /// The limit is applied before anything is looked for, so a text of any length takes a
    /// bounded time.
    public static func redacted(_ text: String, maxBytes: Int = YapSensitiveText.maxBytes) -> String? {
        let kept = safeLines(YapEcosystemText.lines(of: text, maxBytes: min(max(0, maxBytes), Self.maxBytes), maxLines: maxLines))
            .filter { !isSpacer($0) }
        return kept.isEmpty ? nil : kept.joined(separator: "\n")
    }

    /// A blank line, or one with a bullet or a rule and nothing else.
    private static func isSpacer(_ line: String) -> Bool {
        guard line.utf8.count <= maxLineBytes else { return false }
        let marks = YapEcosystemText.singleLine(line).filter { !$0.isWhitespace }
        return Set(marks).count <= 1 && !marks.contains { $0.isLetter || $0.isNumber }
    }

    private static func rejectedLines(_ lines: [String]) -> Set<Int> {
        var rejected = Set<Int>()
        for (index, line) in lines.enumerated() {
            if containsSecret(line) { rejected.insert(index) }

            let label = labelKind(line)
            if label != .none {
                rejected.insert(index)
                // A value written before its label.
                if index > 0, isOneWord(lines[index - 1]), looksMixed(lines[index - 1]) { rejected.insert(index - 1) }
            }
            switch label {
            case .none:
                break
            case .alone:
                // The line below is the value, whatever it looks like. One more when it is a
                // single word: network, then password.
                if index + 1 < lines.count { rejected.insert(index + 1) }
                if index + 2 < lines.count, isOneWord(lines[index + 2]) { rejected.insert(index + 2) }
            case .network:
                // "Wi-Fi: Guest", and the key below with nothing in front of it.
                if index + 1 < lines.count, isOneWord(lines[index + 1]) { rejected.insert(index + 1) }
            }
        }
        return rejected.union(cardLines(lines))
    }

    /// Whether the line, by itself, has a password, a key, a token, or a card or account
    /// number on it. A line too long to be judged counts as one that has.
    public static func containsSecret(_ line: String) -> Bool {
        guard line.utf8.count <= maxLineBytes, !isUnbroken(line) else { return true }
        // Full-width letters and digits are read as the plain ones.
        let text = YapEcosystemText.singleLine(line.precomposedStringWithCompatibilityMapping)
        guard !text.isEmpty else { return false }
        let plain = unmasked(text)
        if YapEcosystemText.matches(strongLabel, plain) || YapEcosystemText.matches(numberedLabel, plain) || strongWords.contains(where: plain.contains) { return true }
        if YapEcosystemText.matches(weakLabelWithValue, plain) { return true }
        if YapEcosystemText.matches(weakLabel, plain), text.split(separator: " ").contains(where: { looksLikeValue(String($0)) }) {
            return true
        }
        if tokenFormats.contains(where: { YapEcosystemText.matches($0, text) }) { return true }
        if hasCardNumber(text) { return true }
        return text.split(separator: " ").contains { looksGenerated(String($0)) }
    }

    private static func isUnbroken(_ line: String) -> Bool {
        var run = 0
        for byte in line.utf8 {
            run = byte > 0x20 && byte < 0x7F ? run + 1 : 0
            if run > maxUnbrokenBytes { return true }
        }
        return false
    }

    // MARK: - Labels

    // "DB_PASSWORD", "dbPassword" and "MYSQLPASSWORD" are all passwords: a word may end in one.
    private static let strongNames = "(?:pass(?:word|code|phrase|wd)s?|apikeys?|\\b(?:pass\\s?-?(?:words?|codes?|phrases?|wd)|pwd|p/w|pw|psk|wpa[23]?|wep|passwort|kennwort|contrase(?:ñ|n)a|mot de passe|mdp|senha"
            + "|api[\\s_-]?keys?|(?:secret|private|encryption|licen[cs]e|product|recovery|network|security|access|wi-?\\s?fi|ssh)[\\s_-]?keys?"
            + "|client[\\s_-]?secret|(?:access|auth|refresh|bearer|session|api)[\\s_-]?tokens?"
            + "|authorization[\"']?\\s*[:=]\\s*[\"']?(?:bearer|basic|digest|token)"
            + "|(?:recovery|seed|backup|secret)[\\s_-]?(?:phrases?|codes?|words?)"
            + "|(?:door|gate|alarm|verification|security|access|entry|login|one[\\s-]?time|2fa|mfa)[\\s_-]?(?:codes?|pins?)"
            + "|(?:wi-?\\s?fi|network|guest|login)\\s+pass|ssid"
            + "|cvv2?|cvc|(?:credit|debit)[\\s_-]?card|card[\\s_-]?(?:no|num(?:ber)?)\\b|iban|ssn|social security|sort code"
            + "|(?:routing|account|passport)[\\s_-]?(?:no|num(?:ber)?)|credentials?))\\b"
    private static let strongLabel = YapEcosystemText.regex(strongNames)
    /// These are only secret with the number behind them: "Account 12345678", "2FA 482 913",
    /// "Safe combo 12-34-56".
    private static let numberedLabel = YapEcosystemText.regex(
        "\\b(?:account|acct|a/c|alarm|safe|locker|vault|door|gate)\\b[\\s:=#]*+(?:(?:no\\.?|code|combo)[\\s:=#]*+)?\\d{4,}"
            + "|\\b(?:code|pin|otp|2fa|mfa|totp)\\b[\\s:=#]*+\\d{3}[ -]?\\d{3,5}\\b"
            + "|\\bcomb(?:o|ination)\\b[\\s:=#]*+\\d{1,2}\\D\\d{1,2}\\D\\d{1,2}\\b"
            + "|\\bu(?:sr)?\\s*:\\s*\\S.{0,80}?\\bp\\s*:\\s*\\S"
    )
    /// Scripts in which words are not set apart by spaces, or `\b` does not help.
    private static let strongWords = ["密码", "密碼", "パスワード", "暗証番号", "비밀번호", "пароль", "كلمة المرور", "पासवर्ड"]

    // Words a meeting may well be about: "PIN flow", "token budget", "Wi-Fi rollout". They
    // only count with a value next to them.
    private static let weakNames = "(?:wi-?\\s?fi|wlan|ssid|network|hotspot|bearer|\\w*token|\\w*secret|pin|otp|2fa|mfa|totp|log-?\\s?in|username|user(?:\\s?id)?|code|pass)"
    private static let weakLabelNames = "\\b(?:wi-?\\s?fi|wlan|ssid|hotspot|\\w*token|bearer|\\w*secret|pin|otp|2fa|totp|log-?\\s?in|username|pass)"
    private static let weakLabel = YapEcosystemText.regex(weakLabelNames + "\\b")
    private static let weakLabelWithValue = YapEcosystemText.regex(
        "\\b\(weakNames)(?:\\s+(?:name|id|no))?\\s*(?:[=:→]|\\sis\\s|\\s[-–—]\\s)\\s*\\S|\\b(?:code|pin|otp)\\s*#?\\s*\\d{4,8}\\b"
            + "|\\bpin\\s*#?\\s*\\d{3}\\b|\\bbearer[\\s:=]+\\S{3,}"
    )
    /// A label at the end of its line, whatever stands in front of it: "Zoom password:",
    /// "DB PASSWORD=", "The Zoom PIN is".
    private static let labelAtEnd = YapEcosystemText.regex("(?:\(strongNames)|\(weakLabelNames)s?\\b)(?:\\s+is|\\s*[:=→-])\\W*$")
    private static let bareLabelAtEnd = YapEcosystemText.regex("\(strongNames)\\W*$")
    private static let networkLabel = YapEcosystemText.regex("\\b(?:wi-?\\s?fi|wlan|ssid|hotspot|network)\\b\\s*(?:name\\s*)?[=:→-]")
    private static let labelFiller: Set<String> = [
        "guest", "office", "the", "our", "for", "name", "info", "details", "new", "home", "is", "and", "conference", "room"
    ]

    private enum Label { case none, alone, network }

    /// A line that is only a label ("Wi-Fi", "Guest password:"), ends in one ("Zoom
    /// password:"), or names a network.
    private static func labelKind(_ line: String) -> Label {
        // The end of a line says what comes below, also when the line is too long to be judged.
        let end = line.utf8.count <= maxLabelBytes ? line : String(line.suffix(200))
        let text = unmasked(YapEcosystemText.singleLine(end))
        guard !text.isEmpty else { return .none }
        var rest = YapEcosystemText.replace(strongLabel, in: text, with: " ")
        for word in strongWords { rest = rest.replacingOccurrences(of: word, with: " ") }
        rest = YapEcosystemText.replace(weakLabel, in: rest, with: " ")
        if rest != text {
            let left = rest.split { !$0.isLetter && !$0.isNumber }.filter { !labelFiller.contains(String($0)) }
            if left.isEmpty { return .alone }
            if YapEcosystemText.matches(labelAtEnd, text) { return .alone }
            // "Zoom password", but not a sentence that happens to end in the word.
            if left.count <= 2, YapEcosystemText.matches(bareLabelAtEnd, text) { return .alone }
            // "Password for Zoom:".
            let tail = text.reversed().prefix { !$0.isLetter && !$0.isNumber }
            if tail.contains(where: { ":=→".contains($0) }), YapEcosystemText.matches(strongLabel, text) { return .alone }
        }
        return YapEcosystemText.matches(networkLabel, text) ? .network : .none
    }

    /// Lowercase, with one kind of dash and `DB_PASSWORD` as two words. The letters that are
    /// often swapped in "password" itself ("P@ssw0rd", "Pa55word") are put back.
    private static func unmasked(_ text: String) -> String {
        var lower = text.precomposedStringWithCompatibilityMapping.lowercased()
        for dash in ["\u{2010}", "\u{2011}", "\u{2012}", "\u{2212}"] {
            lower = lower.replacingOccurrences(of: dash, with: "-")
        }
        return YapEcosystemText.replace(disguisedPassword, in: lower.replacingOccurrences(of: "_", with: " "), with: "password")
    }

    private static let disguisedPassword = YapEcosystemText.regex("p[a@4][s$5]{2}w[o0]rd")

    // MARK: - Values

    private static let tokenFormats: [NSRegularExpression] = [
        "\\b(?:sk|pk|rk)[-_](?:live|test|proj|ant)?[-_]?[A-Za-z0-9_-]{12,}",
        "\\bgh[pousr]_[A-Za-z0-9]{16,}|\\bgithub_pat_\\w{16,}|\\bglpat-[\\w-]{12,}",
        "\\bxox[abeoprs]-[\\w-]{8,}|\\bnpm_[A-Za-z0-9]{16,}|\\bhf_[A-Za-z0-9]{16,}",
        "\\b(?:AKIA|ASIA)[0-9A-Z]{12,}|\\bAIza[\\w-]{16,}|\\bya29\\.\\S+",
        "\\beyJ[\\w-]{8,}",
        "-----\\s?BEGIN|\\bssh-(?:rsa|ed25519)\\b|otpauth://",
        "\\bWIFI:[STPH]:",
        "://[^\\s/:@]+:[^\\s/@]+@",
        "[?&#;](?:pwd|pass(?:word|code)?|token|key|api_?key|sig(?:nature)?|secret|code|auth)=\\S+",
        "\\b\\d{3}-\\d{2}-\\d{4}\\b",
        "\\b[A-Z]{2}\\d{2}(?:\\s?[A-Z0-9]{4}){3,7}(?:\\s?[A-Z0-9]{1,3})?\\b"
    ].map { YapEcosystemText.regex($0, caseSensitive: true) }

    /// Next to a word like "Wi-Fi": digits by themselves, or letters and digits in one.
    private static func looksLikeValue(_ word: String) -> Bool {
        let bare = word.trimmingCharacters(in: .punctuationCharacters)
        let digits = bare.filter(\.isNumber).count
        return (digits >= 4 && digits == bare.count) || (bare.count >= 6 && digits > 0 && bare.contains(where: \.isLetter))
    }

    /// "launch@2pm".
    private static let atTime = YapEcosystemText.regex("^\\p{L}+@\\d{1,2}(?::\\d{2})?(?:[ap]m)?$")
    /// "$120k/month", "$1.2M-$1.5M", "40%", "rev=40%": a sum of money or a percentage, and
    /// nothing besides.
    private static let amount = YapEcosystemText.regex(
        "^[~<>=+]*\\$\\d[\\d,.]*(?:k|mm?|bn?|t)?(?:[-–→]\\$?\\d[\\d,.]*(?:k|mm?|bn?|t)?)?\\+?(?:/\\d{0,2}\\p{L}{1,10})?$"
            + "|^(?:\\p{L}++[=+~<>-]++)?[\\d.,-]*\\d%$"
    )
    /// "SwiftUI", "iPhone16", "TikTok", "UIKit": capitals and small letters in at most three
    /// parts, and up to two digits behind them. Read once from front to back: as a pattern,
    /// this took seconds on a long row of capitals.
    static func isProductName(_ word: String) -> Bool {
        var leadingCapitals = 0, laterCapitalRuns = 0, digits = 0
        var hasSmall = false, wasCapital = false
        for scalar in word.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter where digits == 0:
                if !hasSmall { leadingCapitals += 1 } else if !wasCapital { laterCapitalRuns += 1 }
                wasCapital = true
            case .lowercaseLetter where digits == 0:
                hasSmall = true
                wasCapital = false
            case .decimalNumber where hasSmall && digits < 2:
                digits += 1
            default:
                return false
            }
            if laterCapitalRuns > (leadingCapitals > 1 ? 0 : 2) { return false }
        }
        return hasSmall
    }

    private static let passwordMarks: Set<Character> = ["!", "@", "#", "$", "%", "^", "&", "*", "?", "~", "+", "="]

    /// Whether a word was made by a password or key generator, or chosen to satisfy one.
    static func looksGenerated(_ word: String) -> Bool {
        let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()[]{}<>\"'“”‘’`"))
        guard bare.count >= 8 else { return false }
        let letters = bare.filter(\.isLetter).count
        let digits = bare.filter(\.isNumber).count

        // "Tr0ub4dor&3", "Pz8!vR2#xJ4%".
        let marks = Set(bare.filter(passwordMarks.contains))
        if letters > 0, digits > 0, !marks.isEmpty,
           !YapEcosystemText.matches(atTime, bare), !YapEcosystemText.matches(amount, bare) {
            return true
        }
        // Capitals inside words: "Pz!vRx#xJq" has two, and two kinds of marks.
        let capitals = zip(bare, bare.dropFirst()).filter { $0.isLowercase && $1.isUppercase }.count
        if capitals >= 2, marks.count >= 2 { return true }
        // "Q1/Q2/Q3/Q4", "iOS18/iOS26", "SwiftUI/UIKit": names in a row, not one long key.
        let parts = bare.split { "/→,".contains($0) }
        if parts.count > 1, parts.allSatisfy({ $0.count <= 5 || isProductName(String($0)) }) { return false }
        // "Pz8.vR2:xJ4": capitals and digits all over, whatever marks are in between.
        let kindsInside = bare.filter { $0.isLetter || $0.isNumber }.map(\.isNumber)
        if capitals >= 2, zip(kindsInside, kindsInside.dropFirst()).filter({ $0 != $1 }).count >= 5 { return true }
        // "ABCD-1234-EFGH-5678", "aB3dE9fG", a UUID, a hash.
        let joined = bare.filter { $0 != "-" && $0 != "_" }
        guard joined.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=".contains($0)) }) else { return false }
        let kinds = joined.map(\.isNumber)
        let switches = zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count
        if letters > 0, switches >= 4 || (switches >= 3 && (joined == bare || joined.count >= 12)) { return true }
        if joined == bare, bare.count >= 16, digits >= 2, letters > 0 { return true }
        let cases = joined.filter(\.isLetter).map(\.isUppercase)
        return joined.count >= 20 && zip(cases, cases.dropFirst()).filter { $0 != $1 }.count >= 6
    }

    private static func isOneWord(_ line: String) -> Bool {
        line.split(whereSeparator: \.isWhitespace).count == 1
    }

    private static func looksMixed(_ word: String) -> Bool {
        word.count >= 6 && word.contains(where: \.isNumber) && word.contains(where: \.isLetter)
    }

    // MARK: - Card Numbers

    // The letters a recognizer reads for 0 and 1 are let in.
    private static let cardGroups = YapEcosystemText.regex(
        "(?<!\\w)(?:[0-9OolI]{4}[ .-]{1,2}){3}[0-9OolI]{1,7}(?!\\w)|(?<!\\w)[0-9OolI]{4}[ .-]{1,2}[0-9OolI]{6}[ .-]{1,2}[0-9OolI]{5}(?!\\w)",
        caseSensitive: true
    )
    private static let digitRun = YapEcosystemText.regex("(?<!\\d)\\d(?:[ .-]{0,2}\\d){12,60}")

    /// Grouped the way a card is, or digits with a card's check digit, whatever other
    /// numbers stand next to them ("4111111111111111 12/27").
    private static func hasCardNumber(_ text: String) -> Bool {
        guard text.contains(where: \.isNumber), !isUnbroken(text) else { return false }
        let isGrouped = YapEcosystemText.strings(cardGroups, in: text).contains { group in
            let parts = group.split { " .-".contains($0) }
            // "2024 2025 2026 2027" is four years.
            let areYears = parts.allSatisfy { part in Int(part).map { (1900...2100).contains($0) } ?? false }
            return !areYears && group.filter(\.isNumber).count >= 10
        }
        if isGrouped { return true }
        return YapEcosystemText.strings(digitRun, in: text).contains { run in
            let parts = run.split { " .-".contains($0) }.map(String.init)
            return parts.indices.contains { start in
                var digits = ""
                for part in parts[start...].prefix(5) {
                    digits += part
                    // Numbers in a row ("10 20 30 40") are not one that was split.
                    if part.count >= 4 || digits.count == part.count, passesLuhn(digits) { return true }
                }
                return false
            }
        }
    }

    static func passesLuhn(_ digits: String) -> Bool {
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        for (index, character) in digits.reversed().enumerated() {
            guard let value = character.wholeNumberValue else { return false }
            let doubled = index % 2 == 1 ? value * 2 : value
            sum += doubled > 9 ? doubled - 9 : doubled
        }
        return sum % 10 == 0
    }

    /// Card numbers written over several lines, and the expiry and code under one.
    private static func cardLines(_ lines: [String]) -> Set<Int> {
        let isDigits = lines.map { line -> Bool in
            guard line.utf8.count <= maxLineBytes else { return false }
            let bare = line.filter { !$0.isWhitespace }
            return !bare.isEmpty && bare.allSatisfy { $0.isNumber || "-/".contains($0) }
        }
        var found = Set<Int>()
        for start in lines.indices {
            if lines[start].utf8.count <= maxLineBytes, hasCardNumber(lines[start]) { found.insert(start) }
            var digits = ""
            // Only lines that follow one another, and no longer than a card number is.
            for end in start..<min(lines.count, start + 5) {
                guard isDigits[end], digits.count <= 19 else { break }
                digits += lines[end].filter(\.isNumber)
                if passesLuhn(digits) { found.formUnion(start...end) }
            }
        }
        for index in found.sorted() {
            var next = index + 1
            while next < lines.count, isDigits[next] {
                found.insert(next)
                next += 1
            }
        }
        return found
    }
}
