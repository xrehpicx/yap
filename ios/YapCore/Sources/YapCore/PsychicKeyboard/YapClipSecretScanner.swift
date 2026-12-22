import Foundation

// Is there a password, key or token anywhere in a clip? One walk over the bytes finds the
// places worth a closer look: a word that ends, or a ":" or "=" that may follow a label. Only
// those few words are ever compared with a regular expression, one short word at a time.
//
// Clips come from anywhere, so the time has to grow with the length and nothing else. Two
// rules keep it that way. What is read forward or back from one place ends where the next
// place begins. And only so many words get the closer look: a clip with more suspicious words
// than that counts as secret, like one that is too long to read.
//
// It is a class over contiguous arrays, and compares bytes with numbers in the busiest places,
// because a debug build is several times slower with a struct, an `Array` or `UInt8(ascii:)`.

final class YapClipSecretScanner {
    /// - Parameter text: no longer than `YapCollageItem.maximumBytes`. The caller checks.
    static func findsSecret(in text: String) -> Bool {
        readings(of: text).contains { YapClipSecretScanner($0).run() }
    }

    /// How many suspicious words may turn out harmless before the rest is not worth the time.
    static let maximumCloserLooks = 48

    private let bytes: ContiguousArray<UInt8>
    private let count: Int
    private let kinds = YapClipSecretScanner.kinds
    private var closerLooks = 0
    /// Labels are looked for back to here, so no part is read twice.
    private var afterLastSeparator = 0
    private var lastWord = 0..<0
    /// The end of the "for" in "Password for the wifi", until its line ends.
    private var afterPasswordFor = -1
    private var passwordFor = Label.password

    private init(_ bytes: ContiguousArray<UInt8>) {
        self.bytes = bytes
        count = bytes.count
    }

    // MARK: Bytes

    private static let lower: UInt8 = 1, upper: UInt8 = 2, digit: UInt8 = 4, symbol: UInt8 = 8
    private static let space: UInt8 = 16, newline: UInt8 = 32, dashOrLine: UInt8 = 64, separator: UInt8 = 128
    private static let alphanumeric = lower | upper | digit
    /// Letters, digits, "_" and "-".
    private static let inName = alphanumeric | dashOrLine

    private static let kinds = ContiguousArray((0..<256).map { value -> UInt8 in
        switch UInt8(value) {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return lower
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return upper
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return digit
        case 0x0A...0x0D: return space | newline
        case 0x09, 0x20: return space
        case UInt8(ascii: "-"), UInt8(ascii: "_"): return dashOrLine
        case UInt8(ascii: ":"): return separator
        case UInt8(ascii: "="): return separator | symbol
        // Accented, Greek and Cyrillic letters may be either; the closer look can tell.
        case 0xC3...0xD4: return lower | upper
        case let byte where "!@#$%^&*+?~|<>{}[]".utf8.contains(byte): return symbol
        default: return 0
        }
    })

    /// Stand-ins for a character nobody can see, and for a line break that is not "\n" or "\r".
    private static let hidden: UInt8 = 0x00, oddBreak: UInt8 = 0x0B

    /// The ways to read the text: one for nearly every clip, and at most three. A character
    /// nobody can see may split a label ("Pass·word:") or hold two words apart ("id·ghp_…"),
    /// so a clip that has any is read without them and with a space for each.
    private static func readings(of text: String) -> [ContiguousArray<UInt8>] {
        let (plain, hasHidden, hasOddBreak) = plain(text)
        guard hasHidden || hasOddBreak else { return [plain] }
        var without = ContiguousArray<UInt8>(), apart = without, joined = without
        without.reserveCapacity(plain.count)
        apart.reserveCapacity(plain.count)
        if hasOddBreak { joined.reserveCapacity(plain.count) }
        for byte in plain {
            if byte == hidden {
                apart.append(0x20)
            } else if byte == oddBreak {
                without.append(0x20)
                apart.append(0x0A)
            } else {
                without.append(byte)
                apart.append(byte)
                if hasOddBreak { joined.append(byte) }
            }
        }
        return hasOddBreak ? [without, apart, joined] : [without, apart]
    }

    /// Every byte that is not plain ASCII text: control characters other than a tab and the
    /// usual line breaks, and the parts of longer characters.
    private static let isOdd = ContiguousArray((0..<256).map { $0 < 0x20 ? ![0x09, 0x0A, 0x0D].contains($0) : $0 >= 0x7F })

