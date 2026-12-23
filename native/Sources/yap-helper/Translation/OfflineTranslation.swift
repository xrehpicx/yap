import Foundation
import NaturalLanguage
import os

// Translating on this Mac: a dictation on its way to where it is pasted, and subtitles under
// what Ambient and meetings heard in another language. Nothing here goes online: a pair that is
// not installed is never asked for, and a pack is only downloaded from its button in Settings.

/// A language to translate from or to. Two tags are the same language when the language and the
/// script are: a pack for "en-US" does for "en-GB", but Simplified Chinese is not Traditional.
struct TranslationLanguage: Hashable, Sendable {
    let tag: String
    private let key: String

    init?(_ tag: String) {
        let clean = tag.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-")
        let language = Locale.Language(identifier: clean)
        guard let code = language.languageCode, code.isISOLanguage,
              !["und", "mul", "zxx", "mis"].contains(code.identifier) else { return nil }
        // "zh-TW" does not say which script it means; its long form, "zh-Hant-TW", does.
        let script = language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
        self.tag = language.minimalIdentifier
        self.key = "\(code.identifier(.alpha2) ?? code.identifier)-\(script?.identifier ?? "")".lowercased()
    }

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }

    static let english = TranslationLanguage("en")!

    /// The languages Apple's Translation framework offers, in the order of their tags.
    static let offered: [TranslationLanguage] = [
        "ar", "da", "de", "en", "es", "fi", "fr", "he", "hi", "id", "it", "ja", "ko", "ms", "nb", "nl", "pl", "pt",
        "ru", "sv", "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant",
    ].compactMap { TranslationLanguage($0) }

    var locale: Locale.Language { Locale.Language(identifier: tag) }

    /// The two letters a speech model knows it by: "es".
    var code: String { locale.languageCode?.identifier(.alpha2) ?? String(tag.prefix(2)) }

    /// "ES", as a chip shows it.
    var badge: String { code.uppercased() }

    func displayName(in locale: Locale = .current) -> String {
        locale.localizedString(forIdentifier: tag) ?? tag
    }
}

enum TranslationPackStatus: Equatable, Sendable {
    case installed
    /// Apple has a pack for it. Only the user's own click downloads one.
    case downloadable
    case unsupported
    /// Not known: macOS before 15, or the system did not answer.
    case unavailable

    /// Why a pair cannot be translated now. Nil when it can. Only a pack that could be
    /// installed is called missing: there is no sending anybody to Settings for the others.
    func problem(from source: TranslationLanguage, to target: TranslationLanguage) -> TranslationFailure? {
        switch self {
        case .installed: return nil
        case .downloadable: return .packMissing(source == .english ? target : source)
        case .unsupported, .unavailable: return .failed
        }
    }
}

enum TranslationFailure: Error, Equatable, Sendable {
    case packMissing(TranslationLanguage)
    case failed
}

/// Apple's framework, or a stand-in in a test.
protocol OfflineTranslating: Sendable {
    func status(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationPackStatus
    /// Only called for a pair that is installed. Never goes online. `isWanted` is asked again right
    /// before the words are handed to the system: something may have locked by then.
    func translate(
        _ text: String, from source: TranslationLanguage, to target: TranslationLanguage,
        while isWanted: @escaping @Sendable () -> Bool
    ) async throws -> String
}

extension OfflineTranslating {
    /// The one way to a translation: asks whether the pair is installed right before each piece,
    /// and goes no further when it is not. All of the text, or none of it.
    func translateIfInstalled(
        _ text: String, from source: TranslationLanguage, to target: TranslationLanguage,
        while isWanted: @escaping @Sendable () -> Bool = { true }
    ) async throws -> String {
        var translated = ""
        for piece in TranslationPieces.split(text) {
            if !piece.body.isEmpty {
                try TranslationLeave.check(isWanted)
                if let problem = await status(from: source, to: target).problem(from: source, to: target) { throw problem }
                try TranslationLeave.check(isWanted)
                let answer = try await translate(piece.body, from: source, to: target, while: isWanted)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                try TranslationLeave.check(isWanted)
                guard !answer.isEmpty else { throw TranslationFailure.failed }
                translated += answer
            }
            translated += piece.separator
        }
        return translated
    }
}

enum TranslationLeave {
    /// Asked after every wait on the way to a translation. Throws when it is not to go on.
    static func check(_ isWanted: () -> Bool) throws {
        try Task.checkCancellation()
        guard isWanted() else { throw CancellationError() }
    }
}

/// One translation that waits for the system to hand over a session, which macOS 15 does some
/// time after it was asked, or never. Answered exactly once: by the session, by its time running
/// out, or by its caller giving up. A session that comes after that is given nothing.
@MainActor
final class HostedTranslationJob {
    private let source: TranslationLanguage
    private let target: TranslationLanguage
    private let isWanted: @Sendable () -> Bool
    private let status: @Sendable () async -> TranslationPackStatus
    private var continuation: CheckedContinuation<String, any Error>?
    private var isAnswered = false
    /// Set the moment the caller gives up, before the main actor gets to answer it.
    private let hasGivenUp = OSAllocatedUnfairLock(initialState: false)

