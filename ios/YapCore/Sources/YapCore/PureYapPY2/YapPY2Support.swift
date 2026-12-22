import Foundation

// What the four PY2 engines share: the locks and Privacy Mute, and one check for text that is
// about to be read out loud or shown on a receipt. Foundation only. Nothing here is stored or
// logged.

/// Privacy Lock, the Vault and Privacy Mute, as far as they are known right now.
///
/// `nil` is "not known", and is treated as on. None of them has a default: whoever asks has to
/// say what is known about each.
public struct YapPY2Gate: Equatable, Sendable {
    public var privacyLockEnabled: Bool?
    public var vaultLocked: Bool?
    public var privacyMuted: Bool?

    public init(privacyLockEnabled: Bool?, vaultLocked: Bool?, privacyMuted: Bool?) {
        self.privacyLockEnabled = privacyLockEnabled
        self.vaultLocked = vaultLocked
        self.privacyMuted = privacyMuted
    }

    public init(_ state: YapSeamlessPrivacyState?, privacyMuted: Bool?) {
        self.init(privacyLockEnabled: state?.privacyLockEnabled, vaultLocked: state?.vaultLocked, privacyMuted: privacyMuted)
    }

    /// All three are known to be off.
    public var isOpen: Bool { privacyLockEnabled == false && vaultLocked == false && privacyMuted == false }

    public static let open = YapPY2Gate(privacyLockEnabled: false, vaultLocked: false, privacyMuted: false)
    public static let unknown = YapPY2Gate(privacyLockEnabled: nil, vaultLocked: nil, privacyMuted: nil)
}

/// Keeps passwords, codes, tokens, card numbers and joining links out of what is said or shown.
///
/// The words are judged by `YapSensitiveText` and `YapClipSecretScanner`. What is added here is
/// how the text is read before that: characters nobody can see, accents piled on letters, look-
/// alike letters, a word broken in two by a tab ("pa⇥ssword") and codes spelled out ("four
/// eight two nine") would each hide a secret from them. A text is read a fixed number of
/// times, and one longer than `maxBytes` is left out whole, so the time grows with the length
/// of the text and nothing else.
enum YapPY2SecretScrubber {
    /// A promise, a title or a line of a receipt is far shorter.
    static let maxBytes = 2_048
    /// More marks than this on one letter is decoration. Vietnamese and Hindi need up to three.
    private static let maxMarks = 4

    // MARK: Clean Text

    /// `text` as it may be read out loud: one line, without links and addresses. `nil` when a
    /// secret is in it, when it is too long to judge, or when nothing is left.
    static func spoken(_ text: String) -> String? {
        guard fits(text) else { return nil }
        // "Zoom dot us slash j slash …"
        let words = Set(folded(text).lowercased().split(separator: " "))
        guard !(words.contains("dot") && words.contains("slash")) else { return nil }
        // Judged as it was written: what cannot be seen may be all that holds two words apart.
        let kept = withoutLinks(text)
        guard !hasSecret(kept, isSpoken: true) else { return nil }
        let line = visible(kept)
        return line.contains(where: \.isLetter) ? line : nil
    }

    /// The words that are not a link or an address, with everything invisible still in them
    /// and the same tabs and line breaks between them: those are judged as well.
    static func withoutLinks(_ text: String) -> String {
        var kept = "", word = ""
        func close() {
            // "Pa.ssword" is no host name, and what follows it is no less secret.
            if !word.isEmpty, isPunctuatedSecretWord(folded(word)) || !(isLink(visible(word)) || isLink(folded(word))) { kept += word }
            word = ""
        }
        for character in text {
            if character.isWhitespace {
                close()
                kept.append(character)
            } else {
                word.append(character)
            }
        }
        close()
        return kept
    }

    /// `text` as a name on a receipt: one line, without article numbers. `nil` when there is a
    /// secret or a card number in it.
    static func label(_ text: String, limit: Int) -> String? {
        guard fits(text) else { return nil }
        guard !hasSecret(text, isSpoken: false), longestDigitRun(folded(text)) < 12 else { return nil }
        let kept = visible(text).split(separator: " ")
            .filter { word in word.filter(\.isNumber).count < 5 }
            .joined(separator: " ")
        guard kept.contains(where: \.isLetter) else { return nil }
        return YapEcosystemText.shortened(kept, limit: limit)
    }

    /// `visible` takes something else out of the text than spaces, so the text has to be
    /// judged before that.
    static func hidesSomething(_ text: String) -> Bool {
        visible(text) != text.split(separator: " ").joined(separator: " ")
    }

    static func fits(_ text: String) -> Bool { text.utf8.prefix(maxBytes + 1).count <= maxBytes }