    /// The text with every kind of space, quote and full-width sign as its plain one, and
    /// with `hidden` and `oddBreak` for what those stand for.
    private static func plain(_ text: String) -> (plain: ContiguousArray<UInt8>, hasHidden: Bool, hasOddBreak: Bool) {
        let raw = ContiguousArray(text.utf8), isOdd = isOdd
        var index = 0
        while index < raw.count, !isOdd[Int(raw[index])] { index += 1 }
        if index == raw.count { return (raw, false, false) }
        var plain = ContiguousArray(raw[..<index]), hasHidden = false, hasOddBreak = false
        plain.reserveCapacity(raw.count)
        func mark(_ stand: UInt8) {
            plain.append(stand)
            if stand == hidden { hasHidden = true } else { hasOddBreak = true }
        }
        while index < raw.count {
            let byte = raw[index]
            if byte < 0x80 {
                if !isOdd[Int(byte)] { plain.append(byte) } else { mark(byte == 0x0B || byte == 0x0C ? oddBreak : hidden) }
                index += 1
                continue
            }
            // A Swift string is always whole UTF-8.
            let length = byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
            let end = min(index + length, raw.count)
            var value = UInt32(byte) & (0xFF >> UInt32(length + 1))
            for next in (index + 1)..<end { value = value << 6 | UInt32(raw[next] & 0x3F) }
            switch value {
            case 0x85: mark(oddBreak)
            case 0x80...0x9F, 0xAD: mark(hidden)
            // The last one is the empty Braille cell.
            case 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000, 0x2800: plain.append(0x20)
            case 0x2028, 0x2029: plain.append(0x0A)
            case 0xAB, 0xBB, 0x201C...0x201F: plain.append(UInt8(ascii: "\""))
            case 0x2B9...0x2BC, 0x2018...0x201B, 0x2032: plain.append(UInt8(ascii: "'"))
            // "••••••••" hides a password.
            case 0x2022, 0x25CF: plain.append(UInt8(ascii: "*"))
            case 0xFF01...0xFF5E: plain.append(UInt8(value - 0xFEE0))
            default:
                if isHidden(value) { mark(hidden) } else { plain.append(contentsOf: raw[index..<end]) }
            }
            index = end
        }
        return (plain, hasHidden, hasOddBreak)
    }

    /// Whether nobody can see this character: joiners, direction marks, variation selectors.
    private static func isHidden(_ value: UInt32) -> Bool {
        switch value {
        // Latin, Greek, Cyrillic, Hebrew, Chinese, Japanese and Korean letters. Asking
        // Unicode about each of those would take most of the time.
        case 0..<0x300, 0x370..<0x600, 0x3400..<0xD800: return false
        default:
            guard let properties = Unicode.Scalar(value)?.properties else { return false }
            return properties.isDefaultIgnorableCodePoint || properties.generalCategory == .format
        }
    }

    private func kind(_ index: Int) -> UInt8 {
        if index < 0 || index >= count { return 16 } // Self.space
        return kinds[Int(bytes[index])]
    }

    private func isAt(_ index: Int, _ character: UInt8) -> Bool {
        if index < 0 || index >= count { return false }
        return bytes[index] == character
    }

    /// Whether these letters come right before `end`, in capitals or not.
    private func ends(_ end: Int, _ word: StaticString) -> Bool {
        var index = end - word.utf8CodeUnitCount
        guard index >= 0 else { return false }
        var letter = word.utf8Start
        while index < end {
            if bytes[index] | 0x20 != letter.pointee { return false }
            index += 1
            letter += 1
        }
        return true
    }

    /// Whether exactly this comes at `start`.
    private func has(_ start: Int, _ word: StaticString) -> Bool {
        let count = word.utf8CodeUnitCount
        guard start >= 0, start + count <= bytes.count else { return false }
        var offset = 0
        while offset < count {
            if bytes[start + offset] != word.utf8Start[offset] { return false }
            offset += 1
        }
        return true
    }

    private func isLetter(_ index: Int) -> Bool { kind(index) & 3 != 0 } // Self.lower | Self.upper

    private func isQuote(_ index: Int) -> Bool {
        if index < 0 || index >= count { return false }
        let byte = bytes[index]
        return byte == 0x22 || byte == 0x27 || byte == 0x60
    }