    init(
        from source: TranslationLanguage, to target: TranslationLanguage, while isWanted: @escaping @Sendable () -> Bool,
        status: @escaping @Sendable () async -> TranslationPackStatus
    ) {
        self.source = source
        self.target = target
        self.isWanted = isWanted
        self.status = status
    }

    /// Asks for a session with `start`, and waits.
    func answer(within limit: TimeInterval, start: () -> Void) async throws -> String {
        try Task.checkCancellation()
        let timer = Task {
            try? await Task.sleep(for: .seconds(limit))
            if !Task.isCancelled { finish(.failure(TranslationFailure.failed)) }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                continuation = $0
                start()
            }
        } onCancel: {
            hasGivenUp.withLock { $0 = true }
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    /// The session came. All that was asked before is asked again, as that was a while ago.
    func run(_ translate: @MainActor () async throws -> String) async {
        do {
            try check()
            if let problem = await status().problem(from: source, to: target) { throw problem }
            try check()
            let answer = try await translate()
            try check()
            finish(.success(answer))
        } catch {
            finish(.failure(error))
        }
    }

    private func check() throws {
        guard !isAnswered, !hasGivenUp.withLock({ $0 }) else { throw CancellationError() }
        try TranslationLeave.check(isWanted)
    }

    private func finish(_ answer: Result<String, any Error>) {
        guard !isAnswered else { return }
        isAnswered = true
        continuation?.resume(with: answer)
        continuation = nil
    }
}

/// Names the language a text is in, on this Mac. Nil when it cannot tell: a guess would put a
/// wrong line under what somebody said, or paste a translation of something else.
enum SpokenLanguageDetector {
    /// Short words in Latin letters look alike in a dozen languages.
    static let fewestLatinLetters = 8
    static let fewestOtherLetters = 3

    static func language(of text: String) -> TranslationLanguage? {
        let letters = text.unicodeScalars.filter { $0.properties.isAlphabetic }
        let latin = letters.filter { $0.value < 0x250 }.count
        guard latin >= fewestLatinLetters || letters.count - latin >= fewestOtherLetters else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first else { return nil }
        guard best.value >= (letters.count < 20 ? 0.8 : 0.6) else { return nil }
        return TranslationLanguage(best.key.rawValue)
    }
}

/// Cuts a text where a translation may be put back together: at its line breaks, which make its
/// lists and paragraphs, and between sentences where a line is long.
enum TranslationPieces {
    struct Piece: Equatable, Sendable {
        let body: String
        /// What stands between this piece and the next.
        let separator: String
    }

    static let longest = 1_200

    static func split(_ text: String, longest: Int = longest) -> [Piece] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return lines.enumerated().flatMap { index, line -> [Piece] in
            let end = index == lines.count - 1 ? "" : "\n"
            let parts = pieces(of: line.trimmingCharacters(in: .whitespaces), longest: max(1, longest))
            return parts.enumerated().map { Piece(body: $1, separator: $0 == parts.count - 1 ? end : " ") }
        }
    }

    private static func pieces(of line: String, longest: Int) -> [String] {
        guard line.count > longest else { return [line] }
        let sentences = pack(line, by: .sentence, longest: longest)
        return sentences.allSatisfy { $0.count <= longest } ? sentences : pack(line, by: .word, longest: longest)
    }

    private static func pack(_ line: String, by unit: NLTokenUnit, longest: Int) -> [String] {
        let tokenizer = NLTokenizer(unit: unit)
        tokenizer.string = line
        let starts = tokenizer.tokens(for: line.startIndex..<line.endIndex).map(\.lowerBound).dropFirst()
        var parts: [String] = []
        var from = line.startIndex
        var last = line.startIndex
        for start in Array(starts) + [line.endIndex] {
            if line.distance(from: from, to: start) > longest, last > from {
                parts.append(line[from..<last].trimmingCharacters(in: .whitespaces))
                from = last
            }
            last = start
        }
        parts.append(line[from...].trimmingCharacters(in: .whitespaces))
        return parts.filter { !$0.isEmpty }
    }
}

/// The system's translation service can fail to answer at all, and a dictation is waiting to be
/// pasted, so no question to it is without a limit.
enum TranslationDeadline {
    /// What `work` comes to, or nil once `seconds` have passed. Returns then even when `work`
    /// takes no notice of being cancelled.
    static func value<Value: Sendable>(
        within seconds: TimeInterval, _ work: @escaping @Sendable () async -> Value
    ) async -> Value? {
        await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            let task = Task { answer.give(await work()) }
            Task {
                try? await Task.sleep(for: .seconds(max(0, seconds)))
                if answer.give(nil) { task.cancel() }
            }
        }
    }

    private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value?, Never>?

        init(_ continuation: CheckedContinuation<Value?, Never>) { self.continuation = continuation }

        @discardableResult
        func give(_ value: Value?) -> Bool {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: value)
            return waiting != nil
        }
    }
}