    /// One line of what can be seen: no control or format characters, single spaces.
    static func visible(_ text: String) -> String {
        scalars(of: text, hiddenAsSpace: false, dropsControls: false)
    }

    // MARK: Judging

    /// - Parameter isSpoken: also refuse long numbers without a label. Read out loud they are
    ///   a code, a phone number or a meeting ID, and no use to anyone listening.
    static func hasSecret(_ text: String, isSpoken: Bool) -> Bool {
        guard fits(text), !hasOddControl(text) else { return true }
        let bare = folded(text)
        guard !squeezed(bare).contains("password"), !bare.split(separator: " ").contains(where: { isPunctuatedSecretWord(String($0)) }) else {
            return true
        }
        let (readings, hasSpelledCode) = readings(of: text, bare: bare)
        if isSpoken, hasSpelledCode || readings.contains(where: { longestDigitRun($0) >= 6 }) { return true }
        return readings.contains {
            YapSensitiveText.containsSecret($0) || YapClipSecretScanner.findsSecret(in: $0)
        }
    }

    /// The same text, read as each of the ways a secret can be hidden in it.
    private static func readings(of text: String, bare: String) -> (texts: [String], hasSpelledCode: Bool) {
        let (joined, hasSpelledCode) = joiningSingles(bare)
        // Without the tabs and line breaks altogether, and with only those gone that break a
        // secret word or a number in two.
        let tight = folded(withoutBreaks(text))
        var texts = [visible(text)]
        for other in [scalars(of: text, hiddenAsSpace: true, dropsControls: false), bare, joined, tight, mended(text)]
        where !texts.contains(other) {
            texts.append(other)
        }
        return (texts, hasSpelledCode)
    }

    // MARK: Headers

    private static let headerMarks: Set<Character> = [":", "=", "→"]
    /// Not secret words by themselves, but with a colon behind them a value follows.
    private static let headerNames: Set<String> = ["code", "codes", "key", "keys", "pass", "wifi", "wlan"]
    private static let headerTails: Set<String> = ["code", "codes", "number", "no"]
    /// "PIN for" and "guests:" are about the PIN.
    private static let headerLinks: Set<String> = ["for", "to", "of", "is", "at", "in", "on"]
    /// Of a longer line, only the end says what comes below it.
    private static let maxHeaderCharacters = 200
    /// How much on either side of a line break is looked at for a word or label broken by it.
    private static let maxSeamCharacters = 80

    /// Whether what stands below `text` is a secret, whatever it looks like: "Wi-Fi password:",
    /// "PIN", "Door code:". A text too long to be judged counts as one.
    ///
    /// - Parameter isPriced: `text` had an amount behind it. "Wi-Fi $5.00" is something that
    ///   was bought, "PIN: $0.00" is not.
    static func isHeader(_ text: String, isPriced: Bool) -> Bool {
        guard fits(text) else { return true }
        let bare = folded(text)
        if isPriced, !bare.contains(where: headerMarks.contains), !hasSecret(text, isSpoken: false) { return false }
        return readings(of: text, bare: bare).texts.contains { endsInLabel($0, isWrapped: false) }
    }

    /// Whether `first` and the line below it are one header that did not fit on a line:
    /// "Wi-Fi pass" and "word:", "API" and "key". The line break between them is read as a
    /// space and as nothing at all.
    static func isWrappedHeader(_ first: String, _ second: String, isPriced: Bool) -> Bool {
        // Of a longer one, `endsInLabel` would not get to see the first line.
        guard second.count <= maxHeaderCharacters else { return false }
        let text = first.suffix(maxSeamCharacters) + "\n" + second
        let bare = folded(text)
        if isPriced, !bare.contains(where: headerMarks.contains), !hasSecret(text, isSpoken: false) { return false }
        return readings(of: text, bare: bare).texts.contains { endsInLabel($0, isWrapped: true) }
    }

    /// Whether a secret begins on the line above: "Pa" and "ssword: sunflower". Not when that
    /// line has one of its own, which says nothing about this one.
    static func hasWrappedSecret(_ first: String, _ second: String) -> Bool {
        // The label is above and the value here. "7UP" is no value for the "Enamel pin" below.
        let above = first.suffix(maxSeamCharacters).split(separator: " ").filter { $0.first?.isNumber == false }.joined(separator: " ")
        guard !above.isEmpty else { return false }
        // "BAR&GRILL" and "2 Burger" look like a password when nothing is between them.
        let gap = second.first?.isNumber == true ? " " : "\n"
        return hasSecret(above + gap + second.prefix(maxSeamCharacters), isSpoken: false) && !hasSecret(above, isSpoken: false)
    }

    // MARK: Amounts

