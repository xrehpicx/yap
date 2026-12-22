import Foundation

// The names in Contacts, as words Yap should expect to hear and to see typed. Off until it is
// switched on, read only, and kept in memory: nothing here can be encoded, and printing any
// of it says how many names there are and not which.

/// One contact, with nothing but its names. No numbers, addresses, notes or identifiers: what
/// is not needed is not read.
public struct YapContactNameRecord: Equatable, Sendable {
    public var givenName: String
    public var familyName: String
    public var nickname: String
    public var organizationName: String
    public var phoneticGivenName: String
    public var phoneticFamilyName: String

    public init(
        givenName: String = "",
        familyName: String = "",
        nickname: String = "",
        organizationName: String = "",
        phoneticGivenName: String = "",
        phoneticFamilyName: String = ""
    ) {
        self.givenName = givenName
        self.familyName = familyName
        self.nickname = nickname
        self.organizationName = organizationName
        self.phoneticGivenName = phoneticGivenName
        self.phoneticFamilyName = phoneticFamilyName
    }
}

/// The words to listen for, the ones that matter most first.
public struct YapContactsVocabulary: Equatable, Sendable {
    public static let empty = YapContactsVocabulary(terms: [], writtenForms: [:])

    /// Names, how they are pronounced, nicknames, full names and companies, each once.
    public let terms: [String]
    /// A pronunciation in `terms`, lowercased, and the name it stands for ("shivawn" →
    /// "Siobhan"): the recognizer may be told to expect the one, and the other is written.
    public let writtenForms: [String: String]

    public var isEmpty: Bool { terms.isEmpty }
    public var count: Int { terms.count }

    /// How a name that was heard is spelled. The name itself when it has no other form.
    public func written(_ heard: String) -> String {
        writtenForms[heard.lowercased()] ?? heard
    }
}

// A name must not end up in a log because someone printed one of these.
extension YapContactNameRecord: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "YapContactNameRecord(private)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension YapContactsVocabulary: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "YapContactsVocabulary(\(count) terms)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["count": count]) }
}

public enum YapContactsVocabularyPrimer {
    /// The most words the recognizer and the keyboard are given.
    public static let maxTerms = 1_500
    /// The most contacts looked at.
    public static let maxRecords = 10_000
    static let maxTermLength = 48

    /// The vocabulary for `records`. Empty while it is switched off or Privacy Lock is on,
    /// and `records` is not even asked for then: Contacts is not touched.
    public static func vocabulary(
        from records: @autoclosure () throws -> [YapContactNameRecord],
        enabled: Bool,
        isPrivacyLocked: Bool,
        maxTerms: Int = YapContactsVocabularyPrimer.maxTerms
    ) rethrows -> YapContactsVocabulary {
        let limit = min(max(0, maxTerms), Self.maxTerms)
        guard enabled, !isPrivacyLocked, limit > 0 else { return .empty }

        // Lists in the order they are used up. A name that is also a plain word ("Will",
        // "Mark") comes last: expecting it everywhere does more harm than good.
        var names: [String] = []
        var pronunciations: [String] = []
        var nicknames: [String] = []
        var fullNames: [String] = []
        var companies: [String] = []
        var plainWords: [String] = []
        var written: [String: String] = [:]

        func file(_ term: String, in list: inout [String]) {
            if everydayNames.contains(term.lowercased()) {
                plainWords.append(term)
            } else {
                list.append(term)
            }
        }

        for record in try records().prefix(maxRecords) {
            let given = nameWords(record.givenName)
            let family = nameWords(record.familyName)
            for word in given + family { file(word, in: &names) }

            for (spoken, spelled) in [
                (nameWords(record.phoneticGivenName), given), (nameWords(record.phoneticFamilyName), family),
            ] where !spoken.isEmpty {
                let isWordForWord = spoken.count == spelled.count
                for (index, word) in spoken.enumerated() {
                    file(word, in: &pronunciations)
                    // Only where it is clear which word is which, and never over a real name.
                    if isWordForWord, key(word) != key(spelled[index]), written[word.lowercased()] == nil {
                        written[word.lowercased()] = spelled[index]
                    }
                }
            }
            for word in nameWords(record.nickname) { file(word, in: &nicknames) }
            if !given.isEmpty, !family.isEmpty {
                let isIdeographic = (given + family).allSatisfy { $0.unicodeScalars.allSatisfy(\.properties.isIdeographic) }
                fullNames.append(isIdeographic ? (family + given).joined() : (given + family).joined(separator: " "))
            }
            if let company = company(record.organizationName) { file(company, in: &companies) }
        }

        var seen = Set<String>()
        var terms: [String] = []
        for term in [names, pronunciations, nicknames, fullNames, companies, plainWords].joined() {
            guard terms.count < limit else { break }
            guard term.count <= maxTermLength, seen.insert(key(term)).inserted else { continue }
            terms.append(term)
        }

        let kept = Set(terms.map { $0.lowercased() })
        let realNames = Set(names.map { $0.lowercased() })
        return YapContactsVocabulary(
            terms: terms,
            writtenForms: written.filter { kept.contains($0.key) && !realNames.contains($0.key) }
        )
    }

