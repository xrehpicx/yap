import Foundation

// When nothing may be learned, and which text never is.
//
// This file is the same in `ios/YapCore/Sources/YapCore/EditLearn` and in
// `native/Sources/yap-helper/EditLearn`. Change both: a test compares them.

/// Everything that stops learning, grounding and the "Continue from Mac" chip.
///
/// Each answer is optional because it may not be known yet, as when the settings could not be
/// read. Not known counts as locked.
public struct YapEditLearnGate: Equatable, Sendable {
    public var isPrivacyLocked: Bool?
    public var isPrivacyMuted: Bool?
    public var isVaultLocked: Bool?
    /// A password, code or card field.
    public var isSecureField: Bool?

    public init(isPrivacyLocked: Bool?, isPrivacyMuted: Bool?, isVaultLocked: Bool?, isSecureField: Bool?) {
        self.isPrivacyLocked = isPrivacyLocked
        self.isPrivacyMuted = isPrivacyMuted
        self.isVaultLocked = isVaultLocked
        self.isSecureField = isSecureField
    }

    public var isOpen: Bool {
        isPrivacyLocked == false && isPrivacyMuted == false && isVaultLocked == false && isSecureField == false
    }
}

/// What in a text is private by its nature.
///
/// It leans to one side: a harmless text that is taken for a secret costs one suggestion, a
/// secret that is not would be kept. The time grows with the length of the text and nothing
/// else: there are no regular expressions, and the text is gone over a fixed number of times.
public struct YapEditLearnSensitivity: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// A password, key or token.
    public static let credential = YapEditLearnSensitivity(rawValue: 1 << 0)
    public static let oneTimeCode = YapEditLearnSensitivity(rawValue: 1 << 1)
    /// Thirteen digits or more, spaced or not: a card, an account.
    public static let cardNumber = YapEditLearnSensitivity(rawValue: 1 << 2)
    public static let phoneNumber = YapEditLearnSensitivity(rawValue: 1 << 3)
    public static let emailAddress = YapEditLearnSensitivity(rawValue: 1 << 4)
    public static let link = YapEditLearnSensitivity(rawValue: 1 << 5)
    /// Characters nobody can see and no script needs. The text was read without them and with a
    /// space for each.
    public static let hidden = YapEditLearnSensitivity(rawValue: 1 << 6)
    /// Not read at all.
    public static let tooLong = YapEditLearnSensitivity(rawValue: 1 << 7)

    /// What makes a whole text off limits. An address or a link only matters where it is.
    public static let secrets: YapEditLearnSensitivity = [.credential, .oneTimeCode, .cardNumber, .tooLong]

    /// What nothing is learned from, put into or offered: also a text that hides something, as
    /// it cannot be told what.
    public static let blocking: YapEditLearnSensitivity = [.secrets, .hidden]

    /// About five thousand words.
    public static let maximumBytes = 32 * 1_024

    public static func scan(_ text: String) -> YapEditLearnSensitivity {
        guard !isTooLong(text) else { return .tooLong }
        let (plain, hasHidden) = YapEditLearnPlainText.bytes(of: text)
        // A tab, a line break or something hidden may split a word ("pass·word") or hold two
        // apart ("OTP·482910").
        let (whole, isDisguised) = YapEditLearnSplitLabels.joined(plain)
        var found = YapEditLearnScanner.scan(whole.map { $0 == YapEditLearnPlainText.hidden ? 0x20 : $0 })
        if isDisguised { found.insert(.credential) }
        guard hasHidden else { return found }
        let without = YapEditLearnSplitLabels.joined(plain.filter { $0 != YapEditLearnPlainText.hidden }).bytes
        return found.union(YapEditLearnScanner.scan(without)).union(.hidden)
    }

    /// Takes the same time for any length: a string that came from the system knows its UTF-16
    /// length and has at least that many bytes.
    static func isTooLong(_ text: String, limit: Int = maximumBytes) -> Bool {
        if !text.isContiguousUTF8, text.utf16.count > limit { return true }
        return text.utf8.count > limit
    }

    /// Whether what follows this lowercased word may be a secret that does not look like one.
    static func isSecretLabel(_ word: String) -> Bool {
        YapEditLearnScanner.isPasswordLabel(word) || YapEditLearnScanner.secretLabels.contains(word)
    }

    /// Whether the word right after this lowercased one may be a key: "bearer …", "api-key …".
    /// `YapEditLearnScanner.announcesKey` also knows the labels that are several words.
    static func isKeyLead(_ word: String) -> Bool {
        isSecretLabel(word) || YapEditLearnScanner.schemes.contains(word) || YapEditLearnScanner.isKeyLabel(word)
    }
}