    /// Whether there is nothing in `text` but an amount, a currency or a quantity: "USD 0.00",
    /// "-US$ 3.00", "0.00 U.S. dollars", "€ 0,00 T", "USD ٠٫٠٠", "2 x". Such a line does not
    /// take the place of the one a header is about. A longer number without a currency may be
    /// a PIN.
    static func isAmountOnly(_ text: String) -> Bool { lettersBesideAmount(text) != nil }

    /// The tax letters in a line that is nothing but an amount: "A" for "USD 0.00A", and empty
    /// when there are none. `nil` when the line is something else.
    static func lettersBesideAmount(_ text: String) -> String? {
        guard fits(text) else { return nil }
        let (seen, bare) = (plainNumbers(visible(text)), plainNumbers(folded(text)))
        return readAmount(seen) ?? (bare == seen ? nil : readAmount(bare))
    }

    /// What a receipt puts behind an amount to say how it is taxed.
    private static let taxFlags: Set<String> = [
        "A", "B", "E", "F", "G", "H", "N", "O", "S", "T", "X", "Z", "TX", "NT", "NF", "TF", "FT", "FS"
    ]
    /// Text recognition does not always get the case right.
    static func isTaxFlag(_ text: some StringProtocol) -> Bool { taxFlags.contains(text.uppercased()) }

    /// The same, but in the line of an item they say that it is something else.
    private static let amountNotes: Set<String> = taxFlags.union(["TAX", "VAT", "INCL", "EA", "EACH", "CR", "DR"])

