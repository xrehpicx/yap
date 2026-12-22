import Foundation

/// Text that is plainly a password, a key, a one-time code or a card number. Refusing something
/// harmless costs a copy and paste; sending a secret cannot be undone, so doubt refuses.
///
/// One pass over the text, or two, and no regular expressions: what another app has selected decides
/// what is scanned, so no text may take longer than its length accounts for.
enum PhoneSyncSecrets {
    static func isSensitive(_ text: String) -> Bool {
        var scan = PhoneSyncSecretScan(text)
        if scan.findsSecret() { return true }
        guard scan.hasBreaks else { return false }
        var joined = PhoneSyncSecretScan(text, joiningBreaks: true)
        return joined.findsSecret()
    }

    /// Whether text that was cut off ends in what could be the start of a card number: 7 to 18
    /// digits, so that 1 to 6 more would complete one.
    static func endsInsideCardNumber(_ text: String) -> Bool {
        PhoneSyncSecretScan(text).endsInsideCardNumber()
    }

    /// What can be between the digits of a number without ending it.
    static func isPadding(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar.properties.generalCategory == .dashPunctuation || isInvisible(scalar)
            || isMark(scalar)
    }

    /// An accent or another mark on the character before it.
    static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    /// What is not sent, or cannot be seen in what is: control and format characters, others that
    /// Unicode says to draw as nothing, and the mark that stands for an image.
    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control: return scalar != "\t" && scalar != "\n" && scalar != "\r"
        case .format: return true
        default: return scalar == "\u{FFFC}" || scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}

/// The text reduced to what a secret is recognized by, one byte for each character: ASCII digits,
/// hyphens and quotes in place of their look-alikes, letters without their accents, and one space for
/// any run of whitespace.
///
/// Invisible characters and marks are left out, and where they were is a *seam*. A seam can be inside
/// a word (`O␛TP`) or between a word and the secret after it (`OTP␛482910`), so it is read as whichever
/// finds something: a word is matched across it, and it counts as a space and as the edge of a word.
/// So does either side of a letter that lost its accent.
///
/// A tab or a line break can be inside a word as well (`pa⇥ssword`). Those are spaces in one scan and
/// seams in another, with `joiningBreaks`. Never between two digits: a table is not a card number.
private struct PhoneSyncSecretScan {
    private static let space = UInt8(ascii: " ")
    private static let hyphen = UInt8(ascii: "-")
    private static let underscore = UInt8(ascii: "_")
    /// Stand-ins for characters that are not ASCII: part of a word, anything else, and the
    /// replacement character that a cut through a two-unit digit leaves.
    private static let otherWord: UInt8 = 0x80
    private static let other: UInt8 = 0x81
    private static let replacement: UInt8 = 0x82

    /// The text as it is, and in lower case. Both end in a zero, which nothing matches.
    private var exact: [UInt8] = []
    private var lower: [UInt8] = []
    /// Whether there is a seam before this character.
    private var seam: [Bool] = []
    private var count = 0
    /// Whether joining the breaks would make a difference.
    private(set) var hasBreaks = false

    /// What ends at a position, noted when its start is passed.
    private var ends: [UInt8] = []
    private static let credentialEnd: UInt8 = 1
    private static let codeWordEnd: UInt8 = 2
    private static let digitsEnd: UInt8 = 4
    /// `123456 is your`
    private static let isYourEnd: UInt8 = 8