/// Text as ASCII, for looking at and not for showing: every kind of space, quote, dash and digit
/// is its plain one, a letter with an accent or in a fancy style is the plain letter, and any
/// other character is a stand-in.
enum YapEditLearnPlainText {
    static let hidden: UInt8 = 0
    static let letter: UInt8 = 0x80
    static let other: UInt8 = 0x81
    /// A tab, or a space no keyboard has. It may stand in the middle of a word.
    static let tab: UInt8 = 0x09
    static let newline: UInt8 = 0x0A

    static func bytes(of text: String) -> (bytes: [UInt8], hasHidden: Bool) {
        let scalars = Array(text.unicodeScalars)
        var bytes: [UInt8] = [], hasHidden = false
        bytes.reserveCapacity(scalars.count)
        for (index, scalar) in scalars.enumerated() {
            guard let byte = byte(for: scalar) else { continue }
            switch byte {
            case hidden:
                if belongs(index, in: scalars) { continue }
                hasHidden = true
                bytes.append(byte)
            case letter, other: bytes.append(contentsOf: plain(scalar) ?? [byte])
            default: bytes.append(byte)
            }
        }
        return (bytes, hasHidden)
    }

    /// A word for comparing with labels: lowercased, without accents and without what is hidden.
    static func folded(_ word: String) -> String {
        String(decoding: bytes(of: word).bytes.filter { $0 != hidden }, as: UTF8.self).lowercased()
    }

    /// Whether nobody can see it, line breaks and tabs aside.
    static func isHidden(_ scalar: Unicode.Scalar) -> Bool { byte(for: scalar) == hidden }

    /// `nil` for an accent that belongs to the letter before it.
    private static func byte(for scalar: Unicode.Scalar) -> UInt8? {
        let value = scalar.value
        switch value {
        case 0x0A, 0x0D: return newline
        case 0x09: return tab
        case 0..<0x20, 0x7F: return hidden
        case 0x20..<0x7F: return UInt8(value)
        case 0x85, 0x2028, 0x2029: return newline
        case 0x80..<0xA0, 0xAD: return hidden
        case 0xA0, 0x3000: return 0x20
        // The last one is the empty Braille cell.
        case 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x2800: return tab
        case 0x2B9...0x2BC, 0x2018...0x201B, 0x2032: return UInt8(ascii: "'")
        case 0xAB, 0xBB, 0x201C...0x201F: return UInt8(ascii: "\"")
        case 0x2010...0x2015, 0x2212: return UInt8(ascii: "-")
        case 0xFF01...0xFF5E: return UInt8(value - 0xFEE0)
        // Letters of common scripts. Asking Unicode about each would take most of the time.
        case 0xC0..<0x2B9: return letter
        case _ where isOwnScript(value): return letter
        default:
            let properties = scalar.properties
            if properties.numericType == .decimal, let digit = properties.numericValue {
                return UInt8(ascii: "0") + UInt8(digit)
            }
            switch properties.generalCategory {
            case .control, .format, .unassigned, .privateUse, .surrogate: return hidden
            case .nonspacingMark, .enclosingMark, .spacingMark:
                // Variation selectors are marks as well.
                return properties.isDefaultIgnorableCodePoint ? hidden : nil
            default:
                if properties.isDefaultIgnorableCodePoint { return hidden }
                return properties.isAlphabetic ? letter : other
            }
        }
    }

    /// Kana, Chinese and Korean: nothing in them is a Latin letter in disguise.
    private static func isOwnScript(_ value: UInt32) -> Bool {
        (0x3041..<0x3097).contains(value) || (0x30A1..<0x30FB).contains(value) || (0x3400..<0xD800).contains(value)
    }

    /// Whether a character nobody sees is part of how this is written: the one that makes an
    /// emoji of a sign or a family of emoji, and the joiners of Persian, Hindi and their like.
    private static func belongs(_ index: Int, in scalars: [Unicode.Scalar]) -> Bool {
        guard index > 0 else { return false }
        let before = scalars[index - 1], after = index + 1 < scalars.count ? scalars[index + 1] : nil
        func isEmoji(_ scalar: Unicode.Scalar) -> Bool { !scalar.isASCII && scalar.properties.isEmoji }
        func joinsLetters(_ scalar: Unicode.Scalar) -> Bool { (0x600..<0x1000).contains(scalar.value) || (0x1780..<0x1900).contains(scalar.value) }
        switch scalars[index].value {
        case 0xFE0E, 0xFE0F: return isEmoji(before) || before.properties.isEmoji && after?.value == 0x20E3
        case 0x200C, 0x200D:
            guard let after else { return false }
            if joinsLetters(before), joinsLetters(after) { return true }
            return scalars[index].value == 0x200D && isEmoji(after)
                && (isEmoji(before) || before.value == 0xFE0F && index > 1 && isEmoji(scalars[index - 2]))
        default: return false
        }
    }

    // MARK: Letters that look like others