    /// Digits of every script as 0 to 9, and all the signs for a decimal point, a thousand and
    /// a minus as ".", "," and "-".
    static func plainNumbers(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
            if scalar.isASCII {
                kept.append(scalar)
            } else if scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue {
                kept.append(contentsOf: String(Int(digit)).unicodeScalars)
            } else {
                kept.append(amountMarks[scalar] ?? scalar)
            }
        }
        return String(kept)
    }

    private static let amountMarks: [Unicode.Scalar: Unicode.Scalar] = [
        "٫": ".", "。": ".", "·": ".", "٬": ",", "،": ",", "、": ",", "’": "'", "‘": "'",
        "−": "-", "–": "-", "—": "-", "‐": "-", "‒": "-", "―": "-"
    ]

    private enum AmountPart {
        /// - Parameter decimals: 0 when there are none, or too many for an amount.
        case number(digits: Int, decimals: Int)
        case sign(String, SignPlace)
        /// "T1", a tax letter with a number.
        case tag(String)
        /// A colon: "S: $0.00" is not in "S$".
        case mark
    }

    private enum SignPlace {
        /// Nothing else is in the same word.
        case alone
        /// The end of "0.00A".
        case behind
        /// The beginning of "T$0.00".
        case front
        case inside
    }

    private static func readAmount(_ line: String) -> String? {
        // Dots and dashes that lead to the amount do not count.
        guard line.filter({ $0.isLetter || $0.isNumber || isCurrencySymbol($0) }).count <= maxAmountCharacters else { return nil }
        var parts: [AmountPart] = []
        for word in line.split(separator: " ") {
            guard let found = amountParts(of: withZeros(Array(word))) else { return nil }
            parts += found
        }
        var hasNumber = false, decimals = 0, hasCurrency = false, isLong = false
        // Whether the letters are only a tax letter if there is money in the line, and if that
        // has two decimals: "12A" is a seat, "1.5L" a bottle.
        var needsMoney = false, needsCents = false
        var letters: [String] = []
        var index = 0
        while index < parts.count {
            let sign: String, place: SignPlace
            switch parts[index] {
            case .number(let digits, let found):
                hasNumber = true
                decimals = max(decimals, found)
                isLong = isLong || (digits > 2 && found == 0)
                index += 1
                continue
            case .mark:
                index += 1
                continue
            case .tag(let tag):
                guard hasNumber else { return nil }
                needsMoney = true
                letters.append(tag)
                index += 1
                continue
            case .sign(let found, let position):
                (sign, place) = (found, position)
            }
            // "U. S. dollars" is three signs, "US $" and "US dollars" are two.
            let signs = parts[index...].prefix(maxCurrencyWords).prefix { if case .sign = $0 { true } else { false } }
                .map { part -> String in if case .sign(let sign, _) = part { sign.lowercased() } else { "" } }
            if let count = (1...signs.count).reversed().first(where: { isCurrency(Array(signs.prefix($0))) }) {
                hasCurrency = true
                index += count
                continue
            }
            // "0.00 USDA" and "0.00 dollarsA": the tax letter is stuck to the currency.
            if hasNumber, let (count, flag) = currencyWithFlag(signs) {
                hasCurrency = true
                letters.append(flag)
                index += count
                continue
            }
            index += 1
            // "2 x" and "2x".
            if sign.lowercased() == "x" { continue }
            // "U.S. 0.00".
            if ["us", "usa", "uk", "eu"].contains(sign.lowercased()) {
                needsCents = true
                continue
            }
            switch place {
            case .alone where sign.count == 1, .front where sign.count == 1:
                needsMoney = needsMoney || !letters.isEmpty
            case .alone, .behind:
                // "P4$$" is the beginning of a password, and "2 Beer" is a dish.
                let isNote = amountNotes.contains(sign.uppercased())
                guard hasNumber, isNote || sign.count == 1 else { return nil }
                needsMoney = true
                needsCents = needsCents || !isNote
            case .front, .inside:
                return nil
            }
            letters.append(sign)
        }
        // "N: $0.00" is the end of "PI" and "N:", not a tax letter.
        guard letters.isEmpty || !line.contains(where: headerMarks.contains) else { return nil }
        guard letters.count <= 2, hasNumber || (hasCurrency && letters.isEmpty), hasCurrency || !isLong,
              hasCurrency || decimals >= (needsCents ? 2 : needsMoney ? 1 : 0) else { return nil }
        return letters.joined(separator: " ")
    }

    /// The numbers and the signs of one word, "U.S." as "US". `nil` for "12/21" and "555-1234",
    /// which are no amounts.
    private static func amountParts(of word: [Character]) -> [AmountPart]? {
        var parts: [AmountPart] = []
        var index = 0
        while index < word.count {
            if word[index].isNumber {
                if case .number = parts.last { return nil }
                var digits = 0, decimals: Int?
                while index < word.count {
                    if word[index].isNumber {
                        digits += 1
                        decimals = decimals.map { $0 + 1 }
                    } else if ".,'".contains(word[index]), index + 1 < word.count, word[index + 1].isNumber {
                        decimals = 0
                    } else {
                        break
                    }
                    index += 1
                }
                parts.append(.number(digits: digits, decimals: decimals.map { $0 <= 3 ? $0 : 0 } ?? 0))
            } else if word[index].isLetter {
                var sign = ""
                while index < word.count {
                    if word[index].isLetter {
                        sign.append(word[index])
                    } else if word[index] != "." || index + 1 == word.count || !word[index + 1].isLetter {
                        break
                    }
                    index += 1
                }
                parts.append(.sign(sign, .inside))
            } else {
                if isCurrencySymbol(word[index]) { parts.append(.sign(String(word[index]), .inside)) }
                if headerMarks.contains(word[index]) { parts.append(.mark) }
                index += 1
            }
        }
        guard let first = parts.first, let last = parts.last else { return parts }
        if parts.count == 1 {
            if case .sign(let sign, _) = first { return [.sign(sign, .alone)] }
            return parts
        }
        if parts.count == 2, case .sign(let sign, _) = first, sign.count == 1, sign.lowercased() != "x", !sign.allSatisfy(isCurrencySymbol),
           case .number(let digits, 0) = last, digits == 1 { return [.tag(String(word))] }
        if case .sign(let sign, _) = last { parts[parts.count - 1] = .sign(sign, .behind) }
        // "T0.00" and "T$0.00", but not "P4$$".
        if case .sign(let sign, _) = first, case .number(_, 2...) = last, parts.count == 2 || (parts.count == 3 && isSymbol(parts[1])) {
            parts[0] = .sign(sign, .front)
        }
        return parts
    }

    private static func isSymbol(_ part: AmountPart) -> Bool {
        if case .sign(let sign, _) = part { sign.allSatisfy(isCurrencySymbol) } else { false }
    }

    /// "$O.OO" as "$0.00": text recognition takes one for the other.
    private static func withZeros(_ word: [Character]) -> [Character] {
        func isZero(_ character: Character) -> Bool { character == "O" || character == "o" }
        guard word.contains(where: isZero), let point = word.lastIndex(where: { ".,".contains($0) }),
              word[(point + 1)...].prefix(while: { isZero($0) || $0.isNumber }).count == 2,
              word.allSatisfy({ isZero($0) || !$0.isLetter }) else { return word }
        return word.map { isZero($0) ? "0" : $0 }
    }

    /// - Parameter signs: in lowercase.
    private static func isCurrency(_ signs: [String]) -> Bool {
        func isName(_ signs: ArraySlice<String>) -> Bool {
            [signs.joined(), signs.joined(separator: " ")].contains {
                currencyNames.contains($0) || ($0.count == 1 && $0.allSatisfy(isCurrencySymbol)) || YapCurrencyCatalog.resolve(spoken: $0) != nil
            }
        }
        // "UK pounds", "$ US".
        return isName(signs[...]) || signs.indices.dropFirst().contains {
            (currencyRegions.contains(signs[..<$0].joined()) && isName(signs[$0...]))
                || (currencyRegions.contains(signs[$0...].joined()) && isName(signs[..<$0]))
        }
    }

    private static func currencyWithFlag(_ signs: [String]) -> (count: Int, flag: String)? {
        for count in (1...signs.count).reversed() {
            let last = signs[count - 1]
            for length in 1...2 where last.count > length + 1 && isTaxFlag(last.suffix(length)) {
                if isCurrency(signs.prefix(count - 1) + [String(last.dropLast(length))]) { return (count, String(last.suffix(length))) }
            }
        }
        return nil
    }

    private static func isCurrencySymbol(_ character: Character) -> Bool {
        character.unicodeScalars.first?.properties.generalCategory == .currencySymbol
    }

    /// "Total due USD 1,234,567.00" has no more than this, and has a word in it.
    private static let maxAmountCharacters = 48
    /// "Bosnia-Herzegovina Convertible Mark".
    private static let maxCurrencyWords = 4
    /// Without "in", which is the end of "P" and "IN:".
    private static let currencyRegions: Set<String> = [
        "us", "usa", "uk", "gb", "ca", "can", "cdn", "au", "aus", "nz", "hk", "sg", "eu", "jp", "cn", "mx", "mex", "tw", "ch"
    ]
    /// All currencies there are, by code and by name, in lowercase: `YapCurrencyCatalog` has
    /// only those it knows a rate for. A dish of the same name costs no more than the name of
    /// the item below it, and only under a secret header.
    private static let currencyNames: Set<String> = {
        var names: Set<String> = [
            "cdn", "mex", "fr", "sfr", "kč", "kc", "sh", "shs", "ksh", "kshs", "tsh", "ush", "lei", "leva", "cent", "cents", "pence",
            "ft", "din", "kn", "zlotych", "złotych", "円", "圓", "元", "원", "บาท", "руб", "р", "грн", "лв", "ден", "дин",
            // "﷼", "د.إ" and the like, without their dots.
            "ریال", "ريال", "درهم", "دينار", "جنيه", "دإ", "رس", "رق", "رع", "دك", "دب", "دا", "دت", "دم", "جم", "रु"
        ]
        let english = Locale(identifier: "en_US")
        for code in Locale.commonISOCurrencyCodes {
            names.insert(code.lowercased())
            guard let name = english.localizedString(forCurrencyCode: code) else { continue }
            let words = folded(name).lowercased().split { !$0.isLetter }.map(String.init)
            for name in [words.joined(separator: " "), words.last ?? ""] where !name.isEmpty { names.formUnion([name, name + "s"]) }
        }
        // "Code" and the like are headers before they are anything else.
        return names.filter { !headerNames.contains($0) && !headerTails.contains($0) && !isSecretWord($0) }
    }()

    // MARK: Header Readings

    /// Whether there is a colon or the like behind the last word.
    static func endsInMark(_ text: String) -> Bool {
        folded(text).reversed().prefix { !$0.isLetter && !$0.isNumber }.contains(where: headerMarks.contains)
    }

    /// Whether a value stands behind the label on the same line: "Password: demo".
    static func hasLabelAndValue(_ text: String) -> Bool {
        guard let mark = folded(text).split(whereSeparator: headerMarks.contains).dropFirst().last else { return false }
        return mark.contains { $0.isLetter || $0.isNumber } && hasSecret(text, isSpoken: false)
    }

    /// - Parameter isWrapped: the reading is two lines. A secret word somewhere in the first is
    ///   not enough then: "Chef's Secret" and "Items:" have nothing to do with each other.
    private static func endsInLabel(_ reading: String, isWrapped: Bool) -> Bool {
        // "P.I.N.:" and "T0ken:" as "pin:" and "token:".
        let words = reading.suffix(maxHeaderCharacters).split(separator: " ").map { word -> String in
            let name = squeezed(word.trimmingCharacters(in: .punctuationCharacters))
            return isSecretWord(name) ? name + (word.contains(where: headerMarks.contains) ? ":" : "") : String(word)
        }
        let line = words.joined(separator: " ")
        let names = line.lowercased().split { !$0.isLetter }.map(String.init)
        let end = line.reversed().prefix { !$0.isLetter && !$0.isNumber }
        if end.contains(where: headerMarks.contains), names.indices.contains(where: { index in
            guard headerNames.contains(names[index]) || isSecretWord(names[index]) else { return false }
            return !isWrapped || index == names.count - 1 || headerLinks.contains(names[index + 1])
        }) { return true }
        // "PIN code" is no more than "PIN".
        let short = words.filter { !headerTails.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }.joined(separator: " ")
        // `YapSensitiveText` leaves out the line below a label. Any harmless one shows whether it
        // does. Below "Wi-Fi: Guest" only a single word is, and the second line was that already.
        let below = isWrapped ? "green tea" : "tea"
        return Set([line, short]).contains { !YapSensitiveText.safeLines([$0, below]).contains(below) }
    }

    /// A tab, a line break, or a space that is not the one on the keyboard.
    private static func isBreak(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control: return (0x09...0x0D).contains(scalar.value) || scalar.value == 0x85
        case .lineSeparator, .paragraphSeparator: return true
        case .spaceSeparator: return scalar.value != 0x20
        default: return false
        }
    }

    /// "Green⇥Curry⇥$14.25" keeps its price apart: with it, a dish looks like a password.
    private static func withoutBreaks(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        var wasBreak = false
        for scalar in text.unicodeScalars {
            if isBreak(scalar) {
                wasBreak = true
                continue
            }
            if wasBreak, scalar.properties.generalCategory == .currencySymbol { kept.append(" ") }
            wasBreak = false
            kept.append(scalar)
        }
        return String(kept)
    }

    /// An escape, a null, a bell: nobody types or says one, so a text that has one is not taken
    /// at its word.
    private static func hasOddControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control && !isBreak($0) }
    }

    // MARK: Broken Words

    private static let secretWords = [
        "password", "passcode", "passphrase", "passwd", "otp", "totp", "pin", "bearer", "secret", "token", "credential",
        "authorization", "apikey"
    ]
    /// "Send it to Ken" and "group P in 2027" are not broken. With a tab in them they are.
    private static let ordinaryWhenApart: Set<String> = ["token", "pin"]

    private static func isSecretWord(_ word: String) -> Bool {
        secretWords.contains(word) || (word.hasSuffix("s") && secretWords.contains(String(word.dropLast())))
    }

    /// Lowercase letters and digits and nothing else, with "p4$$w0rd" as "password".
    private static func squeezed(_ folded: String) -> String {
        var kept = ""
        for character in folded.lowercased() {
            switch character {
            case "0": kept.append("o")
            case "1", "!": kept.append("i")
            case "3": kept.append("e")
            case "4", "@": kept.append("a")
            case "5", "$": kept.append("s")
            default: if character.isLetter || character.isNumber { kept.append(character) }
            }
        }
        return kept
    }

    /// "To.ken", "s-e-c-r-e-t": a secret word with marks inside it.
    private static func isPunctuatedSecretWord(_ folded: String) -> Bool {
        let bare = folded.trimmingCharacters(in: .punctuationCharacters)
        guard bare.utf8.count <= 40, bare.contains(where: { !$0.isLetter && !$0.isNumber }) else { return false }
        return isSecretWord(squeezed(bare))
    }

    /// The bare text with the secret words that are in pieces put back together: "pa⇥ssword"
    /// as "password", "O⇥TP⇥48⇥29" as "OTP 4829". From each word on, no more pieces are looked
    /// at than the longest secret word has letters.
    private static func mended(_ text: String) -> String {
        // Read before the letters are folded, which makes every kind of space the plain one.
        let marked = String(String.UnicodeScalarView(text.unicodeScalars.map { isBreak($0) ? "\t" : $0 }))
        var pieces: [(text: String, isBroken: Bool)] = []
        for (index, line) in marked.split(separator: "\t", omittingEmptySubsequences: false).enumerated() {
            for (position, word) in folded(String(line)).split(separator: " ").enumerated() {
                pieces.append((String(word), index > 0 && position == 0))
            }
        }
        var words: [String] = []
        var index = 0
        while index < pieces.count {
            if let (word, end) = secretWord(in: pieces, from: index) {
                words.append(word)
                index = end
                continue
            }
            let piece = pieces[index]
            if piece.isBroken, let last = words.last, last.allSatisfy(\.isNumber), piece.text.first?.isNumber == true {
                words[words.count - 1] += piece.text
            } else {
                words.append(piece.text)
            }
            index += 1
        }
        return words.joined(separator: " ")
    }

    private static func secretWord(in pieces: [(text: String, isBroken: Bool)], from start: Int) -> (word: String, end: Int)? {
        func isPart(_ character: Character) -> Bool { character.isLetter || character.isNumber || "@$!".contains(character) }
        // "(pa" and "db_pa" begin with the "pa".
        let first = pieces[start].text
        let lead = first.reversed().drop { !isPart($0) }.prefix(while: isPart).reversed()
        var joined = squeezed(String(lead))
        var isAllBroken = true
        var index = start + 1
        while !joined.isEmpty, index < pieces.count, secretWords.contains(where: { $0.count > joined.count && $0.hasPrefix(joined) }) {
            isAllBroken = isAllBroken && pieces[index].isBroken
            let body = pieces[index].text.drop { !isPart($0) }
            let part = body.prefix(while: isPart)
            guard !part.isEmpty else { return nil }
            joined += squeezed(String(part))
            let rest = body[part.endIndex...]
            if isSecretWord(joined), isAllBroken || !ordinaryWhenApart.contains(joined) { return (joined + rest, index + 1) }
            // Something follows in the same piece, so the word ends here.
            guard !rest.contains(where: isPart) else { return nil }
            index += 1
        }
        return nil
    }

    private static func scalars(of text: String, hiddenAsSpace: Bool, dropsControls: Bool) -> String {
        var kept = String.UnicodeScalarView()
        var marks = 0
        for scalar in text.unicodeScalars {
            let properties = scalar.properties
            switch properties.generalCategory {
            case .control where dropsControls && !(0x09...0x0D).contains(scalar.value):
                continue
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                kept.append(" ")
                marks = 0
            case .format, .surrogate, .privateUse, .unassigned:
                if hiddenAsSpace { kept.append(" ") }
            case .nonspacingMark, .enclosingMark, .spacingMark:
                marks += 1
                if properties.isDefaultIgnorableCodePoint {
                    if hiddenAsSpace { kept.append(" ") }
                } else if marks <= maxMarks {
                    kept.append(scalar)
                }
            default:
                marks = 0
                if properties.isDefaultIgnorableCodePoint {
                    if hiddenAsSpace { kept.append(" ") }
                } else {
                    // The empty Braille cell is a space to whoever looks at it.
                    kept.append(scalar.value == 0x2800 ? " " : scalar)
                }
            }
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// The bare letters: no accents or other marks, styled and full-width letters as plain
    /// ones, Greek and Cyrillic letters that look Latin as Latin, all digits as 0 to 9.
    private static func folded(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .spacingMark:
                continue
            case .decimalNumber where !scalar.isASCII:
                if let digit = Character(scalar).wholeNumberValue { kept.append(contentsOf: String(digit).unicodeScalars) }
            case .lowercaseLetter where scalar == "ß":
                kept.append(contentsOf: "ss".unicodeScalars)
            case .uppercaseLetter where scalar == "ẞ":
                kept.append(contentsOf: "SS".unicodeScalars)
            default:
                kept.append(lookalikes[scalar] ?? scalar)
            }
        }
        return scalars(of: String(kept), hiddenAsSpace: false, dropsControls: true)
    }

    private static let lookalikes: [Unicode.Scalar: Unicode.Scalar] = {
        let pairs = zip(
            "аеорсхуіѕјкмтвнԁԝһАЕОРСХУІЅЈКМТВНοανρικτωΑΒΕΗΙΚΜΝΟΡΤΧΥΖıɑɡøłđᴀʙᴄᴅᴇɪᴋɴᴏᴘʀꜱᴛᴡʏ".unicodeScalars,
            "aeopcxyisjkmtbhdwhAEOPCXYISJKMTBHoavpiktwABEHIKMNOPTXYZiagoldabcdeiknoprstwy".unicodeScalars
        )
        return Dictionary(uniqueKeysWithValues: Array(pairs))
    }()

    private static let digitWords: [String: String] = [
        "zero": "0", "oh": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9"
    ]

    /// "p a s s w o r d" as "password", and "four eight two nine" as "4829". `hasCode` when
    /// four or more digits were said one by one, which only codes and phone numbers are.
    private static func joiningSingles(_ text: String) -> (text: String, hasCode: Bool) {
        var words: [String] = []
        var run: [String] = []
        var hasCode = false
        func close() {
            if run.count >= 3 {
                let joined = run.map { digitWords[$0.lowercased()] ?? $0 }.joined()
                if joined.count >= 4, joined.allSatisfy(\.isNumber) { hasCode = true }
                words.append(joined)
            } else {
                words += run
            }
            run = []
        }
        for word in text.split(separator: " ") {
            let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: ",.-"))
            if digitWords[bare.lowercased()] != nil || (bare.count == 1 && bare.first.map { $0.isLetter || $0.isNumber } == true) {
                run.append(bare)
            } else {
                close()
                words.append(String(word))
            }
        }
        close()
        return (words.joined(separator: " "), hasCode)
    }

    /// The digits of the longest number, one space, dash or dot between its groups included:
    /// "482 913" has six. A day and a year next to each other are not one number.
    private static func longestDigitRun(_ text: String) -> Int {
        var longest = 0
        var groups: [Int] = []
        var group = 0
        var year = 0
        var gap = 0
        func close() {
            let isDate = groups.count == 2 && groups[0] <= 2 && groups[1] == 4 && (1900...2100).contains(year)
            if !isDate { longest = max(longest, groups.reduce(0, +)) }
            groups = []
        }
        for scalar in text.unicodeScalars {
            if let digit = scalar.isASCII ? Character(scalar).wholeNumberValue : nil {
                if group == 0 {
                    if gap > 1 { close() }
                    year = 0
                }
                group += 1
                if group <= 4 { year = year * 10 + digit }
                gap = 0
            } else {
                if group > 0 { groups.append(group) }
                group = 0
                if " .-".unicodeScalars.contains(scalar) { gap += 1 } else { gap = 2 }
                if gap > 1, !groups.isEmpty { close() }
            }
        }
        if group > 0 { groups.append(group) }
        close()
        return longest
    }

    // MARK: Links

    /// A web or mail address, a host name, a number address, or a Google Meet code. "Node.js"
    /// goes with them: better that than a joining link read out loud.
    private static func isLink(_ word: String) -> Bool {
        let plain = word.precomposedStringWithCompatibilityMapping.lowercased()
        if plain.contains("://") || plain.hasPrefix("www.") || plain.contains("%2f") || plain.contains("%3a") { return true }
        let characters = Array(plain)
        // An "@" or a "." with something on both sides of it.
        for index in characters.indices.dropFirst().dropLast() {
            if characters[index] == "@", isWordCharacter(characters[index - 1]), isWordCharacter(characters[index + 1]) { return true }
            guard characters[index] == ".", index >= 2, index + 2 < characters.count else { continue }
            if isWordCharacter(characters[index - 1]), isWordCharacter(characters[index - 2]),
               characters[index + 1].isLetter, characters[index + 2].isLetter { return true }
        }
        if characters.filter({ $0 == "." }).count >= 3, characters.allSatisfy({ $0.isNumber || ".:/".contains($0) }) { return true }
        let parts = plain.trimmingCharacters(in: .punctuationCharacters).split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [3, 4, 3] && parts.joined().allSatisfy { $0.isASCII && $0.isLetter }
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }
}

