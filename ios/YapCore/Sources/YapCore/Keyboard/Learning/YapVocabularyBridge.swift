import Foundation

/// Takes the names and terms out of the user's own dictations, so that what Yap has heard
/// can be typed, completed and swiped.
///
/// `distill` is a pure function of its input: only single words come out, never a sentence.
/// Nothing reaches the keyboard unless the user has opted in (`isOptedIn`).
public enum YapVocabularyBridge {
    /// The most dictations read at once, newest first, and the most of each that is read.
    public static let maximumDictations = 500
    public static let maximumCharactersPerDictation = 20_000
    /// The most characters read in all.
    static let maximumTotalCharacters = 400_000
    /// An uncommon word in lowercase is a term once it has been said this often.
    public static let frequentTermCount = 3

    /// The terms in `dictations`, the most frequent first.
    ///
    /// A term is a word written with a capital where no sentence begins, one with capitals
    /// inside it (`iPhone`, `NASA`), or an uncommon word said `frequentTermCount` times.
    /// Words of ordinary English are left out: the keyboard knows them. So is anything with
    /// a digit or a symbol in it, which may be a code, a number or an address.
    ///
    /// - Parameters:
    ///   - dictations: Finished dictations, newest first.
    ///   - isCommonWord: Whether a lowercased word is ordinary English.
    public static func distill(
        _ dictations: [String],
        limit: Int = 200,
        isCommonWord: (String) -> Bool = { YapGlideLexicon.english.contains($0) }
    ) -> [YapVocabularyTerm] {
        guard limit > 0 else { return [] }
        struct Sighting {
            var count = 0
            /// How often each spelling was seen where its capitals mean something.
            var spellings: [String: Int] = [:]
        }
        var seen: [String: Sighting] = [:]
        var budget = maximumTotalCharacters

        for dictation in dictations.prefix(maximumDictations) where budget > 0 {
            let text = dictation.prefix(min(maximumCharactersPerDictation, budget))
            budget -= text.count
            var beginsSentence = true
            for piece in text.split(whereSeparator: \.isWhitespace) {
                let ends = piece.last.map { ".!?…:\n".contains($0) } ?? false
                defer { beginsSentence = ends }
                var word = piece.trimmingCharacters(in: .punctuationCharacters)
                for ending in ["'s", "’s"] where word.hasSuffix(ending) { word.removeLast(2) }
                guard word.count >= 2, let term = YapPersonalKeyboardModel.term(word) else { continue }
                seen[term.key, default: Sighting()].count += 1
                let isTitle = YapKeyboardCorrectorEngine.casePattern(of: term.display) == .title
                // The capital that begins a sentence says nothing. Any other one does.
                if !(beginsSentence && isTitle) {
                    seen[term.key]?.spellings[term.display, default: 0] += 1
                }
            }
        }

        var terms: [YapVocabularyTerm] = []
        for (key, sighting) in seen {
            let spelling = sighting.spellings
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.first?.key ?? key
            let isProper = spelling != key
            guard isProper ? spelling.count >= 2 : (key.count >= 4 && sighting.count >= frequentTermCount) else { continue }
            // "Mark" and "Apple" are in the dictionary as words. "OpenAI" never is.
            let pattern = YapKeyboardCorrectorEngine.casePattern(of: spelling)
            if pattern != .mixed, isCommonWord(key) { continue }
            terms.append(YapVocabularyTerm(text: spelling, count: sighting.count))
        }
        return Array(
            terms.sorted { $0.count != $1.count ? $0.count > $1.count : $0.text < $1.text }.prefix(limit)
        )
    }

    /// Distills `dictations` and adds the terms to the model. Handing over the same
    /// dictations again changes nothing.
    ///
    /// - Parameter isOptedIn: The user has switched on learning from dictations. Without it
    ///   the dictations are not even read.
    /// - Returns: how many terms were new to the model.
    @discardableResult
    public static func learn(
        from dictations: [String],
        into model: YapPersonalKeyboardModel,
        isOptedIn: Bool,
        limit: Int = 200
    ) -> Int {
        guard isOptedIn, model.allowsLearning(isSensitiveField: false) else { return 0 }
        return model.adoptVocabulary(distill(dictations, limit: limit), isSensitiveField: false)
    }
}