    private func afterSpace(_ start: Int) -> Int {
        var index = start
        while index < count, kind(index) & Self.space != 0 { index += 1 }
        return index
    }

    /// Back over spaces, then over the quotes, stars and backslash of JSON and Markdown.
    private func beforeMarks(_ position: Int, downTo first: Int) -> Int {
        var end = position
        while end > first, kind(end - 1) & Self.space != 0 { end -= 1 }
        var marks = 0
        while end > first, marks < 3, isQuote(end - 1) || isAt(end - 1, 0x2A) || isAt(end - 1, 0x5F) {
            end -= 1
            marks += 1
        }
        return end > first && bytes[end - 1] == 0x5C ? end - 1 : end
    }

    private func string(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

    /// The end of the word that `start` is in.
    private func wordEnd(_ start: Int) -> Int {
        if lastWord.contains(start) { return lastWord.upperBound }
        var end = start
        while end < count, kind(end) & Self.space == 0 { end += 1 }
        lastWord = start..<end
        return end
    }

    /// At least six characters, not bytes.
    private func isLongEnough(_ range: Range<Int>) -> Bool {
        var index = range.lowerBound, count = 0
        while index < range.upperBound, count < 6 {
            if bytes[index] & 0xC0 != 0x80 { count += 1 }
            index += 1
        }
        return count == 6
    }

    // MARK: The walk

    private func run() -> Bool {
        let bytes = bytes, kinds = kinds, count = count
        let space = Self.space, separator = Self.separator, inName = Self.inName
        let all = Self.alphanumeric | Self.symbol
        var word = 0, seen: UInt8 = 0, name = -1, index = 0
        while index <= count {
            let kind = index < count ? kinds[Int(bytes[index])] : space
            if kind & inName != 0 {
                if name < 0 { name = index }
                if bytes[index] | 0x20 == 0x70, ends(index + 1, "otp"), !isLetter(index - 3), isOneTimeCode(index + 1) { return true }
            } else if name >= 0 {
                if index - name >= 10, isKnownSecret(name..<index) { return true }
                name = -1
            }
            if kind & space != 0 {
                let length = index - word
                if length == 2 {
                    if ends(index, "is"), isStated(word..<index) { return true }
                    if ends(index, "to") || ends(index, "of") { notePassword(before: word, joint: index) }
                } else if length == 3 {
                    if ends(index, "for") { notePassword(before: word, joint: index) }
                } else if length >= 6 {
                    if seen & all == all, length >= 12, isGenerated(word..<index) { return true }
                    if bytes[index - 1] | 0x20 == 0x72, ends(index, "bearer"), !isLetter(index - 7), isBearerToken(index) { return true }
                }
                if kind & Self.newline != 0 { afterPasswordFor = -1 }
                word = index + 1
                seen = 0
            } else {
                seen |= kind
                if kind & separator != 0 {
                    // The shortest label is "pwd".
                    if index - afterLastSeparator >= 3, isLabelled(index) { return true }
                    if index + 5 < count, bytes[index + 1] == 0x2F, isLinkWithPassword(index) { return true }
                    afterLastSeparator = index + 1
                }
            }
            index += 1
        }
        return false
    }

    private func notePassword(before word: Int, joint: Int) {
        guard let label = label(word - 1), label == .password || label == .phrase else { return }
        afterPasswordFor = joint
        passwordFor = label
    }

    /// Whether there is time for one more word. If not, the clip counts as secret.
    private func isOutOfTime() -> Bool {
        closerLooks += 1
        return closerLooks > Self.maximumCloserLooks
    }

    // MARK: Known formats

    /// - Parameter name: a whole run of letters, digits, "_" and "-".
    private func isKnownSecret(_ name: Range<Int>) -> Bool {
        let start = name.lowerBound, end = name.upperBound
        // The passwords iPhone makes up: "hubkiq-Pozsy5-tifxon".
        if name.count == 20, isAt(start + 6, 0x2D), isAt(start + 13, 0x2D) {
            var seen: UInt8 = 0, isPlain = true
            for index in name where index != start + 6 && index != start + 13 {
                seen |= kind(index)
                isPlain = isPlain && kind(index) & Self.alphanumeric != 0
            }
            if isPlain, seen == Self.alphanumeric { return true }
        }
        if has(end - 10, "-----BEGIN"), isPrivateKey(end) { return true }

        func goesOn(_ from: Int, _ count: Int, _ mask: UInt8, orLine: Bool = false) -> Bool {
            guard from + count <= end else { return false }
            var index = from
            while index < from + count {
                if kind(index) & mask == 0, !(orLine && bytes[index] == 0x5F) { return false }
                index += 1
            }
            return true
        }
        var hadWebToken = false
        var index = start
        while index + 10 <= end {
            defer { index += 1 }
            guard index == start || bytes[index - 1] == 0x2D else { continue }
            switch bytes[index] {
            case UInt8(ascii: "g"):
                if has(index, "gh"), "pousr".utf8.contains(bytes[index + 2]), isAt(index + 3, 0x5F),
                   goesOn(index + 4, 20, Self.alphanumeric) { return true }
                if has(index, "github_pat_"), goesOn(index + 11, 20, Self.alphanumeric, orLine: true) { return true }
                if has(index, "glpat-"), goesOn(index + 6, 16, Self.inName) { return true }
            case UInt8(ascii: "n"):
                if has(index, "npm_"), goesOn(index + 4, 30, Self.alphanumeric) { return true }
            case UInt8(ascii: "s"), UInt8(ascii: "r"):
                if has(index, "sk-"), goesOn(index + 3, 16, Self.inName) { return true }
                if has(index + 1, "k_live_") || has(index + 1, "k_test_"),
                   goesOn(index + 8, 16, Self.alphanumeric, orLine: true) { return true }
            case UInt8(ascii: "A"):
                if has(index, "AKIA") || has(index, "ASIA"), goesOn(index + 4, 16, Self.upper | Self.digit) { return true }
                if has(index, "AIza"), goesOn(index + 4, 30, Self.inName) { return true }
            case UInt8(ascii: "x"):
                if has(index, "xox"), "abposr".utf8.contains(bytes[index + 3]), isAt(index + 4, 0x2D),
                   goesOn(index + 5, 10, Self.inName) { return true }
            case UInt8(ascii: "e"):
                // "eyJ….….…". What follows the first part is the same for every start in it.
                guard !hadWebToken, has(index, "eyJ"), index + 11 <= end else { continue }
                hadWebToken = true
                guard isAt(end, 0x2E) else { continue }
                var second = end + 1
                while second < count, kind(second) & Self.inName != 0 { second += 1 }
                if second - end > 8, isAt(second, 0x2E) { return true }
            default: continue
            }
        }
        return false
    }

    /// After "-----BEGIN": capitals and spaces up to "PRIVATE KEY".
    private func isPrivateKey(_ start: Int) -> Bool {
        var end = start
        while end < count, bytes[end] == 0x20 || kind(end) & Self.upper != 0 { end += 1 }
        var key = start
        while key + 11 <= end {
            if bytes[key] == 0x50, has(key, "PRIVATE KEY") { return true }
            key += 1
        }
        return false
    }

    /// The word after "Bearer". Any three characters are a token, unless they are a word that
    /// follows it in a sentence: "the bearer has to sign", "bearer authentication".
    private func isBearerToken(_ start: Int) -> Bool {
        var first = afterSpace(start)
        if isQuote(first) { first += 1 }
        var end = first
        while end < count, kind(end) & Self.inName != 0 || isAt(end, 0x2E) || isAt(end, 0x2F) || isAt(end, 0x7E) || isAt(end, 0x2B) || isAt(end, 0x3D) { end += 1 }
        // "The bearer doesn't"
        if end - first <= 6, isAt(end, 0x27), isAt(end - 1, 0x6E), isAt(end + 1, 0x74), !isLetter(end + 2) { return false }
        while end > first, bytes[end - 1] == 0x2E { end -= 1 }
        guard end - first >= 3 else { return false }
        if end - first > 24 || isOutOfTime() { return true }
        let word = string(first..<end), small = word.lowercased()
        if Self.afterBearer.contains(small) || Self.notValues.contains(small) { return false }
        // "The bearer signed", "bearer-related"
        let isPlainWord = word.allSatisfy { $0.isLowercase || $0 == "-" } && (word.count < 22 || word.contains("-"))
        return !(isPlainWord && (word.hasSuffix("ed") || word.hasSuffix("ing"))) && word.contains { $0.isLetter || $0.isNumber }
    }

    private static let afterBearer: Set<String> = Set("""
        the and for with from into onto upon who whom whose which that this these those there then than when where while
        but not nor yet are was were has had have does did can could may might must shall should will would cannot its
        his her their our your my any all each only also just here now about after before between under over without
        within against during until unless because said says see use uses used gets got goes came
        bearer token tokens auth authentication authorization authorisation scheme schemes header headers format type
        prefix credential credentials string value key keys access
        bond bonds share shares cheque cheques check checks stock note notes instrument instruments certificate
        certificates security securities debenture debentures form party parties
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// "OTP 482910", "OTP: 482-910", "OTP code is 4829".
    private func isOneTimeCode(_ start: Int) -> Bool {
        func afterMarks(_ start: Int) -> Int {
            var index = start
            // Spaces and any punctuation: ":", "=", "-", a quote, "**".
            while index < count, kind(index) & Self.alphanumeric == 0 { index += 1 }
            return index
        }
        func digits(_ start: Int) -> Int {
            var index = start
            while kind(index) & Self.digit != 0, index - start < 9 { index += 1 }
            return index - start
        }
        var code = afterMarks(start)
        // "OTPs"
        if code == start, isLetter(start) { return false }
        if code > start, ends(code + 4, in: "code") { code = afterMarks(code + 4) }
        if code > start, ends(code + 2, in: "is") { code = afterMarks(code + 2) }
        var length = digits(code)
        // "482 910"
        if length == 3, isAt(code + 3, 0x20) || isAt(code + 3, 0x2D), digits(code + 4) == 3 { length = 7 }
        // Not a date, a version or a longer name.
        return (4...8).contains(length) && kind(code + length) & Self.inName == 0
    }

    /// Whether this word ends at `end`, which may lie past the text.
    private func ends(_ end: Int, in word: StaticString) -> Bool {
        end <= count && ends(end, word) && !isLetter(end)
    }

    /// "https://me:…@host"
    private func isLinkWithPassword(_ colon: Int) -> Bool {
        guard isAt(colon, 0x3A), isAt(colon + 1, 0x2F), isAt(colon + 2, 0x2F) else { return false }
        var end = colon + 3, password = -1
        while end < count {
            let byte = bytes[end]
            if byte == 0x40 { return password > colon + 4 && end > password }
            if byte == 0x2F || kinds[Int(byte)] & Self.space != 0 { return false }
            if byte == 0x3A, password < 0 { password = end + 1 }
            end += 1
        }
        return false
    }

    // MARK: Labels

    private enum Label {
        case password
        /// May be several words: "Passphrase: my dog is spot".
        case phrase
        case key
        /// "Secret", "cookie" and "authorization" also have an everyday use: "the secret is …".
        case other
    }

    /// The label that ends right before `end`.
    private func label(_ end: Int) -> Label? {
        guard end > 2 else { return nil }
        // As numbers: this is asked at every ":", and a debug build is slow to turn letters into them.
        func starts(_ count: Int) -> Bool { !isLetter(end - count - 1) }
        /// The place before a space, "_" or "-", if there is one.
        func skippingJoint(_ index: Int) -> Int {
            index > 0 && (bytes[index - 1] == 0x20 || kind(index - 1) & Self.dashOrLine != 0) ? index - 1 : index
        }
        switch bytes[end - 1] | 0x20 {
        case 0x64: // d
            if ends(end, "password") || ends(end, "passwd") || ends(end, "pwd") && starts(3) { return .password }
            if ends(end, "id") {
                let before = skippingJoint(end - 2)
                if ends(before, "session"), !isLetter(before - 8) { return .other }
            }
        case 0x65: // e
            if ends(end, "passcode") { return .password }
            if ends(end, "phrase") {
                let before = skippingJoint(end - 6)
                if ends(before, "pass") || ends(before, "seed") || ends(before, "recovery") || ends(before, "secret") { return .phrase }
            }
            if ends(end, "cookie"), starts(6) { return .other }
        case 0x79: // y
            guard ends(end, "key") else { return nil }
            let before = skippingJoint(end - 3)
            if ends(before, "api") || ends(before, "access") || ends(before, "secret") || ends(before, "private")
                || ends(before, "signing") || ends(before, "encryption") { return .key }
            if ends(before, "session"), !isLetter(before - 8) { return .other }
        case 0x6E: // n
            if ends(end, "token") {
                if starts(5) { return .key }
                if ends(end - 5, "access") || ends(end - 5, "auth") || ends(end - 5, "api") || ends(end - 5, "refresh")
                    || ends(end - 5, "bearer") || ends(end - 5, "session") || ends(end - 5, "id") { return .key }
            }
            if ends(end, "authorization"), starts(13) { return .other }
        case 0x74: // t
            guard ends(end, "secret") else { return nil }
            if ends(skippingJoint(end - 6), "client") { return .key }
            if starts(6) { return .other }
        default: break
        }
        return nil
    }

    /// The label a ":" or "=" belongs to: "Password:", "DB_PASSWORD=", "\"api_key\":",
    /// "Password for the wifi:", "Token (prod):", "password 2:", "My password is:".
    private func label(beforeSeparator position: Int) -> Label? {
        let first = afterLastSeparator
        var end = position
        if !isLetter(end - 1) { end = beforeMarks(end, downTo: first) }
        guard end > first else { return nil }
        if bytes[end - 1] | 0x20 == 0x73, ends(end, "is"), kind(end - 3) & Self.space != 0 {
            end = beforeMarks(end - 2, downTo: first)
            guard end > first else { return nil }
        }
        if let label = label(end) { return label }
        if afterPasswordFor > first, end - afterPasswordFor <= 42 { return passwordFor }
        if kind(end - 1) & Self.digit != 0 {
            end -= 1
            if end > first, kind(end - 1) & Self.digit != 0 { end -= 1 }
            return label(beforeMarks(end, downTo: first))
        }
        if bytes[end - 1] == 0x29 {
            let lowest = max(first, end - 48)
            while end > lowest, bytes[end - 1] != 0x28 { end -= 1 }
            guard end > lowest else { return nil }
            return label(beforeMarks(end - 1, downTo: first))
        }
        return nil
    }

    /// Whether a label and its value meet at this ":" or "=". Any six characters are a value:
    /// many passwords are plain words. It may come any number of empty lines later.
    private func isLabelled(_ position: Int) -> Bool {
        guard let label = label(beforeSeparator: position) else { return false }
        var start = position + 1
        // ":=" and "=>"
        if isAt(position, 0x3A) && isAt(start, 0x3D) || isAt(start, 0x3E) { start += 1 }
        var quote: UInt8?
        // What Markdown, a list or a string puts in front of it.
        marks: while start < count {
            let byte = bytes[start]
            if kind(start) & Self.space != 0 || byte == 0x3E {
                start += 1
            } else if byte == 0x2D || byte == 0x2B, start + 1 < count, kind(start + 1) & Self.space != 0 {
                start += 1
            } else if byte == 0x2A || byte == 0x5F {
                let marks = start
                while isAt(start, byte) { start += 1 }
                // "••••••••", "____": not given away.
                if start - marks > 2, kind(start) & Self.space != 0 { return false }
            } else if isQuote(start) {
                if quote != nil { break marks }
                quote = byte
                if isAt(start + 1, byte) {
                    guard isAt(start + 2, byte) else { return false }
                    start += 2
                }
                start += 1
            } else if byte == 0x5C, !isAt(start + 1, 0x28) {
                start += 1
            } else {
                break marks
            }
        }
        guard start < count else { return false }
        if let next = afterScheme(start) { start = next }
        guard start < count, !",=}])".utf8.contains(bytes[start]) else { return false }

        let value = start..<wordEnd(start)
        if label == .phrase || label == .password && quote != nil {
            // Words with spaces between them.
            var end = start
            while end < count, end - start < 256, kind(end) & Self.newline == 0, quote == nil || bytes[end] != quote { end += 1 }
            if quote == nil || end < count && bytes[end] == quote, isLongEnough(start..<end) {
                if isOutOfTime() || givesAway(value) { return true }
            }
        }
        guard isLongEnough(value) else { return false }
        if isOutOfTime() { return true }
        guard givesAway(value) else { return false }
        if label == .password || label == .phrase || value.count > 200 { return true }
        // The comma or bracket after a value in code is not part of it.
        let word = string(value)
        return word.trimmingCharacters(in: CharacterSet(charactersIn: ",;)")).count >= 6 && !Self.reference.matches(word)
    }

    /// Past the "Bearer" of "Authorization: Bearer …", or the "now" of "Password: now …".
    private func afterScheme(_ start: Int) -> Int? {
        var end = start
        while end < count, end - start < 8, isLetter(end) { end += 1 }
        guard end > start + 2, kind(end) & Self.space != 0 else { return nil }
        let next = afterSpace(end)
        guard next < count else { return nil }
        switch string(start..<end).lowercased() {
        case "bearer", "basic", "digest", "token", "now": return next
        case "set", "changed": return ends(next + 2, "to") && kind(next + 2) & Self.space != 0 ? afterSpace(next + 2) : nil
        default: return nil
        }
    }

    /// "The password is …". A sentence goes on like that too, so the word has to look like a
    /// password or be the last one, and not describe it.
    private func isStated(_ word: Range<Int>) -> Bool {
        var end = word.lowerBound
        while end > 0, kind(end - 1) & Self.space != 0 { end -= 1 }
        guard let label = label(end), label != .other else { return false }
        var start = afterSpace(word.upperBound)
        start = afterFiller(start)
        if isQuote(start) { start += 1 }
        end = start
        while end < count, kind(end) & Self.space == 0, !isQuote(end), bytes[end] != 0x2C { end += 1 }
        guard end - start >= 6, isLongEnough(start..<end) else { return false }
        if end - start > 200 || isOutOfTime() { return true }
        guard givesAway(start..<end) else { return false }

        let bare = string(start..<end).trimmingCharacters(in: Self.wrapping)
        let isPlainWord = bare.dropFirst().allSatisfy { $0.isLowercase || $0 == "-" } && bare.filter { $0 == "-" }.count < 2
        if !isPlainWord { return true }
        // "Is rejected.", "is loading.", "is unavailable."
        let describes = Self.descriptions.contains(bare.lowercased())
            || ["ed", "ing", "able", "ible"].contains(where: bare.lowercased().hasSuffix)
        let next = isQuote(end) ? end + 1 : end
        let goesOn = kind(next) & (Self.space | Self.newline) == Self.space && kind(next + 1) & Self.alphanumeric != 0
        return !describes && (!goesOn || ".!?;".utf8.contains(bytes[end - 1]))
    }

    /// Past the "now" of "the password is now …".
    private func afterFiller(_ start: Int) -> Int {
        // All of them start with an "n", an "s" or a "c", in capitals or not.
        guard start < count else { return start }
        let first = bytes[start] | 0x20
        guard first == 0x6E || first == 0x73 || first == 0x63 else { return start }
        for filler in Self.fillers {
            let after = start + filler.utf8CodeUnitCount
            if after < count, ends(after, filler), kind(after) & Self.space != 0 { return afterSpace(after) }
        }
        return start
    }

    private static let fillers: ContiguousArray<StaticString> = ["now", "still", "currently", "set to", "changed to"]

    /// Not "Password: required" or "Password: -----".
    private func givesAway(_ value: Range<Int>) -> Bool {
        if value.allSatisfy({ "*._-?".utf8.contains(self.bytes[$0]) }) { return false }
        guard value.count <= 40 else { return true }
        return !Self.notValues.contains(string(value).trimmingCharacters(in: Self.wrapping).lowercased())
    }

    /// Code that passes a key on without showing it: "token: ticket.token)", "token = makeToken()",
    /// "(token: userToken)", "$API_TOKEN". Not for passwords: "monkey" ends in "key".
    private static let reference = YapPsychicPattern(
        #"^(?:[A-Za-z_]\w*[?!]?\.)+\w*(?:[tT]oken|[kK]ey|[sS]ecret|[cC]ookie|[sS]ession|I[dD]|id)[?!,;)]*$|^[a-z]+(?:[A-Z][a-z]+)*(?:Token|Key|Secret|Cookie|Session|I[dD])[?!]*[,)][,;)]*$|^[A-Za-z_][A-Za-z_.]*\((?:\w+:|\S*\))?[,;)]*$|^\$\{?[A-Z_]+$|^\\\("#,
        caseSensitive: true
    )
    /// What people write after a label when they do not give the secret away.
    private static let notValues: Set<String> = Set("""
        required optional expired incorrect invalid missing changed updated hidden forgotten protected unknown disabled
        enabled removed deleted revoked redacted pending unchanged default minimum maximum please should always string
        string? boolean number undefined optional<string
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// And after "the password is", where a sentence may go on.
    private static let descriptions: Set<String> = Set("""
        correct private public secret shared strong unique random secure simple different visible important necessary
        useless wrong stored somewhere case-sensitive case-insensitive short-lived long-lived auto-generated auto-filled
        one-time read-only write-only
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    // MARK: Generated passwords

    private static let linkOrPath = YapPsychicPattern(
        #"^(?:[a-z][a-z0-9+.\-]*://|www\.|[~.]?/)|^[^@\s]+@[^@\s]+\.[a-z]+$|^[\w.+\-]+(?:/[\w.+\-]+)+\.[a-z]{1,6}$"#
    )
    /// A link inside a word, as in "[Docs](https://…)", and type names that hold a digit.
    private static let notPassword = YapPsychicPattern(#"[a-z][a-z0-9+.\-]{0,20}://\S*|\bU?Int(?:8|16|32|64)\b|\bFloat(?:16|32|64)\b"#)
    /// "XCTAssertNil(old[0].isSelf)", "{"version":1,…"
    private static let code = YapPsychicPattern(#"^[!#.]*[a-z_][\w.]*(?:\(\S*\)|\[\w*\])|^[{\[]+\\?"\w+\\?":"#)
    private static let tag = YapPsychicPattern(#"^[#@][a-z]\w*$"#)
    private static let wordInside = YapPsychicPattern(#"\p{Lu}\p{Ll}{2,}|\p{Ll}{3,}"#, caseSensitive: true)
    /// What a sentence or Markdown puts around a word.
    private static let wrapping = CharacterSet(charactersIn: "\"'“”‘’`()[]{}<>,.;:!?…*_~")

    /// Alone on its line, any word of 12 to 128 characters that mixes capitals, small
    /// letters, digits and symbols counts. Among other words it has to look random too:
    /// "#LaunchDay2026" and "items[0].userName" mix them as well.
    private func isGenerated(_ range: Range<Int>) -> Bool {
        // Past that it is data, and looking for links in it would be slow.
        guard range.count <= 2_048 else { return false }
        if isOutOfTime() { return true }
        let word = string(range)
        let bare = word.trimmingCharacters(in: Self.wrapping)
        guard !Self.linkOrPath.matches(bare) else { return false }
        var rest = word
        for match in Self.notPassword.all(in: word).reversed() { rest.removeSubrange(match.range) }
        guard Self.mixesEverything(rest) else { return false }
        if isAlone(range), !Self.tag.matches(rest), !Self.code.matches(rest) { return true }
        // The "!" of "iPhone17ProMax!" belongs to the sentence, unless the rest is noise.
        let core = rest.trimmingCharacters(in: Self.wrapping)
        return Self.isRandom(rest) || Self.mixesEverything(core) && Self.isRandom(core)
    }

    /// Whether the word has its line for itself.
    private func isAlone(_ word: Range<Int>) -> Bool {
        var start = word.lowerBound, end = word.upperBound
        while start > 0, kind(start - 1) & Self.newline == 0 {
            guard kind(start - 1) & Self.space != 0 else { return false }
            start -= 1
        }
        while end < count, kind(end) & Self.newline == 0 {
            guard kind(end) & Self.space != 0 else { return false }
            end += 1
        }
        return true
    }

    private static func mixesEverything(_ word: String) -> Bool {
        (12...128).contains(word.count)
            && word.contains(where: \.isUppercase)
            && word.contains(where: \.isLowercase)
            && word.contains(where: \.isNumber)
            && word.contains { "!@#$%^&*+=?~|<>{}[]".contains($0) }
    }

    /// Hardly any of it reads as words, and the kind of character keeps changing.
    private static func isRandom(_ word: String) -> Bool {
        // "sqr" and "vvvp" are not words.
        let inWords = wordInside.all(in: word).map { word[$0.range] }
            .filter { $0.contains { "aeiouyAEIOUY".contains($0) } }
            .reduce(0) { $0 + $1.count }
        guard Double(inWords) <= Double(word.count) * 0.4 else { return false }
        let kinds = word.map { $0.isUppercase ? 0 : $0.isLowercase ? 1 : $0.isNumber ? 2 : 3 }
        let changes = zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count
        return Double(changes) >= Double(kinds.count - 1) * 0.4
    }
}