    // MARK: Cleaning Up

    /// Two spellings that differ in capitals or width are one word. Accents count: José and
    /// Jose are two people.
    private static func key(_ term: String) -> String {
        term.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    /// The words of a name that are names. "Dr. Ana-María O'Neil 2" is Ana-María and O'Neil.
    static func nameWords(_ field: String) -> [String] {
        cleanWords(field).compactMap { word in
            guard word.filter(\.isLetter).count >= 2, !word.contains(where: \.isNumber),
                  !titles.contains(word.lowercased()), !placeholders.contains(word.lowercased()) else { return nil }
            return recased(word)
        }
    }

    /// A company as it is said: without its legal form, and `nil` when it is not a name.
    static func company(_ field: String) -> String? {
        var words = cleanWords(field)
        while let last = words.last, legalForms.contains(last.lowercased()) { words.removeLast() }
        let name = words.joined(separator: " ")
        let letters = name.filter(\.isLetter).count
        guard letters >= 2, name.filter(\.isNumber).count <= letters,
              !placeholders.contains(name.lowercased()) else { return nil }
        return name
    }

    /// Words without the marks and emoji around them. An address of any kind is no name, and
    /// neither is anything in the field it is in.
    private static func cleanWords(_ field: String) -> [String] {
        let text = field.precomposedStringWithCanonicalMapping
        guard !text.contains("@"), !text.contains("://"), !text.lowercased().contains("www.") else { return [] }
        return text.replacingOccurrences(of: "’", with: "'")
            .split { character in
                !(character.isLetter || character.isNumber || character == "'" || character == "-" || character == "&")
            }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'-")) }
            .filter { !$0.isEmpty }
    }

    /// "SMITH" and "smith" are Smith. "McDonald" and "JP" stay as they are.
    private static func recased(_ word: String) -> String {
        let isShouted = word.count > 3 && word == word.uppercased()
        guard isShouted || word == word.lowercased() else { return word }
        var out = ""
        var isStart = true
        for character in word {
            out += isStart ? character.uppercased() : character.lowercased()
            isStart = character == "-" || (character == "'" && out.count == 2)
        }
        return out
    }

    private static let titles: Set<String> = [
        "mr", "mrs", "ms", "mx", "dr", "prof", "sir", "jr", "sr", "ii", "iii", "iv", "phd", "md", "esq",
    ]
    private static let placeholders: Set<String> = [
        "unknown", "none", "null", "nil", "na", "n/a", "test", "contact", "name", "noname", "no", "home", "work",
        "mobile", "phone", "iphone", "office", "spam", "scam", "blocked", "untitled", "undefined", "self", "me", "the",
        "and", "of",
    ]
    private static let legalForms: Set<String> = [
        "inc", "llc", "ltd", "limited", "corp", "corporation", "co", "gmbh", "ag", "plc", "pvt", "bv", "llp", "&",
    ]
    /// Names that are said far more often as something else.
    private static let everydayNames: Set<String> = [
        "will", "mark", "grace", "may", "april", "june", "august", "hope", "faith", "joy", "rose", "lily", "daisy",
        "dawn", "summer", "autumn", "art", "bill", "bob", "chase", "chance", "chip", "dean", "drew", "frank", "gene",
        "grant", "guy", "hunter", "jack", "josh", "lance", "miles", "nick", "pat", "patience", "penny", "pierce",
        "ray", "rich", "rob", "rusty", "sandy", "skip", "sue", "sunny", "victor", "ward", "wade", "young", "long",
        "little", "good", "best", "case", "day", "king", "page", "price", "rice", "stone", "street", "waters", "west",
        "white", "black", "brown", "green", "gray", "wood", "woods", "cook", "baker", "power", "powers", "love",
        "major", "bond", "bush", "field", "fields", "head", "hill", "lane", "light", "park", "read", "small", "so",
        "an", "in", "do", "he", "she", "you", "mom", "mum", "dad",
    ]
}
