import Foundation
import NaturalLanguage
import YapCore

// Apple's own sentence and word vectors, on this device.
//
// This is its own target, not part of YapCore, on purpose: whatever YapCore imports is linked
// into Yap Keyboard, the Live Activity and the Lock Screen camera as well. Only the Yap app
// links YapSemantics.

/// The vectors that come with the system. Nothing is downloaded and nothing is sent: a language
/// the system has no model for simply has none, and is searched by its words.
public final class YapAppleEmbeddings: SentenceEmbeddingProviding, @unchecked Sendable {
    public static let shared = YapAppleEmbeddings()

    private struct Models {
        var sentence: NLEmbedding?
        var word: NLEmbedding?
    }

    /// Apple does not say that an embedding may be asked from two threads at once.
    private let mutex = NSLock()
    private var models: [String: Models] = [:]

    public init() {}

    private func withModels<T>(_ language: String, _ body: (Models) -> T) -> T {
        mutex.lock()
        defer { mutex.unlock() }
        if let known = models[language] { return body(known) }
        let code = NLLanguage(rawValue: language)
        let made = Models(sentence: NLEmbedding.sentenceEmbedding(for: code), word: NLEmbedding.wordEmbedding(for: code))
        models[language] = made
        return body(made)
    }

    public func hasSentenceVectors(for language: String) -> Bool {
        withModels(language) { $0.sentence != nil }
    }

    /// English unless it is clearly something else: a few spoken words are easily taken for Dutch.
    public func language(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        var language = NLLanguage.english
        if let (likely, confidence) = recognizer.languageHypotheses(withMaximum: 1).first, confidence >= 0.8 {
            language = likely
        }
        let isKnown = withModels(language.rawValue) { $0.sentence != nil || $0.word != nil }
        return isKnown ? language.rawValue : nil
    }

    public func sentenceVector(for text: String, language: String) -> [Float]? {
        guard !text.isEmpty else { return nil }
        return withModels(language) { $0.sentence?.vector(for: text)?.map(Float.init) }
    }

    public func hasWordVectors(for language: String) -> Bool {
        withModels(language) { $0.word != nil }
    }

    public func wordVector(for word: String, language: String) -> [Float]? {
        // German nouns and names are listed only with their capital.
        withModels(language) { ($0.word?.vector(for: word) ?? $0.word?.vector(for: word.capitalized))?.map(Float.init) }
    }
}
