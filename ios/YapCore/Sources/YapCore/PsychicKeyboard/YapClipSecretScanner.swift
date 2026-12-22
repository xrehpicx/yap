import Foundation

// Is there a password, key or token anywhere in a clip? One walk over the bytes finds the
// places worth a closer look: a word that ends, or a ":" or "=" that may follow a label. Only
// those few words are ever compared with a regular expression, one short word at a time.
//
// Clips come from anywhere, so the time has to grow with the length and nothing else. Two
// rules keep it that way. What is read forward or back from one place ends where the next
// place begins. And only so many words get the closer look: a clip with more suspicious words
// than that counts as secret, like one that is too long to read.

struct YapClipSecretScanner {
    /// - Parameter text: no longer than `YapCollageItem.maximumBytes`. The caller checks.
    static func findsSecret(in text: String) -> Bool {
        var scanner = YapClipSecretScanner(text)
        return scanner.run()
    }

    /// How many suspicious words may turn out harmless before the rest is not worth the time.
    static let maximumCloserLooks = 48

    private let bytes: [UInt8]
    private var closerLooks = 0
    /// Labels are looked for back to here, so no part is read twice.
    private var afterLastSeparator = 0
    private var lastWord = 0..<0
    /// The end of the "for" in "Password for the wifi", until its line ends.
    private var afterPasswordFor = -1
    private var passwordFor = Label.password

    private init(_ text: String) {
        bytes = Self.plain(text)
    }

    // MARK: Bytes

    private static let lower: UInt8 = 1, upper: UInt8 = 2, digit: UInt8 = 4, symbol: UInt8 = 8
    private static let space: UInt8 = 16, newline: UInt8 = 32, dashOrLine: UInt8 = 64, separator: UInt8 = 128
    private static let alphanumeric = lower | upper | digit
    /// Letters, digits, "_" and "-".
    private static let inName = alphanumeric | dashOrLine

    private static let kinds: [UInt8] = (0..<256).map { value in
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
    }

    /// The text with every kind of space, quote and full-width sign as its plain one, and
    /// without the characters nobody can see.
    private static func plain(_ text: String) -> [UInt8] {
        let raw = Array(text.utf8)
        if raw.count == text.utf16.count { return raw }
        var plain: [UInt8] = []
        plain.reserveCapacity(raw.count)
        var index = 0
        while index < raw.count {
            let byte = raw[index]
            if byte < 0xC2 || byte > 0xEF {
                plain.append(byte)
                index += 1
                continue
            }
            let second = index + 1 < raw.count ? raw[index + 1] : 0
            if byte < 0xE0 {
                switch (byte, second) {
                case (0xC2, 0xA0): plain.append(0x20)
                case (0xC2, 0x85): plain.append(0x0A)
                case (0xC2, 0xAD): break
                case (0xC2, 0xAB), (0xC2, 0xBB): plain.append(UInt8(ascii: "\""))
                case (0xCA, 0xB9...0xBC): plain.append(UInt8(ascii: "'"))
                default:
                    plain.append(byte)
                    plain.append(second)
                }
                index += 2
                continue
            }
            let third = index + 2 < raw.count ? raw[index + 2] : 0
            switch (byte, second, third) {
            case (0xE2, 0x80, 0x80...0x8A), (0xE2, 0x80, 0xAF), (0xE2, 0x81, 0x9F), (0xE3, 0x80, 0x80), (0xE1, 0x9A, 0x80):
                plain.append(0x20)
            case (0xE2, 0x80, 0xA8), (0xE2, 0x80, 0xA9): plain.append(0x0A)
            case (0xE2, 0x80, 0x8B...0x8F), (0xE2, 0x81, 0xA0), (0xEF, 0xBB, 0xBF): break
            case (0xE2, 0x80, 0x98...0x9B), (0xE2, 0x80, 0xB2): plain.append(UInt8(ascii: "'"))
            case (0xE2, 0x80, 0x9C...0x9F): plain.append(UInt8(ascii: "\""))
            // "••••••••" hides a password.
            case (0xE2, 0x80, 0xA2), (0xE2, 0x97, 0x8F): plain.append(UInt8(ascii: "*"))
            case (0xEF, 0xBC, 0x81...0xBF): plain.append(third - 0x60)
            case (0xEF, 0xBD, 0x80...0x9E): plain.append(third - 0x20)
            default:
                plain.append(byte)
                plain.append(second)
                plain.append(third)
            }
            index += 3
        }
        return plain
    }

    private func kind(_ index: Int) -> UInt8 {
        index >= 0 && index < bytes.count ? Self.kinds[Int(bytes[index])] : Self.space
    }

