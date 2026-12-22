import Foundation

/// Finds what must not leave the place it was typed or said in: codes, cards, passwords, keys,
/// and where somebody is or lives.
///
/// The whole text is looked at, across line breaks, however it is spaced or indented. When it
/// is not clear whether something is a secret it is taken for one. Findings hold where a secret
/// is and never the secret itself.
public enum YapPrivacyScrubber {
    public enum Kind: String, CaseIterable, Sendable {
        case privateKey
        case credential
        case paymentCard
        case oneTimeCode
        case governmentNumber
        case password
        case coordinates
        case streetAddress
        case emailAddress
        case phoneNumber
        case link
        /// Longer than this looks through, so all of it counts as private.
        case uncheckedText

        /// What stands in for it.
        public var placeholder: String {
            switch self {
            case .privateKey, .credential: return "[key]"
            case .paymentCard: return "[card]"
            case .oneTimeCode: return "[code]"
            case .governmentNumber: return "[number]"
            case .password: return "[password]"
            case .coordinates: return "[location]"
            case .streetAddress: return "[address]"
            case .emailAddress: return "[email]"
            case .phoneNumber: return "[phone]"
            case .link: return "[link]"
            case .uncheckedText: return "[private]"
            }
        }
    }

    public struct Finding: Equatable, Sendable {
        public let kind: Kind
        /// In UTF-16 units.
        public let range: NSRange
    }

    /// The kinds that unlock something or pay for something.
    public static let secrets: Set<Kind> = [
        .privateKey, .credential, .paymentCard, .oneTimeCode, .governmentNumber, .password, .uncheckedText
    ]
    public static let everything = Set(Kind.allCases)
    static let maximumUTF16Length = 400_000

    // MARK: Using it

    /// What there is in `text`, in reading order, no two overlapping.
    public static func findings(in text: String, kinds: Set<Kind> = everything) -> [Finding] {
        let source = text as NSString
        guard source.length <= maximumUTF16Length else {
            return [Finding(kind: .uncheckedText, range: NSRange(location: 0, length: source.length))]
        }
        let readings = [false, true].compactMap { plainly in ReadText(text, plainly: plainly).map { (text: $0, plainly: plainly) } }
        lazy var edges = characterEdges(of: text)
        var claimed: [NSRange] = []
        var found: [Finding] = []
        // In the order of `Kind`. A stretch that is two things at once goes to the first, and
        // what it leaves over still goes to the second.
        for kind in Kind.allCases where kinds.contains(kind) {
            let again = readings.flatMap { reading in reading.text.ranges { ranges(of: kind, in: $0, plainly: reading.plainly) } }
            // Whole characters before anything is compared, so what is left over is whole as well.
            for range in YapTextSpans.merged((ranges(of: kind, in: source) + again).map { wholeCharacters($0, edges: edges) }) {
                var left = remainder(of: range, without: claimed)
                // What is left of `api_key=…` without the key is not a password.
                if kind == .password, left != [range] { left.removeAll { !looksGenerated(PlainLetters.text(source.substring(with: $0))) } }
                found += left.map { Finding(kind: kind, range: $0) }
            }
            claimed = YapTextSpans.merged(found.map(\.range))
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    public static func containsSecret(_ text: String) -> Bool {
        !findings(in: text, kinds: secrets).isEmpty
    }

    /// `text` with a placeholder for each finding.
    public static func scrub(_ text: String, kinds: Set<Kind> = everything) -> String {
        let found = findings(in: text, kinds: kinds)
        guard !found.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for finding in found.reversed() { result.replaceCharacters(in: finding.range, with: finding.kind.placeholder) }
        return result as String
    }

    /// Where each character starts, as somebody reading sees characters, and where the last ends.
    private static func characterEdges(of text: String) -> [Int] {
        var edges = [0]
        for character in text { edges.append(edges[edges.count - 1] + character.utf16.count) }
        return edges
    }

    /// `range` with all of the characters it starts and ends in. An accent or a joiner never
    /// stays behind without the letter it was on.
    private static func wholeCharacters(_ range: NSRange, edges: [Int]) -> NSRange {
        /// The first edge that is at `place` or after it.
        func index(_ place: Int) -> Int {
            var low = 0
            var high = edges.count - 1
            while low < high {
                let middle = (low + high) / 2
                if edges[middle] < place { low = middle + 1 } else { high = middle }
            }
            return low
        }
        let first = index(range.location)
        let start = edges[first] > range.location ? edges[first - 1] : edges[first]
        return NSRange(location: start, length: edges[index(NSMaxRange(range))] - start)
    }

    /// The text as it reads, for finding what was written to be overlooked: without what nobody
    /// sees and, when `plainly`, also without accents and with ordinary letters in place of ones
    /// that look like them. `sk-ab` with a control character in the middle is still that key, and
    /// `pássword:` still labels a password. Nil when that is no different from the original.
    private struct ReadText {
        private let text: NSString
        /// Where each UTF-16 unit of `text` was before, and where what it came from ended.
        private let starts: [Int]
        private let ends: [Int]

        init?(_ original: String, plainly: Bool) {
            guard original.unicodeScalars.contains(where: { !$0.isASCII || Self.isInvisible($0) }) else { return nil }
            var units: [unichar] = []
            var starts: [Int] = []
            var ends: [Int] = []
            var known: [Unicode.Scalar: String?] = [:]
            var place = 0
            var isChanged = false
            for scalar in original.unicodeScalars {
                let next = place + UTF16.width(scalar)
                defer { place = next }
                if plainly, PlainLetters.isMark(scalar) {
                    isChanged = true
                    // An accent goes with the letter it is on.
                    if ends.last == place { ends[ends.count - 1] = next }
                    continue
                }
                // Without `plainly` this is all that changes, so it does not count with it.
                if Self.isInvisible(scalar) { isChanged = isChanged || !plainly; continue }
                var letters: String?
                if plainly, !scalar.isASCII {
                    if let before = known[scalar] { letters = before } else {
                        letters = PlainLetters.of(scalar)
                        known[scalar] = .some(letters)
                    }
                }
                if letters != nil { isChanged = true }
                for unit in letters.map({ Array($0.utf16) }) ?? Array(scalar.utf16) {
                    units.append(unit)
                    starts.append(place)
                    ends.append(next)
                }
            }
            guard isChanged else { return nil }
            text = String(decoding: units, as: UTF16.self) as NSString
            self.starts = starts
            self.ends = ends
        }

        /// Tabs and line breaks are seen. Every other control character is not.
        private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
            if scalar == "\t" || scalar == "\n" || scalar == "\r" { return false }
            let category = scalar.properties.generalCategory
            return category == .control || category == .format || scalar.properties.isDefaultIgnorableCodePoint
        }

        /// What `find` finds in it, as ranges of the original.
        func ranges(_ find: (NSString) -> [NSRange]) -> [NSRange] {
            find(text).filter { $0.length > 0 }.map { range in
                let start = starts[range.location]
                return NSRange(location: start, length: ends[NSMaxRange(range) - 1] - start)
            }
        }
    }

    /// The ordinary letters that others are made of or look like.
    private enum PlainLetters {
        static func isMark(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: return true
            default: return false
            }
        }

        /// `a` for `á`, `ａ`, `𝐚`, `ⓐ` and the Cyrillic `а`. Nil for anything that is not a
        /// letter or digit in disguise, such as `½`, `…` or `か`.
        static func of(_ scalar: Unicode.Scalar) -> String? {
            // These two are signs: `37º`, `1ª`.
            if scalar.isASCII || scalar == "\u{BA}" || scalar == "\u{AA}" { return nil }
            if let letter = lookalikes[scalar] { return String(letter) }
            if scalar == "\u{DF}" || scalar == "\u{1E9E}" { return "ss" } // `paßword`
            var plain = String.UnicodeScalarView()
            for part in String(scalar).decomposedStringWithCompatibilityMapping.unicodeScalars where !isMark(part) {
                guard let letter = part.isASCII ? part : lookalikes[part], letter.properties.isAlphabetic || ("0"..."9").contains(letter) else {
                    return nil
                }
                plain.append(letter)
            }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
                return plain.isEmpty ? nil : String(plain)
            case .otherSymbol: // `ⓐ`, but not `™` or `㎏`.
                return plain.count == 1 ? String(plain) : nil
            default:
                return nil
            }
        }