/// Goes down the lines of a receipt, or its items, and says which of them are the secret that a
/// header above them announced. Each line is looked at together with one other at most.
struct YapPY2HeaderTrail {
    private var isBelowHeader = false
    /// The last line with text on it, without its amount.
    private var above: (text: String, isPriced: Bool)?
    /// The letters beside an amount since then. A tax letter, or the "O" that "TP:" is missing.
    private var letters: String?

    /// A line that is too long to say what it is, and so what is below it.
    mutating func passUnreadable() {
        isBelowHeader = true
        above = nil
        letters = nil
    }

    /// - Parameters:
    ///   - texts: the line without its amount, in each of the ways it can be read.
    ///   - isPriced: it had an amount.
    /// - Returns: whether the line must not be shown, and whether it is a header itself.
    mutating func pass(_ texts: [String], isPriced: Bool) -> (isSecret: Bool, isHeader: Bool) {
        let seen = texts.map(YapPY2SecretScrubber.visible)
        // Blank lines, rules and lone amounts are not what a header is about.
        guard let text = seen.first(where: { $0.contains { $0.isLetter || $0.isNumber } }) else { return (isBelowHeader, false) }
        if let beside = seen.lazy.compactMap(YapPY2SecretScrubber.lettersBesideAmount).first {
            if !beside.isEmpty { letters = beside }
            return (isBelowHeader, false)
        }
        guard texts.allSatisfy(YapPY2SecretScrubber.fits) else {
            passUnreadable()
            return (true, true)
        }
        var isSecret = isBelowHeader
        // "Wi-Fi code" and "for guests:" is still the header.
        var isHeader = isBelowHeader && seen.contains(where: YapPY2SecretScrubber.endsInMark)
            || texts.contains { YapPY2SecretScrubber.isHeader($0, isPriced: isPriced) }
        for above in [above, letters.map { ($0, true) }].compactMap({ $0 }) {
            isSecret = isSecret || YapPY2SecretScrubber.hasWrappedSecret(above.text, text)
            // What "Password: demo" is about is on that line, and not below the next.
            if !isHeader, isBelowHeader || !YapPY2SecretScrubber.hasLabelAndValue(above.text) {
                isHeader = Set(seen).contains {
                    YapPY2SecretScrubber.isWrappedHeader(above.text, $0, isPriced: isPriced || above.isPriced)
                }
            }
        }
        // One letter is no secret: the "A" of "A USD 0.00".
        isBelowHeader = isHeader || (isBelowHeader && text.filter { $0.isLetter || $0.isNumber }.count == 1)
        above = (text, isPriced)
        letters = nil
        return (isSecret, isHeader)
    }
}
