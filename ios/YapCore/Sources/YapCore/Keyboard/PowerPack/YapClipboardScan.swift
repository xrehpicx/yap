import Foundation

/// A copied text as `YapClipboardSafety` looks at it: in plain bytes, so that one pass over
/// them is quick, and with everything that can be written in several ways written in one.
///
/// Every run of spaces is one space, or one newline where there is one in it. Full-width
/// letters and signs are plain ones, digits of every script are 0 to 9, and dashes are "-".
/// No part takes longer than in proportion to the length of the text.
struct YapClipboardScan {
    enum Invisibles {
        case removed, spaces
    }

    private static let space = UInt8(ascii: " ")
    private static let newline = UInt8(ascii: "\n")
    private static let dash = UInt8(ascii: "-")
    /// Any letter, and any other character, that is not in ASCII.
    private static let otherLetter: UInt8 = 0x80
    private static let otherCharacter: UInt8 = 0x81

    /// Without spaces at either end.
    let bytes: [UInt8]
    private let lowered: [UInt8]

    /// A text in these bytes, before its spaces are made one. What cannot be seen is a zero.
    struct Source {
        fileprivate(set) var bytes: [UInt8] = []
        fileprivate(set) var hasInvisibles = false

        init(_ text: String) {
            var text = text
            var hasInvisibles = false
            text.withUTF8 { source in
                // No character takes more bytes here than it did there.
                bytes = [UInt8](unsafeUninitializedCapacity: source.count) { target, count in
                    var index = 0
                    while index < source.count {
                        let byte = source[index]
                        if byte >= 0x20, byte < 0x7F {
                            target[count] = byte
                            index += 1
                        } else {
                            let (scalar, length) = YapClipboardScan.scalar(in: source, at: index)
                            index += length
                            switch YapClipboardScan.kind(of: scalar) {
                            case .plain(let byte), .space(let byte): target[count] = byte
                            case .invisible:
                                target[count] = 0
                                hasInvisibles = true
                            }
                        }
                        count += 1
                    }
                }
            }
            self.hasInvisibles = hasInvisibles
        }
    }

