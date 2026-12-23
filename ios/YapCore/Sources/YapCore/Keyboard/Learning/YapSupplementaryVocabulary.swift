import Foundation

/// The user's text shortcuts and the names in their contacts, ready for both the QuickType
/// bar and the glide decoder.
///
/// The extension fills it from `UILexicon` and, where it has access, from Contacts. It is
/// only ever held in memory: iOS hands it over again each time the keyboard starts.
public struct YapSupplementaryVocabulary: Equatable, Sendable {
    /// The most shortcuts and names that are kept.
    public static let maximumEntries = 5_000

    /// For `YapTypingSessionCoordinator.updateSupplementaryLexicon`.
    public let entries: [YapSupplementaryLexiconEntry]
    /// Every word of every name, as it is written, in the order given.
    public let names: [String]
    /// Lowercased shortcut to what it expands to.
    public let shortcuts: [String: String]

    public init(lexicon: [YapSupplementaryLexiconEntry], contactNames: [String] = []) {
        var entries: [YapSupplementaryLexiconEntry] = []
        var names: [String] = []
        var shortcuts: [String: String] = [:]
        var seen = Set<String>()

        func addName(_ name: String) {
            for word in YapKeyboardCorrectorEngine.words(in: name) {
                guard let term = YapPersonalKeyboardModel.term(word), term.display.count >= 2,
                      seen.insert(term.key).inserted
                else { continue }
                names.append(term.display)
            }
        }

        let contacts = contactNames.map { YapSupplementaryLexiconEntry(userInput: $0, documentText: $0) }
        for entry in (lexicon + contacts).prefix(Self.maximumEntries) {
            let input = entry.userInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let output = entry.documentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !input.isEmpty, !output.isEmpty else { continue }
            entries.append(YapSupplementaryLexiconEntry(userInput: input, documentText: output))
            if YapKeyboardEditDistance.normalized(input) == YapKeyboardEditDistance.normalized(output) {
                addName(output)
            } else if !input.contains(where: \.isWhitespace) {
                shortcuts[YapKeyboardEditDistance.normalized(input)] = output
            }
        }
        self.entries = entries
        self.names = names
        self.shortcuts = shortcuts
    }

    /// The names as words a glide can spell. `nil` when there are none. A name that is also an
    /// everyday word is left to the language's own list, which writes it in lowercase.
    public var glideLexicon: YapGlideLexicon? {
        let lexicon = YapGlideLexicon(userWords: names.filter { YapGlideLexicon.shouldKeepUserTerm($0) })
        return lexicon.count > 0 ? lexicon : nil
    }
}

extension YapGlideDecoder {
    /// The most of the user's own words that are added to the language's.
    static let maximumPersonalWords = 2_000

    /// A decoder for this user: the language's words, their names and learned terms, the
    /// words they type that the language's list lacks, and what their corrections taught.
    ///
    /// Keep it and use it for every swipe. New corrections and thumb drift count at once;
    /// make a new one to pick up new words, or when Privacy Lock or learning is switched.
    ///
    /// - Parameter terms: Names and terms as they are written, such as
    ///   `YapKeyboardCorrectorEngine.vocabularyTerms` or `YapSupplementaryVocabulary.names`.
    ///   One that is an everyday word with a first capital is left out: at the rank a user's
    ///   word is given, "Test" would come out of every swipe of "test".
    public static func personal(
        language: YapGlideLexicon = .english, terms: [String] = [], model: YapPersonalKeyboardModel?
    ) -> YapGlideDecoder {
        var own = terms.filter { YapGlideLexicon.shouldKeepUserTerm($0, against: language) }
            .map { (word: $0, rank: YapGlideLexicon.userWordRank) }
        for word in model?.frequentWords(limit: maximumPersonalWords) ?? [] where !language.contains(word) {
            own.append((word, YapGlideLexicon.userWordRank))
        }
        let lexicon = YapGlideLexicon(entries: own)
        return YapGlideDecoder(lexicons: lexicon.count > 0 ? [language, lexicon] : [language], personalization: model)
    }
}