    private func isAt(_ index: Int, _ character: UInt8) -> Bool {
        index >= 0 && index < bytes.count && bytes[index] == character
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
        for offset in 0..<count where bytes[start + offset] != word.utf8Start[offset] { return false }
        return true
    }

    private func isLetter(_ index: Int) -> Bool { index >= 0 && kind(index) & (Self.lower | Self.upper) != 0 }

    private func isQuote(_ index: Int) -> Bool {
        guard index >= 0, index < bytes.count else { return false }
        let byte = bytes[index]
        return byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") || byte == UInt8(ascii: "`")
    }

    private func afterSpace(_ start: Int) -> Int {
        var index = start
        while index < bytes.count, kind(index) & Self.space != 0 { index += 1 }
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
    private mutating func wordEnd(_ start: Int) -> Int {
        if lastWord.contains(start) { return lastWord.upperBound }
        var end = start
        while end < bytes.count, kind(end) & Self.space == 0 { end += 1 }
        lastWord = start..<end
        return end
    }

    /// At least six characters, not bytes.
    private func isLongEnough(_ range: Range<Int>) -> Bool {
        if range.count < 6 { return false }
        return range.prefix(24).lazy.filter { bytes[$0] & 0xC0 != 0x80 }.prefix(6).count == 6
    }

    // MARK: The walk

    private mutating func run() -> Bool {
        let kinds = Self.kinds, count = bytes.count
        let space = Self.space, separator = Self.separator, inName = Self.inName
        let all = Self.alphanumeric | Self.symbol
        var word = 0, seen: UInt8 = 0, name = -1, index = 0
        while index <= count {
            let kind = index < count ? kinds[Int(bytes[index])] : space
            if kind & inName != 0 {
                if name < 0 { name = index }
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
                    if isLinkWithPassword(index) { return true }
                    afterLastSeparator = index + 1
                }
            }
            index += 1
        }
        return false
    }

    private mutating func notePassword(before word: Int, joint: Int) {
        guard let label = label(word - 1), label == .password || label == .phrase else { return }
        afterPasswordFor = joint
        passwordFor = label
    }

    /// Whether there is time for one more word. If not, the clip counts as secret.
    private mutating func isOutOfTime() -> Bool {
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
            for index in from..<(from + count) where kind(index) & mask == 0 && !(orLine && bytes[index] == 0x5F) { return false }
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
                while second < bytes.count, kind(second) & Self.inName != 0 { second += 1 }
                if second - end > 8, isAt(second, 0x2E) { return true }
            default: continue
            }
        }
        return false
    }

    /// After "-----BEGIN": capitals and spaces up to "PRIVATE KEY".
    private func isPrivateKey(_ start: Int) -> Bool {
        var end = start
        while end < bytes.count, bytes[end] == 0x20 || kind(end) & Self.upper != 0 { end += 1 }
        return end - start >= 11 && (start...(end - 11)).contains { has($0, "PRIVATE KEY") }
    }

    /// The word after "Bearer". A long run of plain letters is a token too; "bearer of
    /// authentication-related news" has none.
    private func isBearerToken(_ start: Int) -> Bool {
        let first = afterSpace(start)
        var index = first, letters = 0, allowed = 0, hasDigit = false
        while index < bytes.count {
            let kind = kind(index), byte = bytes[index]
            if kind & Self.space != 0 { break }
            hasDigit = hasDigit || kind & Self.digit != 0
            let isWord = kind & Self.alphanumeric != 0 || byte == 0x5F
            if isWord, letters == index - first { letters += 1 }
            if isWord || byte == 0x2D || byte == 0x2E || byte == 0x7E || byte == 0x2B || byte == 0x2F, allowed == index - first { allowed += 1 }
            index += 1
        }
        return letters >= 22 || allowed >= 16 && hasDigit
    }

    /// "https://me:…@host"
    private func isLinkWithPassword(_ colon: Int) -> Bool {
        guard isAt(colon, 0x3A), isAt(colon + 1, 0x2F), isAt(colon + 2, 0x2F) else { return false }
        func part(_ start: Int, stopsAtColon: Bool) -> Int {
            var index = start
            while index < bytes.count, kind(index) & Self.space == 0, bytes[index] != 0x2F, bytes[index] != 0x40,
                  !(stopsAtColon && bytes[index] == 0x3A) { index += 1 }
            return index
        }
        let user = part(colon + 3, stopsAtColon: true)
        guard user > colon + 3, isAt(user, 0x3A) else { return false }
        let password = part(user + 1, stopsAtColon: false)
        return password > user + 1 && isAt(password, 0x40)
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
        guard end > 1 else { return nil }
        func starts(_ count: Int) -> Bool { !isLetter(end - count - 1) }
        /// The place before a space, "_" or "-", if there is one.
        func skippingJoint(_ index: Int) -> Int {
            index > 0 && (bytes[index - 1] == 0x20 || kind(index - 1) & Self.dashOrLine != 0) ? index - 1 : index
        }
        switch bytes[end - 1] | 0x20 {
        case UInt8(ascii: "d"):
            if ends(end, "password") || ends(end, "passwd") || ends(end, "pwd") && starts(3) { return .password }
            if ends(end, "id") {
                let before = skippingJoint(end - 2)
                if ends(before, "session"), !isLetter(before - 8) { return .other }
            }
        case UInt8(ascii: "e"):
            if ends(end, "passcode") { return .password }
            if ends(end, "phrase") {
                let before = skippingJoint(end - 6)
                if ends(before, "pass") || ends(before, "seed") || ends(before, "recovery") || ends(before, "secret") { return .phrase }
            }
            if ends(end, "cookie"), starts(6) { return .other }
        case UInt8(ascii: "y"):
            guard ends(end, "key") else { return nil }
            let before = skippingJoint(end - 3)
            if ends(before, "api") || ends(before, "access") || ends(before, "secret") || ends(before, "private")
                || ends(before, "signing") || ends(before, "encryption") { return .key }
            if ends(before, "session"), !isLetter(before - 8) { return .other }
        case UInt8(ascii: "n"):
            if ends(end, "token") {
                if starts(5) { return .key }
                if ends(end - 5, "access") || ends(end - 5, "auth") || ends(end - 5, "api") || ends(end - 5, "refresh")
                    || ends(end - 5, "bearer") || ends(end - 5, "session") || ends(end - 5, "id") { return .key }
            }
            if ends(end, "authorization"), starts(13) { return .other }
        case UInt8(ascii: "t"):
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
    private mutating func isLabelled(_ position: Int) -> Bool {
        guard let label = label(beforeSeparator: position) else { return false }
        var start = position + 1
        // ":=" and "=>"
        if isAt(position, 0x3A) && isAt(start, 0x3D) || isAt(start, 0x3E) { start += 1 }
        var quote: UInt8?
        // What Markdown, a list or a string puts in front of it.
        marks: while start < bytes.count {
            let byte = bytes[start]
            if kind(start) & Self.space != 0 || byte == 0x3E {
                start += 1
            } else if byte == 0x2D || byte == 0x2B, start + 1 < bytes.count, kind(start + 1) & Self.space != 0 {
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
        guard start < bytes.count else { return false }
        if let next = afterScheme(start) { start = next }
        guard start < bytes.count, !",=}])".utf8.contains(bytes[start]) else { return false }

        let value = start..<wordEnd(start)
        if label == .phrase || label == .password && quote != nil {
            // Words with spaces between them.
            var end = start
            while end < bytes.count, end - start < 256, kind(end) & Self.newline == 0, quote == nil || bytes[end] != quote { end += 1 }
            if quote == nil || end < bytes.count && bytes[end] == quote, isLongEnough(start..<end) {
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
        while end < bytes.count, end - start < 8, isLetter(end) { end += 1 }
        guard end > start + 2, kind(end) & Self.space != 0 else { return nil }
        let next = afterSpace(end)
        guard next < bytes.count else { return nil }
        switch string(start..<end).lowercased() {
        case "bearer", "basic", "digest", "token", "now": return next
        case "set", "changed": return ends(next + 2, "to") && kind(next + 2) & Self.space != 0 ? afterSpace(next + 2) : nil
        default: return nil
        }
    }

    /// "The password is …". A sentence goes on like that too, so the word has to look like a
    /// password or be the last one, and not describe it.
    private mutating func isStated(_ word: Range<Int>) -> Bool {
        var end = word.lowerBound
        while end > 0, kind(end - 1) & Self.space != 0 { end -= 1 }
        guard let label = label(end), label != .other else { return false }
        var start = afterSpace(word.upperBound)
        for filler in ["now", "still", "currently", "set to", "changed to"] as [StaticString] {
            let after = start + filler.utf8CodeUnitCount
            if after < bytes.count, ends(after, filler), kind(after) & Self.space != 0 {
                start = afterSpace(after)
                break
            }
        }
        if isQuote(start) { start += 1 }
        end = start
        while end < bytes.count, kind(end) & Self.space == 0, !isQuote(end), bytes[end] != 0x2C { end += 1 }
        guard isLongEnough(start..<end) else { return false }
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

    /// Not "Password: required" or "Password: -----".
    private func givesAway(_ value: Range<Int>) -> Bool {
        if value.allSatisfy({ "*._-?".utf8.contains(bytes[$0]) }) { return false }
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
    private mutating func isGenerated(_ range: Range<Int>) -> Bool {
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
        while end < bytes.count, kind(end) & Self.newline == 0 {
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