        static func text(_ text: String) -> String {
            guard text.unicodeScalars.contains(where: { !$0.isASCII }) else { return text }
            return text.unicodeScalars.reduce(into: "") { if !isMark($1) { $0 += of($1) ?? String($1) } }
        }

        /// Letters that do not come apart into an ordinary one, and marks that keys and labels
        /// are written with. By number, since here they could not be told apart by eye.
        private static let lookalikes: [Unicode.Scalar: Unicode.Scalar] = {
            let table: [(Unicode.Scalar, [UInt32])] = [
                // Cyrillic, Greek, then Latin with a stroke or hook or as a small capital.
                ("a", [0x0430, 0x03B1, 0x0251, 0x2C65, 0x1D00]), ("b", [0x0180, 0x0253, 0x0299]),
                ("c", [0x0441, 0x03F2, 0x023C, 0x0188, 0x1D04]), ("d", [0x0501, 0x0111, 0x0257, 0x0256, 0x1D05]),
                ("e", [0x0435, 0x03B5, 0x0247, 0x025B, 0x1D07]), ("f", [0x0192, 0xA730]), ("g", [0x0261, 0x01E5, 0x0260, 0x0262]),
                ("h", [0x04BB, 0x0127, 0x0266, 0x029C]), ("i", [0x0456, 0x03B9, 0x0131, 0x0268, 0x0269, 0x026A]),
                ("j", [0x0458, 0x03F3, 0x0237, 0x0249, 0x1D0A]), ("k", [0x043A, 0x03BA, 0x0199, 0x1D0B]),
                ("l", [0x04CF, 0x0142, 0x019A, 0x029F]), ("m", [0x043C, 0x0271, 0x1D0D]), ("n", [0x0272, 0x019E, 0x0274]),
                ("o", [0x043E, 0x03BF, 0x03C3, 0x00F8, 0x0275, 0x1D0F]), ("p", [0x0440, 0x03C1, 0x01A5, 0x1D7D, 0xA751, 0x1D18]),
                ("q", [0x051B, 0x024B]), ("r", [0x024D, 0x027D, 0x0280]), ("s", [0x0455, 0x0282, 0x023F, 0xA731]),
                ("t", [0x0442, 0x03C4, 0x0167, 0x01AD, 0x0288, 0x1D1B]), ("u", [0x03C5, 0x0289, 0x028A, 0x1D1C]),
                ("v", [0x0475, 0x03BD, 0x028B, 0x1D20]), ("w", [0x051D, 0x0461, 0x03C9, 0x1D21]), ("x", [0x0445, 0x03C7]),
                ("y", [0x0443, 0x04AF, 0x03B3, 0x01B4, 0x024F, 0x028F]), ("z", [0x01B6, 0x0290, 0x1D22]),
                ("A", [0x0410, 0x0391, 0x023A]), ("B", [0x0412, 0x0392, 0x0243, 0x0181]), ("C", [0x0421, 0x03F9, 0x023B, 0x0187]),
                ("D", [0x0110, 0x018A, 0x0189]), ("E", [0x0415, 0x0395, 0x0246]), ("F", [0x03DC, 0x0191]), ("G", [0x050C, 0x01E4]),
                ("H", [0x041D, 0x0397, 0x0126]), ("I", [0x0406, 0x04C0, 0x0399, 0x0197]), ("J", [0x0408, 0x037F, 0x0248]),
                ("K", [0x041A, 0x039A, 0x212A, 0x0198]), ("L", [0x0141, 0x023D]), ("M", [0x041C, 0x039C]), ("N", [0x039D, 0x019D]),
                ("O", [0x041E, 0x039F, 0x00D8]), ("P", [0x0420, 0x03A1, 0x01A4]), ("Q", [0x051A]), ("R", [0x024C]), ("S", [0x0405]),
                ("T", [0x0422, 0x03A4, 0x0166, 0x01AC]), ("U", [0x0244]), ("V", [0x0474]), ("W", [0x051C]), ("X", [0x0425, 0x03A7]),
                ("Y", [0x04AE, 0x03A5, 0x024E]), ("Z", [0x0396, 0x01B5]),
                (":", [0x2236, 0xA789, 0x02D0, 0x02F8, 0xFE55, 0xFE13]), ("_", [0xFF3F]), ("-", [0x2010, 0x2011, 0xFE63, 0xFF0D])
            ]
            var letters: [Unicode.Scalar: Unicode.Scalar] = [:]
            for (letter, others) in table { for other in others { Unicode.Scalar(other).map { letters[$0] = letter } } }
            return letters
        }()
    }

    private static func remainder(of range: NSRange, without claimed: [NSRange]) -> [NSRange] {
        guard YapTextSpans.overlaps(range, anyOf: claimed) else { return [range] }
        var left: [NSRange] = []
        var start = range.location
        for other in YapTextSpans.touching(range, in: claimed) {
            if other.location > start { left.append(NSRange(location: start, length: other.location - start)) }
            start = max(start, NSMaxRange(other))
        }
        if start < NSMaxRange(range) { left.append(NSRange(location: start, length: NSMaxRange(range) - start)) }
        return left
    }

    private static func ranges(of kind: Kind, in text: NSString, plainly: Bool = false) -> [NSRange] {
        switch kind {
        case .privateKey: return keyBlocks(in: text)
        case .credential: return credentials.flatMap { $0.ranges(in: text) } + namedCredentials.flatMap { $0.ranges(in: text, group: 1) }
        case .paymentCard: return cards(in: text)
        case .oneTimeCode: return [codeAfterCue, codeRightAfterCue, codeBeforeCue].flatMap { wholeCodes($0, in: text) }
        case .governmentNumber: return governmentNumber.ranges(in: text)
        case .password: return passwords(in: text, plainly: plainly)
        case .coordinates: return coordinates(in: text)
        case .streetAddress: return YapStreetAddressDetector.ranges(in: text)
        case .emailAddress: return email.ranges(in: text)
        case .phoneNumber: return phone.ranges(in: text)
        case .link: return YapLinkDetector.ranges(in: text)
        case .uncheckedText: return []
        }
    }

    // MARK: Keys

    /// From `-----BEGIN` to the end of the `-----END` line, or to the end of the text when it
    /// was cut off. Looked for as plain text: a pattern can take forever on a line of dashes.
    private static func keyBlocks(in text: NSString) -> [NSRange] {
        var blocks: [NSRange] = []
        var start = 0
        while start < text.length {
            let rest = NSRange(location: start, length: text.length - start)
            let begin = text.range(of: "-----BEGIN", options: [.literal, .caseInsensitive], range: rest)
            guard begin.location != NSNotFound else { break }
            let body = NSRange(location: NSMaxRange(begin), length: text.length - NSMaxRange(begin))
            let end = text.range(of: "-----END", options: [.literal, .caseInsensitive], range: body)
            var stop = text.length
            if end.location != NSNotFound {
                let line = NSRange(location: NSMaxRange(end), length: text.length - NSMaxRange(end))
                let newline = text.rangeOfCharacter(from: .newlines, options: [], range: line)
                if newline.location != NSNotFound { stop = newline.location }
            }
            blocks.append(NSRange(location: begin.location, length: stop - begin.location))
            start = stop
        }
        return blocks
    }

    /// Control characters, and others that draw nothing themselves. They may have been put
    /// between the letters of a label, or between a label and what it labels.
    private static let unseen = #"\p{Cc}\p{Cf}\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180B}-\x{180F}\x{3164}\x{FE00}-\x{FE0F}\x{FFA0}"#
    /// These two take what they can and give nothing back, so the time taken stays in step with
    /// the text.
    private static let filler = "[" + unseen + "]*+"
    private static let blank = #"[\s"# + unseen + "]"

    /// Some of what is unseen counts as a letter.
    private static let wordStart = "(?:(?<=[" + unseen + #"])|(?<![\p{L}\p{N}]))"#

    /// Any of `words`, also with something unseen between two letters.
    private static func label(_ words: String) -> String {
        "(?:" + words.split(separator: "|").map { $0.map(String.init).joined(separator: filler) }.joined(separator: "|") + ")"
    }

    private static let credentials = [
        // However short it is. Only what the word is followed by in ordinary writing is let go.
        YapTrustPattern(wordStart + label("bearer") + blank + #"++(?!(?:of|bonds?|shares?|certificates?|instruments?|cheques?|checks?|tokens?|auth|authentication|authorization|scheme|is|was|has|had|and|or|who|that|which|may|must|can|will|in|on|to|for|with)(?![\p{L}\p{N}_\-]))[A-Za-z0-9._~+/=\-]+"#, ignoringCase: true),
        YapTrustPattern(#"(?<![A-Za-z0-9_\-])eyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}(?:\.[A-Za-z0-9_\-]*)?"#),
        YapTrustPattern(#"(?<![A-Za-z0-9_\-])(?:sk-|sk_|pk_|rk_|ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|glpat-|xox[abeoprs]-|hf_|npm_|AIza|ya29\.|whsec_)[A-Za-z0-9_\-]{12,}"#),
        YapTrustPattern(#"(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#),
        YapTrustPattern(#"(?<![A-Za-z0-9\-])[A-Fa-f0-9]{32,}(?![A-Za-z0-9\-])"#)
    ]
    /// Between a label and what it labels: any amount of space or empty lines.
    private static let separator = filler + #"["'”’]?"# + blank + "*+(?>:=|=>|[=:：＝])" + blank + "*+"
    /// `the key is`, with anything between the words.
    private static let says = blank + "++" + label("is") + #"[\s:"# + unseen + "]++"
    /// What `scrub` itself has put there is not a secret any more.
    private static let labelled = #"["'“‘]?+"# + blank + #"*+(?!\[(?:key|password|code|private)\])"#
    /// Group 1 is the secret. With a label like `api_key=` whatever follows is one.
    private static let namedCredentials = [
        YapTrustPattern(
            label("api|access|secret|private|auth|client|refresh|signing|encryption|consumer|webhook|bearer")
                + filler + #"[ _\-]?"# + filler + label("key|token|secret") + filler + #"[_\-]?\d{0,3}"#
                + separator + labelled + #"([^\s"',;]+)"#, ignoringCase: true),
        YapTrustPattern(
            wordStart + "(?:proxy-)?" + label("authorization") + separator + #"["'“‘]?(?:"#
                + label("bearer|basic|digest|token|negotiate|apikey") + blank + "++)?+" + labelled + #"([^\s"',;]+)"#,
            ignoringCase: true),
        YapTrustPattern(label("token|secret") + separator + labelled + #"([^\s"',;]{4,})"#, ignoringCase: true),
        YapTrustPattern(
            #"(?<=[A-Za-z0-9]_)"# + filler + label("key") + separator + labelled + #"([^\s"',;]{8,})"#, ignoringCase: true),
        YapTrustPattern(
            label("key|token|secret") + "(?:" + separator + "|" + says + ")" + labelled
                + #"((?=[^\s]{0,200}\d)[^\s"',;]{8,})"#, ignoringCase: true)
    ]

    // MARK: Numbers

    /// Thirteen to nineteen digits that check out as a card, however they are spaced out.
    private static func cards(in text: NSString) -> [NSRange] {
        struct Digit { let value: Int; let location: Int; let length: Int; let startsGroup: Bool }
        var found: [NSRange] = []
        var run: [Digit] = []

        func search() {
            defer { run.removeAll(keepingCapacity: true) }
            guard run.count >= 13 else { return }
            var start = 0
            while start + 13 <= run.count {
                var matched = 0
                if run[start].startsGroup, (2...6).contains(run[start].value) {
                    for length in stride(from: min(19, run.count - start), through: 13, by: -1)
                    where start + length == run.count || run[start + length].startsGroup {
                        if passesCardCheck(run[start..<(start + length)].map(\.value)) { matched = length; break }
                    }
                }
                if matched > 0 {
                    let first = run[start], last = run[start + matched - 1]
                    found.append(NSRange(location: first.location, length: last.location + last.length - first.location))
                }
                start += max(matched, 1)
            }
        }

        var location = 0
        var gap = true
        for scalar in (text as String).unicodeScalars {
            let length = scalar.utf16.count
            if scalar.properties.numericType == .decimal, let value = scalar.properties.numericValue {
                run.append(Digit(value: Int(value), location: location, length: length, startsGroup: gap))
                gap = false
            } else if isSpacer(scalar) {
                gap = true
            } else {
                search()
                gap = true
            }
            location += length
        }
        search()
        return found
    }

    private static func isSpacer(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .control, .dashPunctuation: return true
        default: return scalar.properties.isWhitespace || scalar.properties.isDefaultIgnorableCodePoint || scalar == "−"
        }
    }

    private static func passesCardCheck(_ digits: [Int]) -> Bool {
        guard Set(digits).count > 1 else { return false }
        var sum = 0
        for (index, digit) in digits.reversed().enumerated() {
            let value = index % 2 == 1 ? digit * 2 : digit
            sum += value > 9 ? value - 9 : value
        }
        return sum % 10 == 0
    }

    private static let spacer = #"[\s\p{Pd}"# + unseen + "]*+"
    /// What can only be about a code.
    private static let clearCodeCue: String = {
        let first = label("verification|security|confirmation|login|access|auth|authentication|authorization|2fa|mfa|sms|bank")
        let other = #"log[\s\-]?in|sign[\s\-]?in|one[\s\-]?time|two[\s\-]?factor"#
        return "(?:" + first + "|" + other + ")" + blank + "++" + label("code|pin|password|passcode|number") + "|"
            + label("otp|passcode|2fa") + "|" + label("pin") + blank + "++" + label("code|number")
    }()
    /// Those and what else says so before a colon or `is`: `Your OTP code`, `MFA:`.
    private static let clearCodeLabel = "(?:" + clearCodeCue + ")(?:[\\-\\s" + unseen + "]++" + label("code|pin|password|passcode|number") + #"\b){0,2}+|(?:"#
        + label("mfa") + #"|one[\s\-]?time|(?:two|2)[\s\-]?factor)(?="# + blank + "*+(?:[:=：＝]|" + label("is") + #"\b))"#
    /// What makes the digits next to it a code. Not a zip code, an area code or an error code.
    private static let codeCue = clearCodeCue + "|" + label("pin") + "|"
        + #"(?<!zip[ \-])(?<!area[ \-])(?<!error[ \-])(?<!status[ \-])(?<!exit[ \-])(?<!postal[ \-])(?<!country[ \-])(?<!dress[ \-])"#
        + label("code")
    private static let codeDigits = #"\d(?:"# + spacer + #"\d){3,7}"#
    /// What can hold two parts of a code together: `_`, `-` and the dashes as short as that.
    private static let joiners = #"_\-\x{2010}-\x{2013}"#
    /// `least` or more of `letters` and digits, some of each, also with hyphens in between.
    private static func mixedCode(_ letters: String, least: Int) -> String {
        "(?=[" + letters + joiners + #"]{0,40}\d)(?=[\d"# + joiners + "]{0,40}[" + letters + "])["
            + letters + "0-9](?:[" + joiners + "]?[" + letters + "0-9]){\(least - 1),39}+"
    }
    /// A code with letters in it is in capitals, unless it comes right after what it is.
    private static let codeInCapitals = "(?<![A-Z0-9])" + mixedCode("A-Z", least: 5) + "(?![A-Za-z0-9])"
    /// `COVID-19`, `SHA-256` and `6-DIGIT` are how other things are written.
    private static let notAWordAndNumber = "(?!(?:[A-Z][A-Z" + joiners + "]{1,40}[" + joiners + #"]\d{1,3}|\d{1,3}["# + joiners + "][A-Z" + joiners
        + "]{2,40})(?![A-Za-z0-9" + joiners + "]))"
    /// Nor are `10am`, `30min` and `6-digit` codes.
    private static let notAnAmount = #"(?!(?i:\d{1,4}-?(?:am|pm|st|nd|rd|th|ms|secs?|seconds?|mins?|minutes?|hrs?|hours?|days?|times?|digits?|chars?|characters?|letters?|factor|step))(?![A-Za-z0-9]))"#
    /// One of the parts that `A1B 2C3` is written in. Each has a digit, so the words after a code
    /// are not part of it. Nor are an amount, a time, a date, a phone number or an address.
    private static func codePart(_ letters: String, least: Int) -> String {
        "(?!(?i:2fa)(?![A-Za-z0-9]))" // That is the label of the next one.
            + #"(?!\d{1,4}-?(?:am|pm|st|nd|rd|th|ms|secs?|mins?|hrs?|h)(?![A-Za-z0-9]))"#
            + #"(?!(?i:\d{1,4}[\s\-]?(?:am|pm|secs?|seconds?|mins?|minutes?|hrs?|hours?|days?|weeks?|months?|times?|digits?|characters?|attempts?|tries|percent|of))(?![A-Za-z0-9]))"#
            + #"(?!\d{1,4}[\-\x{2010}-\x{2013}]\d{1,3}[\-\x{2010}-\x{2013}]\d{1,4}(?![A-Za-z0-9]))"#
            + "(?=[" + letters + joiners + #"]{0,40}\d)["# + letters + "0-9](?:[" + joiners + "]?[" + letters + "0-9]){\(least - 1),39}+"
            + #"(?![A-Za-z0-9@%]|[.,:/][A-Za-z0-9])"#
    }
    /// Two parts or more, with a letter somewhere. Without one they are found as digits.
    private static func spacedCode(_ letters: String, least: Int = 2) -> String {
        #"(?<![A-Za-z0-9])(?=[\d\s"# + joiners + unseen + "]{0,60}[" + letters + "])" + codePart(letters, least: least)
            + "(?:" + blank + "++" + codePart(letters, least: least) + "){1,7}+"
    }
    /// The rest of the word that a code was found in, and the parts after that.
    private static func rest(_ letters: String) -> String {
        "(?:[" + joiners + "]?[A-Za-z0-9])*+(?:" + blank + "++" + codePart(letters, least: 2) + "){0,7}+"
    }

    // Group 1 is the label when that comes first, and group 2 as much of the code as shows that
    // it is one. `wholeCodes` finds the rest of it.
    private static let codeAfterCue = YapTrustPattern(
        #"(?i:\b("# + codeCue + #")\b)[^\d]{0,60}?((?:"# + codeDigits + #"(?!\d)|"# + notAWordAndNumber + codeInCapitals + ")" + rest("A-Z")
            + "|" + spacedCode("A-Z", least: 3) + ")")
    private static let codeRightAfterCue: YapTrustPattern = {
        let between = #"[\s:=：＝#"'“‘(\[>–—\-"# + unseen + "]"
        let says = "(?i:" + label("is") + ")"
        // `for Yap`, before `is` or a colon.
        let about = "(?i:" + blank + "++" + label("for|from|to|of|sent|value|today|now|again|here|below") + "(?:" + blank
            + #"++[\p{L}'’]{1,20}+){0,3}(?="# + blank + "*+(?:[:=：＝]|" + label("is") + #"\b)))?"#
        return YapTrustPattern(
            #"(?i:\b("# + clearCodeLabel + #")\b)"# + about + between + "++(?:" + says + between + "++)?+(" + spacedCode("A-Za-z") + "|"
                + notAnAmount + mixedCode("A-Za-z", least: 4) + rest("A-Za-z") + #"|\d(?:"# + spacer + #"\d){5,7}(?!\d)"# + rest("A-Za-z") + ")"
                + #"|(?i:\b(?:"# + codeCue + #")\b)"# + blank + "*+(?:[:=：＝]|" + says + ")" + between + "*+()(" + spacedCode("A-Z") + "|"
                + notAnAmount + mixedCode("A-Z", least: 4) + rest("A-Z") + ")")
    }()
    private static let codeBeforeCue: YapTrustPattern = {
        let isYour = "(?i:" + blank + "++" + label("is|as") + blank + "++(?:" + label("your|the|my") + blank + #"++)?(?:[\p{L}\-]{1,20}"# + blank + "++){0,3}"
        return YapTrustPattern(
            "()(" + spacedCode("A-Z") + #"|(?:(?<!\d)"# + codeDigits + "|" + codeInCapitals + ")(?:[" + joiners + "]?[A-Za-z0-9]){0,40}+)"
                + isYour + label("code|otp|pin|passcode") + #"\b)"#
                // In small letters it takes a clear label and, so that `ios17` is none, two digits.
                + "|()(" + spacedCode("A-Za-z") + "|(?<![A-Za-z0-9])" + notAnAmount + #"(?=(?:[A-Za-z"# + joiners + #"]{0,40}\d){2})"#
                + mixedCode("A-Za-z", least: 4) + "(?![A-Za-z0-9]))" + isYour + "(?:" + clearCodeCue + #")\b)"#)
    }()

    /// What `pattern` finds, to both ends of the word it is in: all of `1234AB`, `AB-1234` and
    /// `G-482913`, and not only the digits.
    private static func wholeCodes(_ pattern: YapTrustPattern, in text: NSString) -> [NSRange] {
        var found: [NSRange] = []
        var done = 0
        for match in pattern.matches(in: text) {
            // Either way of writing it has a label and a code of its own.
            let isSecond = match.numberOfRanges > 3 && match.range(at: 4).location != NSNotFound
            let label = match.range(at: isSecond ? 3 : 1), code = match.range(at: isSecond ? 4 : 2)
            var start = code.location, end = NSMaxRange(code)
            // Nothing is gone over twice, however many labels there are in one long word.
            guard end > done else { continue }
            // A one-time password goes on to the next space, whatever is in it.
            let isPassword = text.substring(with: label).lowercased().hasSuffix("password")
            func isPart(_ place: Int) -> Bool {
                guard place >= 0, place < text.length else { return false }
                let unit = text.character(at: place)
                guard let scalar = Unicode.Scalar(unit) else { return isPassword }
                if isPassword { return !scalar.properties.isWhitespace && !"\"'“”‘’:=：＝".unicodeScalars.contains(scalar) }
                // Not every script has spaces between words.
                return unit < 0x590 && (scalar.properties.isAlphabetic || scalar.properties.numericType == .decimal)
            }
            func joins(_ place: Int) -> Bool {
                guard place > 0, place < text.length else { return false }
                let unit = text.character(at: place)
                return (unit == 0x2D || unit == 0x5F || (0x2010...0x2013).contains(unit)) && isPart(place - 1) && isPart(place + 1)
            }
            let first = max(done, label.length > 0 ? NSMaxRange(label) : 0)
            while start > first, isPart(start - 1) || start - 1 > first && joins(start - 1) { start -= 1 }
            while isPart(end) || joins(end) { end += 1 }
            found.append(NSRange(location: start, length: end - start))
            done = end
        }
        return found
    }
    private static let governmentNumber = YapTrustPattern(#"(?<![\d\-])\d{3}([ \-])\d{2}\1\d{4}(?![\d\-])"#)
    private static let phone = YapTrustPattern(
        #"(?<![\d.\-])(?:\+\d{1,3}[ .\-]?)?(?:\(\d{3}\)[ ]?|\d{3}[ .\-])\d{3}[ .\-]\d{4}(?![\d\-])|(?<!\d)\+\d(?:[ \-]?\d){7,13}(?!\d)"#)
    private static let email = YapTrustPattern(
        #"(?<![\p{L}\p{N}_.+\-])[\p{L}\p{N}_.+\-]{1,64}@[\p{L}\p{N}\-]{1,63}(?:\.[\p{L}\p{N}\-]{1,63}){1,6}"#)

    // MARK: Passwords

    private static let token = YapTrustPattern(#"\S+"#)
    private static let placeholders = YapTrustPattern(#"\[(?:key|card|code|number|password|private)\]"#)
    /// Group 1 is the password. `DB_PASSWORD=` and `password_2:` are labels as well.
    private static let namedPasswords: [YapTrustPattern] = {
        let name = "(?:" + label("password|passwd|pwd|passphrase") + #"|(?<=[_\-])"# + filler + label("pass") + ")(?:" + filler
            + #"(?:[_\-][A-Za-z0-9]{1,20}|\d{1,4}))?"#
        return [
            YapTrustPattern(label("passphrase") + separator + labelled + #"([^\r\n"']+)"#, ignoringCase: true),
            YapTrustPattern(name + separator + #""(?!\[(?:key|password)\]")([^"\r\n]{1,200})""#, ignoringCase: true),
            YapTrustPattern(name + separator + labelled + #"([^\s"']+)"#, ignoringCase: true),
            // `the password is wrong` says nothing about it.
            YapTrustPattern(
                name + #"["']?"# + says + #"["'“‘]?((?=[^\s]{0,100}[\d!@#$%^&*])[^\s"']{4,})"#, ignoringCase: true)
        ]
    }()

    /// `$24.99/Mo` has a digit, a capital and a symbol as well.
    private static let price = YapTrustPattern(#"^[$€£¥₹]\d{1,12}(?:[.,]\d{1,3}){0,4}(?:[/\-+][A-Za-z]{1,12})?$"#)

    private static func passwords(in text: NSString, plainly: Bool) -> [NSRange] {
        var found = namedPasswords.flatMap { $0.ranges(in: text, group: 1) }
        // Links have letters, digits and symbols too. They are found as links.
        let links = YapLinkDetector.ranges(in: text)
        // Nor does a label count together with what it labels, or with what stands in for that.
        let known = YapTextSpans.merged(found + placeholders.ranges(in: text))
        for range in token.ranges(in: text) where range.length >= 8 && !YapTextSpans.overlaps(range, anyOf: links) {
            found += remainder(of: range, without: known).filter { looksGenerated(text.substring(with: $0), hadAccents: plainly) }
        }
        return found
    }

    /// Whether a word mixes letters, digits and symbols the way only a password does. One that
    /// had accents has to mix them more: `Schüler*innen` and `Müller&Söhne` are words.
    private static func looksGenerated(_ word: String, hadAccents: Bool = false) -> Bool {
        let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’()[]{}<>,.;:"))
        let scalars = Array(trimmed.unicodeScalars)
        guard scalars.count >= 8, !price.isFound(in: trimmed) else { return false }
        enum Class: Hashable { case lower, upper, digit, symbol, connector, other }
        let classes = scalars.map { scalar -> Class in
            switch scalar {
            case "a"..."z": return .lower
            case "A"..."Z": return .upper
            case "0"..."9": return .digit
            case "-", "_", ".", "/", ":", ",", "'", "’", "(", ")", "–", "—": return .connector
            // `Pass` and `word` with a control character between them are two plain words.
            default: return scalar.properties.generalCategory == .control ? .connector : scalar.isASCII ? .symbol : .other
            }
        }
        let present = Set(classes).subtracting([.connector, .other])
        guard present.count >= 3, !Set(classes).contains(.other), Set(scalars).count >= 6 else { return false }
        let changes = zip(classes, classes.dropFirst()).filter { $0 != $1 }.count
        if hadAccents, changes * (present.contains(.digit) ? 3 : 2) < scalars.count { return false }
        // A symbol such as `#` or `!` inside a word is not how anything else is written.
        if classes.dropLast().contains(.symbol) { return changes >= 3 }
        // Without one, letters and digits have to alternate more than in `iPhone15ProMax`,
        // which has its digits in one place.
        let digitRuns = zip(classes, [.connector] + classes).filter { $0 == .digit && $1 != .digit }.count
        guard scalars.count >= 12 else { return false }
        return digitRuns >= 2 ? changes * 3 >= scalars.count : changes * 5 >= scalars.count * 3
    }

    // MARK: Where somebody is

    private static let fraction = #"(?:[¼½¾⅐-⅞↉]|\d{1,3}[⁄/]\d{1,3}(?!\d))"#
    /// `37.8`, `37½`, `37 1/2`, `⅛`, with or without a sign.
    private static let signedNumber = #"((?:[+\-−–]|(?:minus|negative)\s{1,3})?(?:\d{1,3}(?!\d)(?:\.\d{1,15})?(?:\s{0,2}"#
        + fraction + #")?|"# + fraction + #"))"#
    private static let degree = #"[°º˚]"#
    /// Groups 1 and 3 are the numbers, 2 and 4 their degree signs.
    private static let numberPair = YapTrustPattern(
        #"(?<![\p{L}\p{N}.$€£¥₹/\-−–¼½¾⅐-⅞])(?<!\d:)"# + signedNumber + "(" + degree + #")?(?:\s*+[,;/|]\s*+|\s++)"#
            + signedNumber + "(" + degree + #")?(?!\d|\.\d|[%:]|[¼½¾⅐-⅞])"#, ignoringCase: true)
    private static let labelledPair = YapTrustPattern(
        #"(?<!\p{L})lat(?:itude)?["']?\s*+[=:]?\s*+"# + signedNumber + degree
            + #"?[\s,;]*+["']?(?:lon|lng|long|longitude)["']?\s*+[=:]?\s*+"# + signedNumber, ignoringCase: true)
    private static let angle = #"\d{1,3}(?!\d)(?:\.\d{1,15})?(?:\s{0,2}"# + fraction + #")?[\s°º˚]*+(?:\d{1,2}(?:\.\d{1,15})?"#
        + #"(?:\s{0,2}"# + fraction + #")?[\s'′’]++(?:\d{1,2}(?:\.\d{1,15})?[\s"″”'′’]*+)?)?"#
    private static let northSouth = #"(?:north|south|[NS])"#
    private static let eastWest = #"(?:east|west|[EW])"#
    /// Either way round, with the letters before or after the numbers.
    private static let compassPair: YapTrustPattern = {
        let gap = #"[\s,;/]*+(?:and\s++)?"#
        func after(_ first: String, _ second: String) -> String {
            #"(?<![\d.])"# + angle + first + #"\b"# + gap + angle + second + #"\b"#
        }
        func before(_ first: String, _ second: String) -> String {
            #"(?<!\p{L})"# + first + #"\s*+"# + angle + gap + second + #"\s*+"# + angle
        }
        return YapTrustPattern(
            [after(northSouth, eastWest), after(eastWest, northSouth), before(northSouth, eastWest), before(eastWest, northSouth)]
                .joined(separator: "|"), ignoringCase: true)
    }()
    private static let digitGroup = YapTrustPattern(#"\d+"#)
    private static let anotherSignedNumber = YapTrustPattern(#"^\s{0,2}[\-−–]\d"#)

    private static func coordinates(in text: NSString) -> [NSRange] {
        let pairs = numberPair.matches(in: text).filter { match in
            let numbers = [1, 3].map { Coordinate(text.substring(with: match.range(at: $0))) }
            let hasDegrees = [2, 4].contains { match.range(at: $0).location != NSNotFound }
            guard Coordinate.fit(numbers[0], numbers[1]) else { return false }
            if numbers.allSatisfy({ $0.decimals >= 3 }) { return true }
            let largest = max(numbers[0].size, numbers[1].size)
            if numbers.contains(where: \.isWhole) {
                // `37 −122`. Not `+44 20`, and not `12 -21` out of a longer row of numbers.
                guard numbers.contains(where: \.isNegative) else { return false }
                if numbers.contains(where: { !$0.isWhole }) { return true }
                let end = NSMaxRange(match.range)
                let next = text.substring(with: NSRange(location: end, length: min(5, text.length - end)))
                return largest >= 10 && !anotherSignedNumber.isFound(in: next)
            }
            return numbers.contains(where: \.isSigned) || hasDegrees || largest > 90
        }.map(\.range)
        let labelled = labelledPair.matches(in: text).filter { match in
            Coordinate.fit(
                Coordinate(text.substring(with: match.range(at: 1))), Coordinate(text.substring(with: match.range(at: 2))))
        }.map(\.range)
        let compass = compassPair.ranges(in: text).filter { range in
            // `5 north 3 west` are directions. A place has degrees, a fraction, minutes or more
            // than anybody walks.
            let pair = text.substring(with: range)
            let groups = digitGroup.ranges(in: pair as NSString)
            return groups.count >= 4 || pair.unicodeScalars.contains { "°º˚.⁄/".unicodeScalars.contains($0) || Coordinate.fractions[$0] != nil }
                || groups.contains { (Int((pair as NSString).substring(with: $0)) ?? 0) >= 20 }
        }.map { trimmed($0, in: text) }
        return pairs + labelled + compass
    }

    /// Without the space at its end.
    private static func trimmed(_ range: NSRange, in text: NSString) -> NSRange {
        var length = range.length
        while length > 0, let scalar = Unicode.Scalar(text.character(at: range.location + length - 1)),
              scalar.properties.isWhitespace { length -= 1 }
        return NSRange(location: range.location, length: length)
    }

    /// One number of a pair, read as `signedNumber` found it.
    private struct Coordinate {
        let size: Double
        let decimals: Int
        let isWhole: Bool
        let isNegative: Bool
        let isSigned: Bool

        static let fractions: [Unicode.Scalar: Double] = [
            "¼": 0.25, "½": 0.5, "¾": 0.75, "⅐": 1 / 7, "⅑": 1 / 9, "⅒": 0.1, "⅓": 1 / 3, "⅔": 2 / 3, "⅕": 0.2, "⅖": 0.4,
            "⅗": 0.6, "⅘": 0.8, "⅙": 1 / 6, "⅚": 5 / 6, "⅛": 0.125, "⅜": 0.375, "⅝": 0.625, "⅞": 0.875, "↉": 0
        ]

        init(_ text: String) {
            isNegative = "-−–mMnN".contains(text.first ?? " ")
            isSigned = isNegative || text.hasPrefix("+")
            // The whole part, and after it perhaps `1/2` as two more.
            let digits = text.split { !$0.isASCII || !($0.isNumber || $0 == ".") }.map(String.init)
            let symbol = text.unicodeScalars.lazy.compactMap { Self.fractions[$0] }.first
            let isWritten = text.contains { $0 == "/" || $0 == "⁄" }
            let hasWholePart = digits.count == 3 || !isWritten && !digits.isEmpty
            var part = symbol ?? 0
            if isWritten, let top = digits.dropLast().last.flatMap(Double.init), let bottom = digits.last.flatMap(Double.init), bottom > 0 {
                part = top / bottom
            }
            size = (hasWholePart ? Double(digits[0]) ?? .infinity : 0) + part
            decimals = hasWholePart ? digits[0].split(separator: ".").dropFirst().first?.count ?? 0 : 0
            isWhole = decimals == 0 && symbol == nil && !isWritten
        }

        /// One of them can be how far north a place is and the other how far east.
        static func fit(_ first: Coordinate, _ second: Coordinate) -> Bool {
            min(first.size, second.size) <= 90 && max(first.size, second.size) <= 180
        }
    }

    // MARK: Pictures

    /// Whether a prompt may be sent to draw a picture that is to have nobody in it. Only plain
    /// English letters, digits and simple punctuation pass, so nothing can come in as an emoji
    /// or as a letter that only looks like one of these.
    public static func isSafeNonHumanImagePrompt(_ prompt: String) -> Bool {
        guard (1...2_000).contains(prompt.utf8.count), prompt.unicodeScalars.allSatisfy(isAllowedInPrompt) else { return false }
        let words = prompt.lowercased().split { !$0.isLetter }.map(String.init)
        return !words.isEmpty && !words.contains(where: humanWords.contains)
    }

    private static func isAllowedInPrompt(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", " ", "\n", ",", ".", ";", ":", "-", "'", "\"", "(", ")", "!", "?", "/", "%", "&", "+":
            return true
        default:
            return false
        }
    }

    private static let humanWords: Set<String> = [
        "human", "humans", "person", "persons", "people", "man", "men", "woman", "women", "boy", "boys",
        "girl", "girls", "child", "children", "kid", "kids", "baby", "babies", "toddler", "teenager",
        "adult", "adults", "guy", "guys", "lady", "ladies", "gentleman", "gentlemen", "face", "faces",
        "portrait", "portraits", "selfie", "selfies", "crowd", "crowds", "figure", "figures", "silhouette",
        "silhouettes", "hand", "hands", "body", "bodies", "worker", "workers", "developer", "developers",
        "doctor", "doctors", "nurse", "nurses", "teacher", "teachers", "student", "students", "couple",
        "family", "families", "mother", "father", "son", "daughter", "bride", "groom", "actor", "actress",
        "singer", "dancer", "dancers", "musician", "musicians", "soldier", "soldiers", "someone", "somebody"
    ]
}