    init(_ text: String, joiningBreaks: Bool = false) {
        let size = text.utf8.count + 1
        exact.reserveCapacity(size)
        lower.reserveCapacity(size)
        seam.reserveCapacity(size)
        var spaced = false
        /// Whether the whitespace is more than plain spaces.
        var broken = false
        var seamed = false
        func append(_ plain: UInt8) {
            if spaced, let last = lower.last {
                let isBreak = broken && !(Self.isDigit(last) && Self.isDigit(plain))
                if isBreak { hasBreaks = true }
                if isBreak, joiningBreaks {
                    seamed = true
                } else {
                    exact.append(Self.space)
                    lower.append(Self.space)
                    seam.append(false)
                    seamed = false
                }
            }
            exact.append(plain)
            lower.append(plain >= 0x41 && plain <= 0x5A ? plain + 0x20 : plain)
            seam.append(seamed)
            spaced = false
            broken = false
            seamed = false
        }
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value > 0x20, value < 0x7F {
                append(UInt8(value))
            } else if value == 0x20 {
                spaced = true
            } else if value == 0x0A || value == 0x0D || value == 0x09 {
                spaced = true
                broken = true
            } else if PhoneSyncSecrets.isInvisible(scalar) {
                // Before whitespace: a vertical tab is both, and is a seam.
                seamed = true
            } else if PhoneSyncSecrets.isMark(scalar) {
                if !spaced, !seam.isEmpty { seam[seam.count - 1] = true }
                seamed = true
            } else if scalar.properties.isWhitespace {
                spaced = true
                broken = true
            } else {
                let ascii = Self.ascii(in: scalar)
                if ascii.isEmpty {
                    append(Self.stand(for: scalar))
                } else {
                    seamed = true
                    ascii.forEach(append)
                    seamed = true
                }
            }
        }
        count = lower.count
        exact.append(0)
        lower.append(0)
        seam.append(false)
        ends = [UInt8](repeating: 0, count: count + 1)
    }

    /// The ASCII that a letter, or a wide or small form of a character, is made of: `a` of `á`, `K` of
    /// the kelvin sign, `:` of `：`. Empty when there is none.
    private static func ascii(in scalar: Unicode.Scalar) -> [UInt8] {
        switch scalar.value {
        case 0xFF01...0xFF5E: return [UInt8(scalar.value - 0xFEE0)]
        case 0xFE50...0xFE6F: break
        // Scripts that have none, left out only to save the time of asking.
        case 0x370..<0x1D00, 0x2C80..<0xFB00: return []
        default: if !scalar.properties.isAlphabetic { return [] }
        }
        return String(scalar).decomposedStringWithCompatibilityMapping.utf8.filter { $0 > 0x20 && $0 < 0x7F }
    }

    private static func stand(for scalar: Unicode.Scalar) -> UInt8 {
        switch scalar.value {
        case 0x2018, 0x2019: return UInt8(ascii: "'")
        case 0x201C, 0x201D: return UInt8(ascii: "\"")
        case 0xFFFD: return replacement
        default: break
        }
        switch scalar.properties.generalCategory {
        case .dashPunctuation: return hyphen
        case .decimalNumber: return UInt8(ascii: "0") + UInt8(scalar.properties.numericValue ?? 0)
        case .connectorPunctuation: return otherWord
        default: return scalar.properties.isAlphabetic ? otherWord : other
        }
    }

    // MARK: Characters

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    private static func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A }
    private static func isAlphanumeric(_ byte: UInt8) -> Bool { isLetter(byte) || isDigit(byte) }
    private static func isWord(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte) || byte == underscore || byte == otherWord
    }
    private static func isQuote(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") || byte == UInt8(ascii: "]")
    }
    private static func isGap(_ byte: UInt8) -> Bool { byte == space || byte == hyphen }

    // MARK: Pieces

    /// Where `literal` ends if it starts at `start`.
    private func match(_ literal: StaticString, _ start: Int, in text: [UInt8]) -> Int? {
        let bytes = literal.utf8Start
        let length = literal.utf8CodeUnitCount
        guard start >= 0, start + length <= count else { return nil }
        var index = 0
        while index < length {
            if text[start + index] != bytes[index] { return nil }
            index += 1
        }
        return start + length
    }

    private func word(_ literal: StaticString, _ start: Int) -> Int? { match(literal, start, in: lower) }

    /// A word can start or end here. An underscore is not part of one, so that the `OTP` of `MY_OTP` is
    /// found, and neither is a letter of another script, which may be written without spaces.
    private func startsWord(_ index: Int) -> Bool {
        index == 0 || seam[index] || !Self.isAlphanumeric(lower[index - 1])
    }
    private func endsWord(_ index: Int) -> Bool { seam[index] || !Self.isAlphanumeric(lower[index]) }

    /// Past the space or the seam at `index`; nil when there is neither.
    private func pastSpace(_ index: Int) -> Int? {
        if lower[index] == Self.space { return index + 1 }
        return seam[index] ? index : nil
    }

    // MARK: The pass

    mutating func findsSecret() -> Bool {
        guard count > 0 else { return false }
        if isOneTimeCode() { return true }
        let far = -1_000
        var codeWord = far
        var digits = far
        var isYour = far
        // Words since `123456 `, for `123456 Acme login code`. More than two is too many.
        var words = 3
        var inWord = false

        for index in 0..<count {
            let byte = lower[index]
            let end = ends[index]
            if end != 0 {
                if end & Self.codeWordEnd != 0 { codeWord = index }
                if end & Self.digitsEnd != 0 { digits = index }
                if end & Self.isYourEnd != 0 { isYour = index }
            }
            if seam[index], end & Self.digitsEnd != 0 {
                words = 0
                inWord = false
            }

            if Self.isDigit(byte) {
                if startsWord(index), markDigits(index), index - codeWord <= 40 { return true }
                if (seam[index] || index == 0 || !Self.isDigit(lower[index - 1])), isCardNumber(index) { return true }
            } else if byte == UInt8(ascii: ":") || byte == UInt8(ascii: "=") {
                if isAssignment(index) || isAddressWithPassword(index) { return true }
            } else if byte == Self.hyphen {
                if isPEM(index) { return true }
            } else if Self.isLetter(byte) {
                markCredential(index)
            }

            if Self.isAlphanumeric(byte), startsWord(index) {
                if isKey(index) || isGoogleCode(index) { return true }
                if isHTTPCredential(index) || isCodeBesideDigits(index) { return true }
                if markCodeWord(index), index - digits <= 40 { return true }
                if let end = word("code", index) ?? word("pin", index), endsWord(end) {
                    if index - isYour <= 40 || (inWord ? (seam[index] ? words + 1 : 3) : words) <= 2 { return true }
                }
            }

            if byte == Self.space {
                if end & Self.digitsEnd != 0 {
                    words = 0
                } else if inWord {
                    words += 1
                }
                inWord = false
            } else if Self.isWord(byte) || byte == Self.hyphen {
                inWord = true
            } else {
                words = 3
                if byte == UInt8(ascii: ".") { isYour = far }
            }
        }
        return false
    }

    // MARK: Keys

    /// A key by the way its maker starts them.
    private func isKey(_ start: Int) -> Bool {
        func key(_ prefix: StaticString, _ length: Int, _ extra: StaticString = "") -> Bool {
            guard let end = match(prefix, start, in: exact) else { return false }
            return hasRun(end, length, extra)
        }
        switch exact[start] {
        // OpenAI, Anthropic and Stripe.
        case UInt8(ascii: "s"): return key("sk-", 6, "_-") || key("sk_", 8, "_")
        case UInt8(ascii: "r"): return key("rk_", 8, "_")
        case UInt8(ascii: "p"): return key("pk_", 8, "_")
        case UInt8(ascii: "w"): return key("whsec_", 8, "_")
        // GitHub, GitLab, npm, Hugging Face, Slack.
        case UInt8(ascii: "g"):
            return key("ghp_", 4) || key("gho_", 4) || key("ghu_", 4) || key("ghs_", 4) || key("ghr_", 4)
                || key("github_pat_", 4, "_") || key("glpat-", 8, "_-")
        case UInt8(ascii: "n"): return key("npm_", 16)
        case UInt8(ascii: "h"): return key("hf_", 16)
        case UInt8(ascii: "x"):
            if key("xapp-", 8, "-") { return true }
            guard let end = match("xox", start, in: exact), exact[end] >= 0x61, exact[end] <= 0x7A,
                exact[end + 1] == Self.hyphen
            else { return false }
            return hasRun(end + 2, 8, "-")
        // AWS and Google.
        case UInt8(ascii: "A"):
            if key("AIza", 20, "_-") { return true }
            guard let end = match("AKIA", start, in: exact) ?? match("ASIA", start, in: exact) else { return false }
            return hasRun(end, 12) && !(end..<end + 12).contains { exact[$0] >= 0x61 }
        case UInt8(ascii: "y"): return key("ya29.", 10, "_-")
        // A JWT: `{"` in base64url.
        case UInt8(ascii: "e"): return key("eyJ", 6, "_-")
        default: return false
        }
    }

    /// `length` letters, digits or `extra` characters in a row.
    private func hasRun(_ start: Int, _ length: Int, _ extra: StaticString = "") -> Bool {
        guard start + length <= count else { return false }
        for index in start..<start + length where !Self.isAlphanumeric(exact[index]) {
            var known = false
            for other in 0..<extra.utf8CodeUnitCount where extra.utf8Start[other] == exact[index] { known = true }
            if !known { return false }
        }
        return true
    }

    /// `-----BEGIN` and `-----END`. The dashes are plain hyphens by now, whatever the page made of them.
    private func isPEM(_ start: Int) -> Bool {
        guard let dashes = match("---", start, in: exact) else { return false }
        let label = exact[dashes] == Self.space ? dashes + 1 : dashes
        guard let end = match("BEGIN", label, in: exact) ?? match("END", label, in: exact) else { return false }
        return endsWord(end)
    }

    // MARK: Credentials

    /// HTTP credentials of any length.
    private func isHTTPCredential(_ start: Int) -> Bool {
        guard lower[start] == UInt8(ascii: "b") else { return false }
        if let end = word("bearer", start), let value = pastSpace(end), value < count { return true }
        if let end = word("basic", start), let value = pastSpace(end) { return hasRun(value, 6, "+/=") }
        return false
    }

    /// Notes where a word for a credential ends. What comes before it does not matter: `DB_PASSWORD`.
    private mutating func markCredential(_ start: Int) {
        var end: Int?
        switch lower[start] {
        case UInt8(ascii: "p"):
            end = word("password", start) ?? word("passwd", start) ?? word("passcode", start)
                ?? word("passphrase", start) ?? word("pwd", start) ?? key(after: word("private", start))
        case UInt8(ascii: "s"): end = word("secret", start) ?? key(after: word("signing", start))
        case UInt8(ascii: "t"): end = word("token", start)
        case UInt8(ascii: "a"):
            end = key(after: word("api", start) ?? word("auth", start) ?? word("access", start))
        case UInt8(ascii: "e"): end = key(after: word("encryption", start))
        default: break
        }
        if let end { ends[end] |= Self.credentialEnd }
    }

    /// The end of `key` after what kind of key it is: `api_key`, `api key`, `apikey`.
    private func key(after end: Int?) -> Int? {
        guard let end else { return nil }
        return word("key", Self.isGap(lower[end]) || lower[end] == Self.underscore ? end + 1 : end)
    }

    /// `password: hunter2`, `DB_PASSWORD=…`, `API_SECRET_KEY=…`, and so the `password: String` of a
    /// program too. Looks back from the colon or equals sign, never past the one before it.
    private func isAssignment(_ sign: Int) -> Bool {
        guard sign + 1 < count else { return false }
        var end = sign
        if end > 0, lower[end - 1] == Self.space { end -= 1 }
        while end > 0, Self.isQuote(lower[end - 1]) { end -= 1 }

        if ends[end] & Self.credentialEnd != 0 { return true }
        if word("key", end - 3) != nil {
            let before = end - 3
            if ends[before] & Self.credentialEnd != 0 { return true }
            if before > 0, lower[before - 1] == Self.space, ends[before - 1] & Self.credentialEnd != 0 { return true }
        }
        if word("authorization", end - 13) != nil, startsWord(end - 13) { return true }
        // `AUTH_PASS=…`, but not a compass or a bypass.
        if word("pass", end - 4) != nil, startsWord(end - 4) { return true }

        // `DB_PASSWORD_PROD`
        var index = end - 1
        while index >= 0 {
            let byte = lower[index]
            if byte == Self.underscore || byte == Self.hyphen {
                if ends[index] & Self.credentialEnd != 0 { return true }
            } else if !Self.isAlphanumeric(byte) {
                return false
            }
            index -= 1
        }
        return false
    }

    /// `postgres://admin:letmein@db`. Neither way from `://` goes past the one before or after it.
    private func isAddressWithPassword(_ colon: Int) -> Bool {
        guard var index = match("://", colon, in: lower) else { return false }
        var scheme = colon - 1
        while scheme >= 0, !(Self.isLetter(lower[scheme]) && startsWord(scheme)) {
            let byte = lower[scheme]
            guard Self.isAlphanumeric(byte) || byte == Self.hyphen || byte == UInt8(ascii: "+") || byte == UInt8(ascii: ".")
            else { return false }
            scheme -= 1
        }
        guard scheme >= 0 else { return false }

        func skip(toColon: Bool) -> UInt8 {
            while index < count {
                let byte = lower[index]
                if byte == Self.space || byte == UInt8(ascii: "/") || byte == UInt8(ascii: "@")
                    || (toColon && byte == UInt8(ascii: ":"))
                {
                    return byte
                }
                index += 1
            }
            return 0
        }
        // The name may be empty: `redis://:letmein@db`.
        guard skip(toColon: true) == UInt8(ascii: ":") else { return false }
        index += 1
        let password = index
        return skip(toColon: false) == UInt8(ascii: "@") && index > password
    }

    // MARK: One-time codes

    /// Where a code that starts at `start` can end, bit n standing for n characters on: 4 to 8
    /// digits, together or in the halves or single digits they are often shown in.
    private func codeLengths(_ start: Int) -> UInt64 {
        var lengths: UInt64 = 0
        func note(_ end: Int) {
            if endsWord(end) { lengths |= 1 << UInt64(end - start) }
        }
        /// The digit after one to three spaces and hyphens, or after a seam.
        func nextGroup(_ index: Int) -> Int? {
            var next = index
            while next - index < 3, Self.isGap(lower[next]) { next += 1 }
            return Self.isDigit(lower[next]) && (next > index || seam[index]) ? next : nil
        }

        var end = start
        while end - start < 8, Self.isDigit(lower[end]) {
            end += 1
            if end - start >= 4 { note(end) }
            if end - start >= 2, end - start <= 4, let second = nextGroup(end) {
                var half = second
                while half - second < 4, Self.isDigit(lower[half]) {
                    half += 1
                    if half - second >= 2 { note(half) }
                }
            }
        }
        var single = start + 1
        var digits = 1
        while digits < 8, let next = nextGroup(single) {
            digits += 1
            single = next + 1
            if digits >= 4 { note(single) }
        }
        return lengths
    }

    /// A code and nothing else.
    private func isOneTimeCode() -> Bool {
        let start = word("g-", 0) ?? 0
        guard Self.isDigit(lower[start]), count - start < 64 else { return false }
        return codeLengths(start) & (1 << UInt64(count - start)) != 0
    }

    /// Google's: `G-123456`.
    private func isGoogleCode(_ start: Int) -> Bool {
        guard let first = word("g-", start) else { return false }
        var end = first
        while Self.isDigit(lower[end]), end - first < 8 {
            end += 1
            if end - first >= 4, endsWord(end) { return true }
        }
        return false
    }

    /// Notes where a code ends, and where the `is your` after it does. False when there is none.
    private mutating func markDigits(_ start: Int) -> Bool {
        var lengths = codeLengths(start)
        guard lengths != 0 else { return false }
        while lengths != 0 {
            let end = start + lengths.trailingZeroBitCount
            lengths &= lengths - 1
            ends[end] |= Self.digitsEnd
            if let verb = pastSpace(end), let verbEnd = word("is", verb) ?? word("as", verb),
                let whose = pastSpace(verbEnd), let whoseEnd = word("your", whose) ?? word("the", whose),
                endsWord(whoseEnd)
            {
                ends[whoseEnd] |= Self.isYourEnd
            }
        }
        return true
    }

    /// Notes where what a message calls the one-time code it brings ends. False when there is none.
    private mutating func markCodeWord(_ start: Int) -> Bool {
        guard let end = codeWord(start), endsWord(end) else { return false }
        ends[end] |= Self.codeWordEnd
        return true
    }

    private func codeWord(_ start: Int) -> Int? {
        /// `second` after `first`, with a space, a hyphen or nothing between them.
        func pair(_ first: StaticString, _ second: StaticString) -> Int? {
            guard let end = word(first, start) else { return nil }
            return word(second, Self.isGap(lower[end]) ? end + 1 : end)
        }
        var kind: Int?
        switch lower[start] {
        case UInt8(ascii: "o"): return word("otp", start) ?? pair("one", "time")
        case UInt8(ascii: "t"): return word("totp", start) ?? pair("two", "factor") ?? pair("two", "step")
        case UInt8(ascii: "2"): return word("2fa", start)
        case UInt8(ascii: "m"): return word("mfa", start)
        case UInt8(ascii: "p"): return pair("pass", "code")
        case UInt8(ascii: "v"): kind = word("verification", start)
        case UInt8(ascii: "s"): kind = word("security", start) ?? word("sms", start) ?? pair("sign", "in")
        case UInt8(ascii: "a"):
            kind = word("authentication", start) ?? word("authorization", start) ?? word("activation", start)
                ?? word("access", start) ?? word("auth", start)
        case UInt8(ascii: "c"): kind = word("confirmation", start)
        case UInt8(ascii: "l"): kind = pair("log", "in")
        case UInt8(ascii: "r"): kind = word("recovery", start) ?? word("reset", start)
        case UInt8(ascii: "b"): kind = word("backup", start)
        default: return nil
        }
        guard let kind else { return nil }
        var next = kind
        while Self.isGap(lower[next]) || lower[next] == Self.underscore { next += 1 }
        guard next > kind || seam[kind] else { return nil }
        return word("code", next) ?? word("pin", next) ?? word("number", next)
    }

    /// Any code or PIN right beside its digits, whatever it is for: an error code is refused too.
    private func isCodeBesideDigits(_ start: Int) -> Bool {
        switch lower[start] {
        case UInt8(ascii: "c"):
            if let end = word("code", start) { return isBesideDigits(word("s", end) ?? end) }
            if let end = word("cvc", start) { return isBesideDigits(end) }
            guard let end = word("cvv", start) else { return false }
            return isBesideDigits(end) || (word("2", end).map(isBesideDigits) ?? false)
        case UInt8(ascii: "p"):
            guard let end = word("pin", start) else { return false }
            return isBesideDigits(word("s", end) ?? end)
        default: return false
        }
    }

    /// `code number is: 1234` from after `code`.
    private func isBesideDigits(_ start: Int) -> Bool {
        var index = start
        if let next = pastSpace(index), let end = word("code", next) ?? word("number", next) { index = end }
        if let next = pastSpace(index), let end = word("is", next) ?? word("was", next) ?? word("are", next),
            endsWord(end)
        {
            index = end
        }
        var skipped = 0
        while skipped < 10, Self.isBetweenCodeAndDigits(lower[index]) {
            index += 1
            skipped += 1
        }
        return Self.isDigit(lower[index]) && codeLengths(index) != 0
    }

    private static func isBetweenCodeAndDigits(_ byte: UInt8) -> Bool {
        switch byte {
        case space, hyphen, UInt8(ascii: ":"), UInt8(ascii: "="), UInt8(ascii: "#"), UInt8(ascii: "\""),
            UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "<"):
            return true
        default: return false
        }
    }

    // MARK: Card numbers

    /// 13 to 19 digits from `start` that pass the Luhn check, in one piece or in groups, on one line
    /// or several. Asked at every group, so a phone number before the card does not hide it. Only
    /// the last group of a card is ever shorter than three digits; others are a table of numbers.
    private func isCardNumber(_ start: Int) -> Bool {
        // No card starts with 0 or 1, and a time in milliseconds does start with 1.
        guard lower[start] > UInt8(ascii: "1") else { return false }
        var index = start
        var length = 0
        var group = 0
        // The sum with every other digit doubled, from the first one and from the second.
        var fromFirst = 0
        var fromSecond = 0
        while true {
            let digit = Int(lower[index]) - 0x30
            let doubled = digit > 4 ? digit * 2 - 9 : digit * 2
            fromFirst += length & 1 == 0 ? doubled : digit
            fromSecond += length & 1 == 0 ? digit : doubled
            index += 1
            length += 1
            group += 1
            let groupEnds = !Self.isDigit(lower[index])
            // The last digit is never doubled.
            if length >= 13, groupEnds || seam[index], (length & 1 == 0 ? fromFirst : fromSecond) % 10 == 0 {
                return true
            }
            if length == 19 { return false }
            if groupEnds {
                guard group >= 3 else { return false }
                while Self.isGap(lower[index]) { index += 1 }
                guard Self.isDigit(lower[index]) else { return false }
                group = 0
            }
        }
    }

    /// Looks back from the end. Only the group the cut runs through may be shorter than three digits.
    func endsInsideCardNumber() -> Bool {
        var index = count
        var length = 0
        var group = 0
        var isLastGroup = true
        while true {
            while index > 0, Self.isGap(lower[index - 1]) || lower[index - 1] == Self.replacement { index -= 1 }
            guard index > 0, Self.isDigit(lower[index - 1]) else { return false }
            group = 0
            while index > 0, Self.isDigit(lower[index - 1]) {
                index -= 1
                length += 1
                group += 1
                if length > 18 { return false }
                let starts = seam[index] || index == 0 || !Self.isDigit(lower[index - 1])
                if starts, length >= 7, isLastGroup || group >= 3, lower[index] > UInt8(ascii: "1") { return true }
            }
            if !isLastGroup, group < 3 { return false }
            isLastGroup = false
        }
    }
}