    /// The plain letters or digits in "é", "ﬃ", "𝐩" and "ⓟ". `nil` when there are none.
    private static func plain(_ scalar: Unicode.Scalar) -> [UInt8]? {
        switch scalar.value {
        case 0xC0..<0x2B9: return latin[Int(scalar.value) - 0xC0]
        case 0x370..<0x530: return lookalikes[scalar].map { [$0] } ?? nil
        case 0x530..<0x1D00, 0x1F1E6...0x1FAFF: return nil
        case let value where isOwnScript(value): return nil
        default: return decomposed(scalar)
        }
    }

    private static func decomposed(_ scalar: Unicode.Scalar) -> [UInt8]? {
        let parts = String(scalar).decomposedStringWithCompatibilityMapping.unicodeScalars
        // "™" is no "TM", and "½" no 12.
        guard parts.count == 1 || scalar.properties.isAlphabetic else { return nil }
        let plain = parts.filter { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType == .decimal) }
        return plain.isEmpty ? nil : plain.map { UInt8($0.value) }
    }

    private static let latin: [[UInt8]?] = {
        // These have a stroke and no accent that could be taken off.
        let others: [Unicode.Scalar: String] = [
            "ß": "ss", "ø": "o", "Ø": "O", "ł": "l", "Ł": "L", "đ": "d", "Đ": "D", "ð": "d", "ħ": "h", "ŧ": "t", "Ŧ": "T",
            "ı": "i", "ƿ": "w", "ɑ": "a", "ɡ": "g", "ɩ": "i", "ʀ": "r",
        ]
        return (0xC0..<0x2B9).map { value -> [UInt8]? in
            guard let scalar = Unicode.Scalar(UInt32(value)) else { return nil }
            return others[scalar].map { Array($0.utf8) } ?? decomposed(scalar)
        }
    }()

    /// Greek and Cyrillic letters that are drawn as Latin ones.
    private static let lookalikes: [Unicode.Scalar: UInt8] = Dictionary(uniqueKeysWithValues: zip(
        "аеорсухіјѕԁԝһгкптмвАВЕКМНОРСТУХІЈЅαεικνορτυχωςΑΒΕΖΗΙΚΜΝΟΡΤΥΧ".unicodeScalars,
        "aeopcyxijsdwhrkntmbABEKMHOPCTYXIJSaeiknoptuxwsABEZHIKMNOPTYX".utf8
    ))
}

/// Puts labels back together that a tab, a line break or something hidden cuts in two, and
/// leaves every other one where it is: "pa⇥ssword" is a password, "Name⇥Plan" are two words.
enum YapEditLearnSplitLabels {
    private static let labels: [UInt8: [[UInt8]]] = Dictionary(grouping: [
        "password", "passwd", "passcode", "passphrase", "authorization", "credentials", "verification",
        "bearer", "basic", "secret", "apikey", "api-key", "api_key", "token", "code", "codes",
        "pin", "otp", "totp", "pwd", "cvv", "cvc", "ssn",
    ].map { Array($0.utf8) }, by: { $0[0] })
    /// Nobody cuts one of these by accident, so what follows does not matter.
    private static let telling = Set([
        "password", "passwd", "passcode", "passphrase", "authorization", "credentials", "secret", "bearer",
    ].map { Array($0.utf8) })
    /// These may have more before them, as in "wifipassword".
    private static let longest = 8

    static func joined(_ bytes: [UInt8]) -> (bytes: [UInt8], isDisguised: Bool) {
        func isSplit(_ byte: UInt8) -> Bool { byte == YapEditLearnPlainText.tab || byte == YapEditLearnPlainText.newline || byte == YapEditLearnPlainText.hidden }
        func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) || byte == YapEditLearnPlainText.letter }
        // Where the characters are that split nothing.
        let places = bytes.indices.filter { !isSplit(bytes[$0]) }
        guard places.count < bytes.count else { return (bytes, false) }
        var isDropped = [Bool](repeating: false, count: bytes.count), isDisguised = false
        for start in places.indices {
            for label in labels[bytes[places[start]] | 0x20] ?? [] {
                let end = start + label.count
                guard end <= places.count, places[end - 1] - places[start] >= label.count,
                      label.indices.allSatisfy({ bytes[places[start + $0]] | 0x20 == label[$0] | 0x20 }) else { continue }
                let isStart = start == 0 || places[start] - places[start - 1] > 1 || !isLetter(bytes[places[start - 1]])
                let isEnd = end == places.count || places[end] - places[end - 1] > 1 || !isLetter(bytes[places[end]])
                guard isStart && isEnd || label.count >= longest else { continue }
                for place in places[start]...places[end - 1] where isSplit(bytes[place]) { isDropped[place] = true }
                // "Boarding pass" may end a line that "word count" follows.
                let cuts = (1..<label.count).filter { places[start + $0] - places[start + $0 - 1] > 1 }
                if telling.contains(label), !(cuts == [4] && label.starts(with: Array("pass".utf8))) { isDisguised = true }
            }
        }
        return (bytes.indices.filter { !isDropped[$0] }.map { bytes[$0] }, isDisguised)
    }
}