    init(_ source: Source, invisibles: Invisibles) {
        let bytes = [UInt8](unsafeUninitializedCapacity: source.bytes.count) { target, count in
            for var byte in source.bytes {
                if byte == 0 {
                    if invisibles == .removed { continue }
                    byte = Self.space
                }
                if Self.isSpace(byte) {
                    guard count > 0 else { continue }
                    if Self.isSpace(target[count - 1]) {
                        if byte == Self.newline { target[count - 1] = byte }
                        continue
                    }
                }
                target[count] = byte
                count += 1
            }
            if count > 0, Self.isSpace(target[count - 1]) { count -= 1 }
        }
        self.bytes = bytes
        lowered = bytes.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }
    }

    /// The character that begins at `index`, and how many bytes it has. A string's own bytes
    /// are always whole characters.
    private static func scalar(in source: UnsafeBufferPointer<UInt8>, at index: Int) -> (Unicode.Scalar, Int) {
        let first = UInt32(source[index])
        let length = first < 0x80 ? 1 : first < 0xE0 ? 2 : first < 0xF0 ? 3 : 4
        guard length > 1, index + length <= source.count else { return (Unicode.Scalar(UInt8(first & 0x7F)), 1) }
        var value = first & (0x7F >> UInt32(length))
        for offset in 1..<length { value = value << 6 | UInt32(source[index + offset] & 0x3F) }
        return (Unicode.Scalar(value) ?? "\u{FFFD}", length)
    }

    var skipReason: YapClipboardSkipReason? {
        if bytes.isEmpty { return .empty }
        let groups = digitGroups()
        if isOneTimeCode(groups) { return .oneTimeCode }
        if containsCardNumber(groups) { return .cardNumber }
        if containsKey || containsLabelledSecret || containsBearerToken { return .secret }
        return nil
    }

    // MARK: Characters

    enum Kind: Equatable {
        case plain(UInt8)
        /// A space or a newline.
        case space(UInt8)
        case invisible
    }

    static func kind(of scalar: Unicode.Scalar) -> Kind {
        let value = scalar.value
        switch value {
        case 0x21...0x7E: return .plain(UInt8(value))
        case 0x20, 0x09, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return .space(space)
        case 0x0A, 0x0D: return .space(newline)
        // Controls, among them the vertical tab, the form feed and NEL, and what has no
        // width or no shape.
        case 0...0x1F, 0x7F...0x9F, 0xAD, 0x34F, 0x600...0x605, 0x61C, 0x6DD, 0x70F, 0x890, 0x891, 0x8E2,
             0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F,
             0x2800, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB, 0x110BD, 0x110CD, 0x13430...0x1343F,
             0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF:
            return .invisible
        case 0x2010...0x2015, 0x2212, 0xFE58, 0xFE63: return .plain(dash)
        case 0x2236, 0xA789, 0xFE55: return .plain(UInt8(ascii: ":"))
        case 0xFF01...0xFF5E: return .plain(UInt8(value - 0xFF01 + 0x21))
        case 0x1F000..<0x1FBF0: return .plain(otherCharacter)
        // Where the scripts with digits of their own are: the others are not asked.
        case 0x660..<0x2000, 0xA620..<0xAC00, 0x10000...:
            // The last zero that is not after it.
            var low = 0
            var high = zeros.count
            while low < high {
                let middle = (low + high) / 2
                if zeros[middle] <= value { low = middle + 1 } else { high = middle }
            }
            guard low > 0, value - zeros[low - 1] < 10 else { return .plain(otherLetter) }
            return .plain(0x30 + UInt8(value - zeros[low - 1]))
        case 0xC0..<0x660, 0x3040..<0xD800: return .plain(otherLetter)
        default: return .plain(otherCharacter)
        }
    }

    /// The zero of every script with digits of its own, in order; 1 to 9 follow each. Unicode
    /// knows them too, and takes several times as long to say.
    private static let zeros: [UInt32] = [
        0x660, 0x6F0, 0x7C0, 0x966, 0x9E6, 0xA66, 0xAE6, 0xB66, 0xBE6, 0xC66, 0xCE6, 0xD66, 0xDE6, 0xE50,
        0xED0, 0xF20, 0x1040, 0x1090, 0x17E0, 0x1810, 0x1946, 0x19D0, 0x1A80, 0x1A90, 0x1B50, 0x1BB0,
        0x1C40, 0x1C50, 0xA620, 0xA8D0, 0xA900, 0xA9D0, 0xA9F0, 0xAA50, 0xABF0, 0x104A0, 0x10D30, 0x10D40,
        0x11066, 0x110F0, 0x11136, 0x111D0, 0x112F0, 0x11450, 0x114D0, 0x11650, 0x116C0, 0x116D0, 0x116DA,
        0x11730, 0x118E0, 0x11950, 0x11BF0, 0x11C50, 0x11D50, 0x11DA0, 0x11DE0, 0x11F50, 0x16130, 0x16A60,
        0x16AC0, 0x16B50, 0x16D70, 0x1CCF0, 0x1D7CE, 0x1D7D8, 0x1D7E2, 0x1D7EC, 0x1D7F6, 0x1E140, 0x1E2F0,
        0x1E4F0, 0x1E5F1, 0x1E950, 0x1FBF0
    ]

    private static func isSpace(_ byte: UInt8) -> Bool { byte == space || byte == newline }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }

    /// Whether a word can begin or end between two bytes.
    private func isEdge(_ index: Int) -> Bool {
        guard index > 0, index < bytes.count else { return true }
        func isWord(_ byte: UInt8) -> Bool { Self.isLetter(byte) || Self.isDigit(byte) }
        return !isWord(bytes[index - 1]) || !isWord(bytes[index])
    }

    private func has(_ word: [UInt8], at index: Int, in text: [UInt8]) -> Bool {
        guard index >= 0, index + word.count <= text.count else { return false }
        for offset in word.indices where text[index + offset] != word[offset] { return false }
        return true
    }

    // MARK: Digits

    /// Digits next to each other. Groups with one space or dash between them are in one run.
    private struct Group {
        var start: Int
        var end: Int
        var run: Int
        var count: Int { end - start }
    }

    private func digitGroups() -> [Group] {
        var groups: [Group] = []
        var index = 0
        while index < bytes.count {
            guard Self.isDigit(bytes[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, Self.isDigit(bytes[index]) { index += 1 }
            var run = 0
            if let last = groups.last {
                let isNext = last.end == start - 1 && [Self.space, Self.dash].contains(bytes[last.end])
                run = isNext ? last.run : last.run + 1
            }
            groups.append(Group(start: start, end: index, run: run))
        }
        return groups
    }

    /// Words a message with a code in it has.
    private static let codeWords = [
        "verification code", "security code", "login code", "sign-in code", "access code", "confirmation code",
        "authentication code", "one-time", "one time", "passcode", "otp", "2fa", "your code", "code is", "pin is"
    ].map { Array($0.utf8) }

    /// 4 to 8 digits on their own, also as "123 456", "123-456" and "G-123456", or in a
    /// message that says it carries a code.
    private func isOneTimeCode(_ groups: [Group]) -> Bool {
        guard !groups.isEmpty, bytes.count <= 400 else { return false }
        if bytes.count <= 24, isPlainCode { return true }
        let hasCode = groups.indices.contains { index in
            let count = groups[index].count
            if (4...8).contains(count) { return true }
            // "123 456", and nothing before or after it.
            guard count == 3, index + 1 < groups.count, groups[index + 1].count == 3 else { return false }
            let run = groups[index].run
            return groups[index + 1].run == run && (index == 0 || groups[index - 1].run != run)
                && (index + 2 == groups.count || groups[index + 2].run != run)
        }
        guard hasCode else { return false }
        return Self.codeWords.contains { word in
            // As a whole word: "otp" is not in "hotplate". The code may follow at once.
            lowered.indices.contains { index in
                guard has(word, at: index, in: lowered), isEdge(index) else { return false }
                let end = index + word.count
                return end == bytes.count || !Self.isLetter(bytes[end])
            }
        }
    }

    private var isPlainCode: Bool {
        var digits = 0
        var letters = 0
        for byte in bytes {
            if Self.isDigit(byte) {
                digits += 1
            } else if digits == 0, letters < 3, Self.isLetter(byte) || byte == Self.otherLetter {
                letters += 1
            } else if byte != Self.space, byte != Self.dash {
                return false
            }
        }
        // "G-123456" is a code; "May 2026" is not, and has no dash.
        return (4...8).contains(digits) && (letters == 0 || bytes.contains(Self.dash))
    }

    /// 13 to 19 digits anywhere in the text, in one piece or grouped as cards are, that add
    /// up as a card number does. Card numbers begin with 2 to 6: a time in milliseconds, 13
    /// digits as well, begins with 1.
    private func containsCardNumber(_ groups: [Group]) -> Bool {
        for first in groups.indices where (0x32...0x36).contains(bytes[groups[first].start]) {
            func count(_ offset: Int) -> Int {
                let index = first + offset
                return index < groups.count && groups[index].run == groups[first].run ? groups[index].count : 0
            }
            func isCard(_ size: Int) -> Bool {
                passesLuhn(groups[first].start..<groups[first + size - 1].end)
            }
            if (13...19).contains(count(0)), isCard(1) { return true }
            guard count(0) == 4 else { continue }
            // American Express, and Diners Club.
            if count(1) == 6, count(2) == 5 || count(2) == 4, isCard(3) { return true }
            guard count(1) == 4, count(2) == 4, (1...4).contains(count(3)) else { continue }
            if isCard(4) { return true }
            if count(3) == 4, (1...3).contains(count(4)), isCard(5) { return true }
        }
        return false
    }

    /// `YapClipboardSafety.passesLuhn` of the digits in a part of the text, without a list
    /// of them.
    private func passesLuhn(_ part: Range<Int>) -> Bool {
        var sum = 0
        var isDoubled = false
        for index in part.reversed() where Self.isDigit(bytes[index]) {
            let digit = Int(bytes[index]) - 0x30
            sum += isDoubled ? (digit > 4 ? digit * 2 - 9 : digit * 2) : digit
            isDoubled.toggle()
        }
        return sum.isMultiple(of: 10) && sum > 0
    }

    // MARK: Keys

    /// How a key begins, and how much has to follow for it to be one.
    private static let keyPrefixes: [(prefix: [UInt8], minimum: Int)] = [
        ("sk_live_", 4), ("sk_test_", 4), ("rk_live_", 4), ("whsec_", 8),
        ("ghp_", 4), ("gho_", 4), ("ghu_", 4), ("ghs_", 4), ("ghr_", 4), ("github_pat_", 4), ("glpat-", 4),
        ("xoxb-", 4), ("xoxp-", 4), ("xoxa-", 4), ("xoxr-", 4), ("xoxs-", 4), ("xapp-", 4),
        ("AKIA", 16), ("ASIA", 16), ("AIza", 30), ("npm_", 20), ("hf_", 20), ("eyJ", 8)
    ].map { (Array($0.0.utf8), $0.1) }
    private static let keyStart = Array("sk-".utf8)
    private static let privateKey = Array("-----BEGIN".utf8)
    private static let codeSetup = Array("otpauth://".utf8)

    private var containsKey: Bool {
        var index = 0
        while index < bytes.count {
            // Keys are ASCII, and each begins where a word does.
            guard Self.isKeyByte(bytes[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, Self.isKeyByte(bytes[index]) {
                if bytes[index] == Self.dash, has(Self.privateKey, at: index, in: bytes) { return true }
                if lowered[index] == Self.codeSetup[0], has(Self.codeSetup, at: index, in: lowered) { return true }
                index += 1
            }
            if isKey(start, index) { return true }
        }
        return false
    }

    private func isKey(_ start: Int, _ end: Int) -> Bool {
        let count = end - start
        guard count >= 7 else { return false }
        for (prefix, minimum) in Self.keyPrefixes
        where count >= prefix.count + minimum && has(prefix, at: start, in: bytes) {
            return true
        }
        // "sk-learn" is a word; "sk-" with a digit in it or a good deal after it is a key.
        guard has(Self.keyStart, at: start, in: bytes) else { return false }
        return count >= 19 || bytes[(start + 3)..<end].contains(where: Self.isDigit)
    }

    private static func isKeyByte(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte) || byte == dash || byte == UInt8(ascii: "_")
    }

    // MARK: Labelled Secrets

    /// What a secret is called, without the spaces, dashes and underscores there may be in
    /// it. They may end a longer name, "DB_PASSWORD" or "x-api-key". By their last letter.
    private static let labels = Label.byLastLetter([
        "password", "passwords", "passwd", "passphrase", "passcode", "passcodes", "secret", "secrets", "token",
        "credential", "credentials", "apikey", "apikeys", "accesskey", "secretkey", "privatekey", "encryptionkey",
        "signingkey", "recoverykey", "recoverycode", "recoverycodes", "recoveryphrase", "seedphrase", "backupcode",
        "backupcodes", "securitycode", "verificationcode", "authorization"
    ])
    /// Those that end other words, "spin" and "compass", and so have to be a whole one.
    private static let shortLabels = Label.byLastLetter([
        "pass", "pwd", "pin", "otp", "totp", "cvv", "cvc", "2fa", "mfa", "bearer"
    ])

    private static let token = Letters("token")

    /// The last letters of a name, up to as many as the longest label has: eight to a number,
    /// so that a label is compared in one step.
    private struct Letters: Equatable {
        static let maximumCount = 16

        var last: UInt64 = 0
        var before: UInt64 = 0
        var count = 0

        init() {}

        init(_ word: String) {
            for letter in word.utf8.reversed() { prepend(letter) }
            assert(count == word.utf8.count)
        }

        mutating func prepend(_ letter: UInt8) {
            if count < 8 {
                last |= UInt64(letter) << UInt64(count * 8)
            } else if count < Self.maximumCount {
                before |= UInt64(letter) << UInt64((count - 8) * 8)
            }
            count += 1
        }
    }

    private struct Label {
        let letters: Letters
        private let lastMask: UInt64
        private let beforeMask: UInt64

        init(_ word: String) {
            letters = Letters(word)
            lastMask = letters.count >= 8 ? .max : (1 << UInt64(letters.count * 8)) - 1
            beforeMask = letters.count >= 16 ? .max : letters.count <= 8 ? 0 : (1 << UInt64((letters.count - 8) * 8)) - 1
        }

        /// Whether `name` ends with it.
        func ends(_ name: Letters) -> Bool {
            name.last & lastMask == letters.last && name.before & beforeMask == letters.before
        }

        static func byLastLetter(_ words: [String]) -> [[Label]] {
            var table = [[Label]](repeating: [], count: 26)
            for word in words { table[Int(word.utf8.last!) - 0x61].append(Label(word)) }
            return table
        }
    }

    /// "password: abc123", "DB_PASSWORD=" with the value a few lines down, and
    /// `"api_key": "…"`. Anything after the sign is a value.
    ///
    /// Looks back from each ":" and "=", and never past the one before it, so no byte is
    /// looked at for more than one of them.
    private var containsLabelledSecret: Bool {
        var nameStart = 0
        // The last byte is no space, and nothing can follow it.
        for index in bytes.indices.dropLast() where bytes[index] == 0x3A || bytes[index] == 0x3D {
            defer { nameStart = index + 1 }
            // The shortest names have three letters.
            guard index - nameStart >= 3 else { continue }
            var end = index
            while end > 0, Self.closesName(bytes[end - 1]) { end -= 1 }
            if endsWithLabel(end) { return true }
        }
        return false
    }

    /// Whether the name that ends at `end` is that of a secret, or has one and more after
    /// it: "password2", "DB_PASSWORD_PROD".
    private func endsWithLabel(_ nameEnd: Int) -> Bool {
        var end = nameEnd
        // Until a word was passed over.
        var isWhole = true
        while true {
            // Not the time in "token 10:30": a space ends the name.
            while end > 0, Self.isDigit(bytes[end - 1]) || Self.joinsName(bytes[end - 1]) { end -= 1 }
            guard end > 0, Self.isLetter(bytes[end - 1]) else { return false }
            var wordStart = end
            while wordStart > 0, Self.isLetter(bytes[wordStart - 1]) { wordStart -= 1 }
            defer { (end, isWhole) = (wordStart, false) }
            // The last word of a label has three letters or more, but in "2FA".
            guard isWhole || end - wordStart >= 3 else { continue }
            let letter = Int(lowered[end - 1]) - 0x61
            let name = letters(before: end)
            // "token_count" is no secret.
            for label in Self.labels[letter] where label.ends(name) && (isWhole || label.letters != Self.token) {
                return true
            }
            if isWhole {
                for label in Self.shortLabels[letter]
                where label.ends(name) && beginsName(start(of: label.letters.count, endingAt: end)) {
                    return true
                }
            }
        }
    }

    /// What can stand between a name and its sign: `"password" :`, `**Password**:`.
    private static func closesName(_ byte: UInt8) -> Bool {
        switch byte {
        case space, newline, UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`"), UInt8(ascii: "*"),
             UInt8(ascii: "\\"), UInt8(ascii: ")"), UInt8(ascii: "]"): return true
        default: return false
        }
    }

    private static func joinsName(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "_") || byte == dash || byte == UInt8(ascii: ".")
    }

    /// The letters that end at `end`, also those with spaces, dashes and the like between.
    private func letters(before end: Int) -> Letters {
        var letters = Letters()
        var index = end
        while index > 0, letters.count < Letters.maximumCount {
            let byte = lowered[index - 1]
            // Digits too: "2fa".
            if Self.isLetter(byte) || Self.isDigit(byte) {
                letters.prepend(byte)
            } else if byte != Self.space, !Self.joinsName(byte) {
                break
            }
            index -= 1
        }
        return letters
    }

    /// Where the last `count` letters before `end` begin, counted as `letters(before:)` does.
    private func start(of count: Int, endingAt end: Int) -> Int {
        var index = end
        var left = count
        while left > 0, index > 0 {
            index -= 1
            if bytes[index] != Self.space, !Self.joinsName(bytes[index]) { left -= 1 }
        }
        return index
    }

    /// Also "Pass" in "dbPass".
    private func beginsName(_ index: Int) -> Bool {
        isEdge(index) || (bytes[index] != lowered[index] && bytes[index - 1] == lowered[index - 1])
    }

    private static let bearer = Array("bearer".utf8)
    /// What follows "bearer" where it is a word and not the name of a token.
    private static let wordsAfterBearer = Set([
        "of", "is", "was", "has", "shall", "will", "may", "must", "can", "and", "or", "in", "on", "to", "with", "who",
        "bond", "bonds", "share", "shares", "cheque", "cheques", "token", "tokens", "auth", "authentication"
    ].map { Array($0.utf8)[...] })

    /// "Bearer" in any case, and a token of any length.
    private var containsBearerToken: Bool {
        for index in lowered.indices where lowered[index] == Self.bearer[0] && has(Self.bearer, at: index, in: lowered) {
            let end = index + Self.bearer.count
            // Nothing but one space is between them: there are no longer runs.
            guard isEdge(index), end + 1 < lowered.count, Self.isSpace(lowered[end]) else { continue }
            // The longest of the words has 14 letters.
            let next = lowered[(end + 1)...].prefix(15).prefix { $0 >= 0x61 && $0 <= 0x7A }
            let isWord = end + 1 + next.count == lowered.count || !Self.continuesToken(lowered[end + 1 + next.count])
            if !(isWord && Self.wordsAfterBearer.contains(next)) { return true }
        }
        return false
    }

    /// Where "of" is only how a token begins: "of-3f", "of_x" and "of9".
    private static func continuesToken(_ byte: UInt8) -> Bool {
        isKeyByte(byte) || [UInt8(ascii: "~"), UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "=")].contains(byte)
    }
}
