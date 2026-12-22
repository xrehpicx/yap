import Foundation

// What the four PY2 engines share: the two locks, and one check for text that is about to be
// read out loud or shown on a receipt. Foundation only. Nothing here is stored or logged.

/// Privacy Lock and the Vault, as far as they are known right now.
///
/// `nil` is "not known", and is treated as locked.
public struct YapPY2Gate: Equatable, Sendable {
    public var privacyLockEnabled: Bool?
    public var vaultLocked: Bool?

    public init(privacyLockEnabled: Bool?, vaultLocked: Bool?) {
        self.privacyLockEnabled = privacyLockEnabled
        self.vaultLocked = vaultLocked
    }

    public init(_ state: YapSeamlessPrivacyState?) {
        self.init(privacyLockEnabled: state?.privacyLockEnabled, vaultLocked: state?.vaultLocked)
    }

    /// Both are known to be off.
    public var isOpen: Bool { privacyLockEnabled == false && vaultLocked == false }

    public static let open = YapPY2Gate(privacyLockEnabled: false, vaultLocked: false)
    public static let unknown = YapPY2Gate(privacyLockEnabled: nil, vaultLocked: nil)
}

/// Keeps passwords, codes, tokens, card numbers and joining links out of what is said or shown.
///
/// The words are judged by `YapSensitiveText` and `YapClipSecretScanner`. What is added here is
/// how the text is read before that: characters nobody can see, accents piled on letters, look-
/// alike letters and codes spelled out ("four eight two nine") would each hide a secret from
/// them. A text is read a fixed number of times, and one longer than `maxBytes` is left out
/// whole, so the time grows with the length of the text and nothing else.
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

    /// The words that are not a link or an address, with everything invisible still in them.
    static func withoutLinks(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { !isLink(visible($0)) && !isLink(folded($0)) }
            .joined(separator: " ")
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

    static func fits(_ text: String) -> Bool { text.utf8.prefix(maxBytes + 1).count <= maxBytes }

    /// One line of what can be seen: no control or format characters, single spaces.
    static func visible(_ text: String) -> String {
        scalars(of: text, hiddenAsSpace: false, dropsControls: false)
    }

    // MARK: Judging

    /// - Parameter isSpoken: also refuse long numbers without a label. Read out loud they are
    ///   a code, a phone number or a meeting ID, and no use to anyone listening.
    static func hasSecret(_ text: String, isSpoken: Bool) -> Bool {
        guard fits(text) else { return true }
        let plain = visible(text)
        let bare = folded(text)
        let (joined, hasSpelledCode) = joiningSingles(bare)
        // The same text, read as each of the ways a secret can be hidden in it.
        var readings = [plain]
        for other in [scalars(of: text, hiddenAsSpace: true, dropsControls: false), bare, joined]
        where !readings.contains(other) {
            readings.append(other)
        }
        if isSpoken, hasSpelledCode || readings.contains(where: { longestDigitRun($0) >= 6 }) { return true }
        return readings.contains {
            YapSensitiveText.containsSecret($0) || YapClipSecretScanner.findsSecret(in: $0)
        }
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
            default:
                kept.append(lookalikes[scalar] ?? scalar)
            }
        }
        return scalars(of: String(kept), hiddenAsSpace: false, dropsControls: true)
    }

    private static let lookalikes: [Unicode.Scalar: Unicode.Scalar] = {
        let pairs = zip(
            "аеорсхуіѕјкмтвнАЕОРСХУІЅЈКМТВНοανρικτΑΒΕΗΙΚΜΝΟΡΤΧΥΖ".unicodeScalars,
            "aeopcxyisjkmtbhAEOPCXYISJKMTBHoavpiktABEHIKMNOPTXYZ".unicodeScalars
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