struct YapEditLearnScanner {
    /// A run of characters between spaces, colons and equals signs, or one of those signs.
    private struct Word {
        var range: Range<Int>
        /// Lowercased, without the punctuation around it. Empty when it is longer than any label.
        var text: String
        /// How many digits and letters are in it.
        var digits = 0
        var letters = 0
        var isSign = false
        var count: Int { digits + letters }
    }

    private let bytes: [UInt8]
    private var found: YapEditLearnSensitivity = []

    private init(_ bytes: [UInt8]) { self.bytes = bytes }

    static func scan(_ bytes: [UInt8]) -> YapEditLearnSensitivity {
        var scanner = YapEditLearnScanner(bytes)
        return scanner.run()
    }

    private mutating func run() -> YapEditLearnSensitivity {
        let words = words()
        lookAtChunks()
        lookAtNames()
        lookAtLabels(words)
        lookAtNumbers(words)
        lookAtSpokenAddresses(words)
        return found
    }

    // MARK: Characters

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    private static func isUpper(_ byte: UInt8) -> Bool { byte >= 0x41 && byte <= 0x5A }
    private static func isLower(_ byte: UInt8) -> Bool { byte >= 0x61 && byte <= 0x7A }
    private static func isLetter(_ byte: UInt8) -> Bool { isUpper(byte) || isLower(byte) || byte == YapEditLearnPlainText.letter }
    private static func isWordy(_ byte: UInt8) -> Bool { isDigit(byte) || isLetter(byte) }
    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == YapEditLearnPlainText.tab || byte == YapEditLearnPlainText.newline
    }
    private static func isSign(_ byte: UInt8) -> Bool { byte == UInt8(ascii: ":") || byte == UInt8(ascii: "=") }

    private func has(_ word: StaticString, at start: Int, in range: Range<Int>) -> Bool {
        let count = word.utf8CodeUnitCount
        guard start >= range.lowerBound, start + count <= range.upperBound else { return false }
        for offset in 0..<count where bytes[start + offset] != word.utf8Start[offset] { return false }
        return true
    }

    private func string(_ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self).lowercased()
    }

    private func words() -> [Word] {
        var words: [Word] = [], index = 0
        while index < bytes.count {
            if Self.isSpace(bytes[index]) { index += 1; continue }
            if Self.isSign(bytes[index]) {
                words.append(Word(range: index..<(index + 1), text: ":", isSign: true))
                index += 1
                continue
            }
            var word = Word(range: index..<index, text: ""), first = -1, last = -1
            while index < bytes.count, !Self.isSpace(bytes[index]), !Self.isSign(bytes[index]) {
                let byte = bytes[index]
                if Self.isWordy(byte) {
                    if first < 0 { first = index }
                    last = index
                    if Self.isDigit(byte) { word.digits += 1 } else { word.letters += 1 }
                }
                index += 1
            }
            guard first >= 0 else { continue }
            word.range = first..<(last + 1)
            if word.range.count <= 40 { word.text = string(word.range) }
            words.append(word)
        }
        return words
    }

    // MARK: Links, addresses and made-up passwords

    /// What stands between two spaces.
    private mutating func lookAtChunks() {
        var start = 0
        while start < bytes.count {
            if Self.isSpace(bytes[start]) { start += 1; continue }
            var end = start
            while end < bytes.count, !Self.isSpace(bytes[end]) { end += 1 }
            lookAt(chunk: start..<end)
            start = end
        }
    }

    private mutating func lookAt(chunk: Range<Int>) {
        var colon = -1, at = -1, dotAfterAt = false, scheme = -1, passwordColon = false, slash = -1
        for index in chunk {
            switch bytes[index] {
            case UInt8(ascii: ":"):
                if scheme < 0, has("://", at: index, in: chunk) { scheme = index } else if colon < 0 { colon = index }
            case UInt8(ascii: "@"):
                if at < 0, index > chunk.lowerBound, Self.isWordy(bytes[index - 1]), index + 1 < chunk.upperBound,
                   Self.isWordy(bytes[index + 1]) { at = index }
                // "https://me:…@host"
                if scheme >= 0, colon > scheme + 2, slash < 0 { passwordColon = true }
            case UInt8(ascii: "/"):
                if scheme < 0 || index > scheme + 2 { if slash < 0 { slash = index } }
            case UInt8(ascii: "."):
                if at >= 0 { dotAfterAt = true }
            default: break
            }
        }
        if passwordColon { found.insert(.credential) }
        if at >= 0, dotAfterAt { found.insert(.emailAddress) }
        if scheme >= 0 || isHost(chunk.lowerBound..<(slash < 0 ? chunk.upperBound : slash)) {
            found.insert(.link)
        } else if at < 0 || !dotAfterAt, mixesEverything(chunk) {
            found.insert(.credential)
        }
    }

    /// "example.com", "www.anything"
    private func isHost(_ range: Range<Int>) -> Bool {
        var end = range.upperBound, start = range.lowerBound
        while end > start, !Self.isWordy(bytes[end - 1]) { end -= 1 }
        while start < end, !Self.isWordy(bytes[start]) { start += 1 }
        let host = start..<end
        if host.count > 4, string(start..<(start + 4)) == "www." { return true }
        var dot = end
        while dot > start, end - dot < 8, bytes[dot - 1] != UInt8(ascii: ".") { dot -= 1 }
        guard dot > start + 1, bytes[dot - 1] == UInt8(ascii: "."), Self.isWordy(bytes[dot - 2]) else { return false }
        return Self.domains.contains(string(dot..<end))
    }

    private static let domains: Set<String> = [
        "com", "org", "net", "io", "co", "dev", "app", "ai", "edu", "gov", "me", "in", "uk", "de", "fr", "eu", "us",
        "ly", "gg", "xyz", "info", "biz", "sh", "so", "to", "tv", "cloud",
    ]

    /// Capitals, small letters, digits and symbols in one word: "P@ssw0rd".
    private func mixesEverything(_ chunk: Range<Int>) -> Bool {
        var start = chunk.lowerBound, end = chunk.upperBound
        while start < end, !Self.isWordy(bytes[start]) { start += 1 }
        while end > start, !Self.isWordy(bytes[end - 1]) { end -= 1 }
        guard (6...128).contains(end - start) else { return false }
        var upper = false, lower = false, digit = false, symbol = false
        for index in start..<end {
            let byte = bytes[index]
            if Self.isUpper(byte) { upper = true } else if Self.isLower(byte) { lower = true }
            else if Self.isDigit(byte) { digit = true }
            else if Self.symbols.contains(byte) { symbol = true }
        }
        return upper && lower && digit && symbol
    }

    private static let symbols = Set("!@#$%^&*+?~".utf8)

    // MARK: Keys and tokens

    /// Every run of letters, digits, "_" and "-".
    private mutating func lookAtNames() {
        var start = 0
        while start < bytes.count {
            func isInName(_ byte: UInt8) -> Bool {
                Self.isWordy(byte) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
            }
            guard isInName(bytes[start]) else { start += 1; continue }
            var end = start
            while end < bytes.count, isInName(bytes[end]) { end += 1 }
            if end - start >= 10, isKey(start..<end) || isOpaque(start..<end) { found.insert(.credential) }
            start = end
        }
    }

    private func isKey(_ name: Range<Int>) -> Bool {
        if has("-----BEGIN", at: name.lowerBound, in: name) { return true }
        for index in name where index == name.lowerBound || bytes[index - 1] == UInt8(ascii: "-") {
            for (prefix, rest) in Self.prefixes where has(prefix, at: index, in: name) {
                if name.upperBound - index - prefix.utf8CodeUnitCount >= rest { return true }
            }
        }
        return false
    }

    /// How the keys of well-known services begin, and how much has to follow.
    private static let prefixes: [(StaticString, Int)] = [
        ("ghp_", 16), ("gho_", 16), ("ghu_", 16), ("ghs_", 16), ("ghr_", 16), ("github_pat_", 16), ("glpat-", 12),
        ("npm_", 20), ("sk-", 16), ("sk_live_", 10), ("sk_test_", 10), ("rk_live_", 10), ("rk_test_", 10),
        ("whsec_", 12), ("AKIA", 12), ("ASIA", 12), ("AIza", 20), ("xoxa-", 8), ("xoxb-", 8), ("xoxp-", 8),
        ("xoxo-", 8), ("xoxr-", 8), ("xoxs-", 8), ("hf_", 20), ("dop_v1_", 16), ("eyJ", 12),
    ]

    /// A hash, or letters and digits in no order. "YapContinueFromMacChipEngine2" is neither.
    private func isOpaque(_ name: Range<Int>) -> Bool {
        guard name.count >= 20 else { return false }
        var digits = 0, changes = 0, isHex = true, wasDigit: Bool?, upper = false, lower = false
        for index in name {
            let byte = bytes[index]
            guard Self.isWordy(byte) else { continue }
            let isDigit = Self.isDigit(byte)
            if isDigit { digits += 1 }
            if let wasDigit, wasDigit != isDigit { changes += 1 }
            wasDigit = isDigit
            upper = upper || Self.isUpper(byte)
            lower = lower || Self.isLower(byte)
            if !isDigit, !(0x61...0x66).contains(byte | 0x20) { isHex = false }
        }
        if isHex { return digits >= 3 }
        // The passwords an iPhone makes up: "hubkiq-Pozsy5-tifxon".
        if name.count == 20, digits > 0, upper, lower, bytes[name.lowerBound + 6] == UInt8(ascii: "-"),
           bytes[name.lowerBound + 13] == UInt8(ascii: "-") { return true }
        return digits >= 3 && changes >= 4
    }

    // MARK: Labels

    static func isPasswordLabel(_ word: String) -> Bool {
        guard word.utf8.count >= 3, word.utf8.count <= 40 else { return false }
        if word == "pwd" || word.hasSuffix("_pwd") { return true }
        return ["password", "passwords", "passwd", "passcode", "passphrase"].contains(where: word.hasSuffix)
    }

    static let secretLabels: Set<String> = ["secret", "pin", "otp", "cvv", "cvc", "ssn", "credentials"]

    static func isKeyLabel(_ word: String) -> Bool {
        guard word.utf8.count >= 5, word.utf8.count <= 40 else { return false }
        return ["token", "secret", "apikey", "api_key", "api-key", "_key", "credentials", "authorization", "cookie"]
            .contains(where: word.hasSuffix)
    }

    /// How many words the label that starts here takes, and whether anything may be its value.
    private static func label(_ words: [Word], _ index: Int) -> (count: Int, isPassword: Bool)? {
        let word = words[index].text
        if isPasswordLabel(word) { return (1, true) }
        if index + 1 < words.count {
            let next = words[index + 1].text
            if word == "pass", ["word", "phrase", "code"].contains(next) { return (2, true) }
            if ["seed", "recovery", "secret", "backup"].contains(word), ["phrase", "words", "code"].contains(next) { return (2, true) }
            if ["api", "access", "secret", "private", "signing", "encryption", "license", "recovery"].contains(word),
               next == "key" { return (2, false) }
        }
        return isKeyLabel(word) ? (1, false) : nil
    }

    private static let joints: Set<String> = [
        ":", "is", "was", "are", "now", "still", "set", "to", "changed", "equals", "currently", "will", "be", "as",
    ]
    private static let fillers: Set<String> = ["for", "of", "on", "at", "in"]
    /// What people say of a password when they do not say it.
    private static let states: Set<String> = Set("""
        required optional expired incorrect invalid missing updated hidden forgotten protected wrong correct not too
        weak strong stored broken reset saved encrypted hashed fine ok okay ready managed unknown disabled enabled
        removed deleted revoked redacted pending unchanged never always being case-sensitive safe secure private
        rejected accepted empty null nil undefined string true false
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private mutating func lookAtLabels(_ words: [Word]) {
        for index in words.indices {
            if hasKeyAfterScheme(words, index) { found.insert(.credential) }
            guard let label = Self.label(words, index) else { continue }
            if label.isPassword, Self.isSaidBefore(words, index, label.count) { found.insert(.credential) }
            var next = index + label.count
            guard next < words.count else { continue }
            // "password hunter2"
            if label.isPassword, words[next].digits > 0, words[next].count >= 4 { found.insert(.credential) }
            // "the password for the guest wifi is …"
            if Self.fillers.contains(words[next].text) {
                let limit = min(words.count, next + 6)
                while next < limit, !Self.isFirstJoint(words[next].text) { next += 1 }
                guard next < limit else { continue }
            }
            var joints = 0, hasSign = false
            while next < words.count, joints < 5, Self.joints.contains(words[next].text) {
                hasSign = hasSign || words[next].isSign
                joints += 1
                next += 1
            }
            guard joints > 0, next < words.count else { continue }
            let value = words[next]
            if label.isPassword {
                if !Self.states.contains(value.text) { found.insert(.credential) }
            } else if !Self.states.contains(value.text) {
                // "Authorization: …" and "API key: …" are followed by one, whatever it looks like;
                // "token: …" may be about words.
                let word = words[index].text
                let least = word.hasSuffix("authorization") ? 1 : ["token", "cookie"].contains(word) ? 8 : 4
                if value.range.count >= 6 && value.digits > 0 || hasSign && value.range.count >= least {
                    found.insert(.credential)
                }
            }
        }
    }

    /// What stands before a key in a header.
    static let schemes: Set<String> = ["bearer", "basic", "digest", "token", "apikey", "api-key", "api_key", "x-api-key"]
    private static let headers: Set<String> = ["authorization", "proxy-authorization", "header", "headers"]
    /// "Bearer auth", "the bearer of", "basic setup"
    private static let notKeys: Set<String> = Set("""
        a an the of or and is are was for from in on to that this which with has have had auth authentication
        authorization header headers scheme flow type support refresh handling setup idea income
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// What else is said of a token, or is basic. Only for those two: "bearer plan" is a key.
    private static let ordinary: Set<String> = Set("""
        i we you he she it they these those there here what when where while if then than so because as at by into per via
        my your our his her its their no not only also just now still again too both each every all any some more less
        will would can could should must may might do does did it's isn't doesn't don't didn't won't can't wasn't that's
        works work worked working fails fail failed failing expires expire expiry expiration lasts leaked leaks looks seems
        needs need needed gets got goes comes stays makes means uses used using usage says
        limit limits count counts budget budgets rotation storage store validation verification lifetime cost costs price
        prices pricing management manager generation counting format size window bucket exchange request response error
        errors service provider server endpoint field name names list page screen
        example examples layout version test tests ideas info information knowledge structure concept concepts function
        functions functionality feature features plan plans question questions html css javascript python math english
        training tier stuff thing things step steps rule rules principles skills understanding overview design hygiene
        human needs access code app version email emails settings search ui text math form editor token-based read-only
        to-do drag-and-drop
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// What may stand between the label and the key: "basic auth …", "bearer token …".
    private static let namings: Set<String> = [
        "auth", "authentication", "token", "tokens", "key", "header", "value", "credential", "credentials",
    ]

    /// Whether this word and the ones before it announce a key, so that the next one may be it:
    /// "token", "api key", "basic auth", "my token is". `word` gives them lowercased, and nothing
    /// for a place before the first.
    static func announcesKey(_ index: Int, _ word: (Int) -> String) -> Bool {
        var last = index
        while last > 0, index - last < 3, ["is", "was", "equals"].contains(word(last)) { last -= 1 }
        func isLead(_ index: Int) -> Bool {
            YapEditLearnSensitivity.isKeyLead(word(index))
                || word(index) == "key" && ["api", "access", "secret", "private"].contains(word(index - 1))
        }
        return isLead(last) || namings.contains(word(last)) && isLead(last - 1)
    }

    /// "Bearer …" anywhere, whatever comes after it. "Basic", "token" and "API key" are ordinary
    /// words as well. There it has to look like a key, be in a header or alone on its line, or
    /// the label has to stand where a header has it and no sentence goes on like that.
    private func hasKeyAfterScheme(_ words: [Word], _ index: Int) -> Bool {
        let scheme = words[index].text
        var next = index + 1
        guard next < words.count else { return false }
        if scheme == "api", words[next].text == "key" { next += 1 } else {
            guard Self.schemes.contains(scheme) || Self.headers.contains(scheme) && scheme.hasSuffix("authorization") else { return false }
        }
        let isBearer = scheme == "bearer"
        let isNamed = next < words.count && Self.namings.contains(words[next].text)
        if isNamed { next += 1 }
        let first = next
        if isBearer {
            while next < words.count, next - first < 5, Self.joints.contains(words[next].text) { next += 1 }
        } else if next < words.count, words[next].isSign { next += 1 }
        let isJoined = next > first
        guard next < words.count, !words[next].isSign, !Self.notKeys.contains(words[next].text),
              !Self.states.contains(words[next].text) else { return false }
        // "The bearer token expires"
        if isBearer, !isNamed || isJoined { return true }
        if index == 0, next == words.count - 1, !isNamed, !isJoined { return true }
        if words[max(0, index - 4)..<index].contains(where: { Self.headers.contains($0.text) }), !isNamed, !isJoined { return true }
        if looksLikeKey(words[next]) || isPutTogether(words[next], hyphens: scheme != "basic") { return true }

        // Over the end of the line it is another matter.
        guard !gap(words, before: next).contains(YapEditLearnPlainText.newline) else { return false }
        let gap = gap(words, before: index)
        let isOnLine = index == 0 || gap.contains(YapEditLearnPlainText.newline)
        let isLast = next + 1 == words.count || self.gap(words, before: next + 1).contains(YapEditLearnPlainText.newline)
        if isOnLine, isLast, !isNamed { return true }
        // "Basic: fast and simple"
        guard !isJoined, !Self.ordinary.contains(words[next].text) else { return false }
        return isOnLine || Self.isUpper(bytes[words[index].range.lowerBound]) || words[index - 1].isSign
            || gap.contains { !Self.isSpace($0) && $0 != UInt8(ascii: ",") && $0 != UInt8(ascii: "-") }
    }

    /// What stands between a word and the one before it.
    private func gap(_ words: [Word], before index: Int) -> ArraySlice<UInt8> {
        bytes[(index > 0 ? words[index - 1].range.upperBound : 0)..<words[index].range.lowerBound]
    }

    /// "abc+def", "abc=def" and "abc-def". A "basic drag-and-drop" is no key.
    private func isPutTogether(_ word: Word, hyphens: Bool) -> Bool {
        // A key that is longer looks like one anyway.
        let end = min(bytes.count - 1, word.range.lowerBound + 64)
        var index = word.range.lowerBound + 1
        while index < end, !Self.isSpace(bytes[index]) {
            let isJoint = "+=".utf8.contains(bytes[index]) || hyphens && "-_".utf8.contains(bytes[index])
            if isJoint, Self.isWordy(bytes[index - 1]), Self.isWordy(bytes[index + 1]) { return true }
            index += 1
        }
        return false
    }

    /// Digits, "=" at the end, or capitals where no name has them: "dXNlcjpwYXNz".
    private func looksLikeKey(_ word: Word) -> Bool {
        let range = word.range
        guard range.count >= 8 else { return false }
        if word.digits > 0 || range.upperBound < bytes.count && bytes[range.upperBound] == UInt8(ascii: "=") { return true }
        return range.dropLast(2).contains {
            Self.isLower(bytes[$0]) && Self.isUpper(bytes[$0 + 1]) && Self.isUpper(bytes[$0 + 2])
        }
    }

    private static let owners: Set<String> = ["my", "the", "your", "our", "his", "her", "their", "its", "a"]
    /// What stands before "is the password" and is not one.
    private static let notValues: Set<String> = [
        "what", "this", "that", "it", "here", "there", "where", "which", "who", "how", "when", "same", "well", "such", "far",
        "long", "soon", "problem", "issue", "question", "thing", "bug", "and", "or", "but", "not",
    ]
    /// "The password field" is about a screen.
    private static let screens: Set<String> = [
        "field", "fields", "page", "screen", "reset", "form", "box", "prompt", "manager", "flow", "policy", "button",
    ]

    /// "Swordfish is the wifi password", "use swordfish as my password"
    private static func isSaidBefore(_ words: [Word], _ index: Int, _ count: Int) -> Bool {
        if index + count < words.count, screens.contains(words[index + count].text) { return false }
        for joint in stride(from: index - 1, through: max(1, index - 5), by: -1)
        where ["is", "was", "as", ":"].contains(words[joint].text) {
            let isOwned = joint + 1 == index || owners.contains(words[joint + 1].text)
            return isOwned && !words[joint - 1].isSign && !notValues.contains(words[joint - 1].text)
        }
        return false
    }

    private static func isFirstJoint(_ word: String) -> Bool { word == ":" || word == "is" || word == "was" }

    // MARK: Numbers

    private static let codeLabels: Set<String> = [
        "otp", "otps", "totp", "2fa", "mfa", "pin", "code", "codes", "passcode", "verification", "verify",
        "authenticator", "cvv", "cvc", "ssn",
    ]
    private static let spokenDigits: Set<String> = [
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    ]
    /// How far a number may be from the word that says what it is.
    private static let reach = 6

    private mutating func lookAtNumbers(_ words: [Word]) {
        // Written: "4111 1111 1111 1111", "(415) 555-1234".
        var digits = 0, gap = 0
        func size(_ count: Int) -> YapEditLearnSensitivity { count >= 13 ? .cardNumber : count >= 7 ? .phoneNumber : [] }
        for byte in bytes {
            if Self.isDigit(byte) {
                digits += 1
                gap = 0
            } else {
                gap += 1
                if gap > 3 || Self.isLetter(byte) || !(Self.isSpace(byte) || "-.()+".utf8.contains(byte)) {
                    found.formUnion(size(digits))
                    digits = 0
                }
            }
        }
        found.formUnion(size(digits))

        // Said: "four one five …". And the places where there may be a one-time code.
        var labelBefore = -1_000
        /// The first words of numbers that no label came before.
        var waiting = -1_000
        var run = 0
        for index in words.indices {
            let word = words[index]
            if word.isSign { continue }
            if Self.codeLabels.contains(word.text) {
                labelBefore = index
                if index - waiting <= Self.reach { found.insert(.oneTimeCode) }
            }
            let isSpoken = Self.spokenDigits.contains(word.text)
            if isSpoken || word.digits > 0 && word.letters == 0 { run += isSpoken ? 1 : word.digits } else { run = 0 }
            found.formUnion(size(run))
            // "482910", "482 910", "G-482910", "A7X9K2" and "four eight two nine"; a CVV has three.
            let isCode = (4...8).contains(run) || (4...8).contains(word.digits)
                || word.digits >= 2 && word.letters > 0 && (5...8).contains(word.range.count)
                || word.digits == 3 && labelBefore >= 0 && ["cvv", "cvc"].contains(words[labelBefore].text)
            // "OTP482910"
            if (4...8).contains(word.digits), word.letters > 0,
               Self.codeLabels.contains(String(word.text.prefix { !$0.isNumber })) { found.insert(.oneTimeCode) }
            guard isCode else { continue }
            if index - labelBefore <= Self.reach { found.insert(.oneTimeCode) }
            waiting = index
            // Nothing but a number.
            if words.count <= 2, (4...8).contains(run) { found.insert(.oneTimeCode) }
        }
    }

    /// "raj at example dot com"
    private mutating func lookAtSpokenAddresses(_ words: [Word]) {
        for index in words.indices.dropFirst().dropLast()
        where words[index].text == "dot" && Self.domains.contains(words[index + 1].text) {
            found.insert(.link)
            if (max(0, index - 4)..<index).contains(where: { words[$0].text == "at" }) { found.insert(.emailAddress) }
        }
    }
}
