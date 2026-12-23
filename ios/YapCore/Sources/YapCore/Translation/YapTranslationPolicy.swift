import Foundation
import NaturalLanguage

// What Yap translates, and what it leaves as it was said: a finished dictation on its way out,
// and the turns Ambient and meetings show. `YapOfflineTranslationEngine` does the translating.
// Nothing here goes online, and nothing here is saved but the switches.
//
// The keyboard and the Live Activity link YapCore too, so this file must not import
// Translation: the framework is the app's alone.

// MARK: - Names

public extension YapTranslationLanguage {
    static let english = YapTranslationLanguage("en")!

    /// The languages Apple's Translation framework offers, in the order of their tags. Which
    /// of them are on this iPhone is another matter: the app asks the system.
    static let offered: [YapTranslationLanguage] = [
        "ar", "da", "de", "en", "es", "fi", "fr", "he", "hi", "id", "it", "ja", "ko", "ms", "nb", "nl", "pl", "pt",
        "ru", "sv", "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant"
    ].compactMap { YapTranslationLanguage($0) }

    /// "HI", "ZH": the language as a chip shows it.
    var badge: String {
        (localeLanguage.languageCode?.identifier(.alpha2) ?? String(tag.prefix(2))).uppercased()
    }

    /// The pack to name when this pair is not installed. Apple translates by way of English, so
    /// where one side is English it is the other that is missing.
    func pack(for target: YapTranslationLanguage) -> YapTranslationLanguage { self == .english ? target : self }

    /// "Hindi", in the user's own language.
    func displayName(in locale: Locale = .current) -> String {
        locale.localizedString(forIdentifier: tag) ?? tag
    }

    /// The language the iPhone is set to, or English when that is not one to translate to.
    static func device(preferred: [String] = Locale.preferredLanguages) -> YapTranslationLanguage {
        preferred.lazy.compactMap { YapTranslationLanguage($0) }.first { offered.contains($0) }.map { device in
            offered.first { $0 == device } ?? device
        } ?? .english
    }
}

/// Whether two languages can be translated between without going online.
public enum YapTranslationPackStatus: String, Equatable, Sendable {
    case installed
    /// Apple has a pack for it. Only the user's own tap downloads one.
    case downloadable
    case unsupported
    /// Not known: iOS before 18, or the system did not answer.
    case unavailable
}

// MARK: - What Language It Is

/// Names the language a text is in, on this iPhone. `nil` when it cannot tell: a guess would
/// put a wrong line under what somebody said, or paste a translation of something else.
public enum YapTurnLanguageDetector {
    /// Short words in Latin letters look alike in a dozen languages.
    static let fewestLatinLetters = 8
    static let fewestOtherLetters = 3

    public static func language(of text: String) -> YapTranslationLanguage? {
        let letters = text.unicodeScalars.filter { $0.properties.isAlphabetic }
        let latin = letters.filter { $0.value < 0x250 }.count
        guard latin >= fewestLatinLetters || letters.count - latin >= fewestOtherLetters else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first else { return nil }
        guard best.value >= (letters.count < 20 ? 0.8 : 0.6) else { return nil }
        return YapTranslationLanguage(best.key.rawValue)
    }
}

// MARK: - Dictation

/// "Speak Hindi, paste English": the switch, and between which languages. In the App Group.
public struct YapDictationTranslationSettings: Equatable, Sendable {
    public static let enabledKey = "yap.translation.dictation.enabled"
    public static let sourceKey = "yap.translation.dictation.source"
    public static let targetKey = "yap.translation.dictation.target"
    /// What `sourceTag` says when Yap is to find out by itself.
    public static let automatic = "auto"

    public var isEnabled: Bool
    public private(set) var sourceTag: String
    public private(set) var targetTag: String

    /// A tag that is no language is the default's: a switch that is on always has a target.
    public init(isEnabled: Bool = false, sourceTag: String = automatic, targetTag: String = "en") {
        self.isEnabled = isEnabled
        self.sourceTag = YapTranslationLanguage(sourceTag)?.tag ?? Self.automatic
        self.targetTag = YapTranslationLanguage(targetTag)?.tag ?? "en"
    }

    /// `nil`: whatever the words turn out to be in.
    public var source: YapTranslationLanguage? {
        get { YapTranslationLanguage(sourceTag) }
        set { sourceTag = newValue?.tag ?? Self.automatic }
    }

    public var target: YapTranslationLanguage {
        get { YapTranslationLanguage(targetTag) ?? .english }
        set { targetTag = newValue.tag }
    }

    /// "HI → EN · Offline", or "Auto → EN · Offline" until something has been said.
    public func badge(from heard: YapTranslationLanguage? = nil) -> String {
        "\((heard ?? source)?.badge ?? "Auto") → \(target.badge) · Offline"
    }

    public static func load(from defaults: UserDefaults) -> YapDictationTranslationSettings {
        YapDictationTranslationSettings(
            isEnabled: defaults.object(forKey: enabledKey) as? Bool ?? false,
            sourceTag: defaults.string(forKey: sourceKey) ?? automatic,
            targetTag: defaults.string(forKey: targetKey) ?? "en"
        )
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(isEnabled, forKey: Self.enabledKey)
        defaults.set(sourceTag, forKey: Self.sourceKey)
        defaults.set(targetTag, forKey: Self.targetKey)
    }
}

/// A dictation as it goes out: translated, or as it was said and why.
public struct YapDictationTranslation: Equatable, Sendable, YapPrivateContent {
    public enum Outcome: Equatable, Sendable {
        case translated(from: YapTranslationLanguage)
        /// Off, already in the language wanted, or too short to say which language it is.
        case notNeeded
        case missingPack(YapTranslationLanguage)
        case privacyLocked
        case failed
    }

    public let text: String
    public let outcome: Outcome

    public init(text: String, outcome: Outcome) {
        self.text = text
        self.outcome = outcome
    }

    public var isTranslated: Bool {
        if case .translated = outcome { return true }
        return false
    }

    /// What to tell the user, when their words went out as they said them and they may wonder.
    public var notice: String? {
        switch outcome {
        case .translated, .notNeeded: return nil
        case .missingPack(let language):
            return "Not translated: the offline \(language.displayName()) pack isn’t installed. Get it in Settings → Dictation & Correction."
        case .privacyLocked: return "Not translated while Privacy Lock is on."
        case .failed: return "Couldn’t translate that. It’s here as you said it."
        }
    }
}

public extension YapOfflineTranslationEngine {
    /// The finished dictation in the language it is to be pasted in. Whatever goes wrong, the
    /// words come back as they were said: a dictation is never lost to its translation, and
    /// never half translated.
    func translateDictation(
        _ text: String, settings: YapDictationTranslationSettings,
        detect: (String) -> YapTranslationLanguage? = YapTurnLanguageDetector.language(of:)
    ) async -> YapDictationTranslation {
        let asSaid = { YapDictationTranslation(text: text, outcome: $0) }
        guard settings.isEnabled, let source = settings.source ?? detect(text), source != settings.target else {
            return asSaid(.notNeeded)
        }
        var translated = ""
        for piece in YapTranslationPieces.split(text) {
            guard !piece.body.isEmpty else {
                translated += piece.separator
                continue
            }
            switch await translateOnce(piece.body, from: source, to: settings.target) {
            case .success(let translation): translated += translation.translatedText + piece.separator
            case .failure(let failure): return asSaid(Self.outcome(of: failure))
            }
        }
        guard !translated.isEmpty else { return asSaid(.notNeeded) }
        return YapDictationTranslation(text: translated, outcome: .translated(from: source))
    }

    private static func outcome(of failure: YapTranslationFailure) -> YapDictationTranslation.Outcome {
        switch failure {
        case .sameLanguage, .nothingToTranslate: return .notNeeded
        case .packsMissing(let languages): return languages.first.map { .missingPack($0) } ?? .failed
        case .privacyLocked: return .privacyLocked
        case .tooLong, .superseded, .failed: return .failed
        }
    }
}

/// Cuts a text where a translation may be put back together: at its line breaks, which make
/// its lists and paragraphs, and between sentences where a line is long.
public enum YapTranslationPieces {
    public struct Piece: Equatable, Sendable {
        public let body: String
        /// What stands between this piece and the next.
        public let separator: String
    }

    public static let longest = 1_200

    public static func split(_ text: String, longest: Int = longest) -> [Piece] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return lines.enumerated().flatMap { index, line -> [Piece] in
            let end = index == lines.count - 1 ? "" : "\n"
            let parts = sentences(of: line, longest: max(1, longest))
            return parts.enumerated().map { Piece(body: $1, separator: $0 == parts.count - 1 ? end : " ") }
        }
    }

    private static func sentences(of line: String, longest: Int) -> [String] {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.count > longest else { return [line] }
        var parts: [String] = []
        for unit in [NLTokenUnit.sentence, .word] {
            parts = pack(line, by: unit, longest: longest)
            if parts.allSatisfy({ $0.count <= longest }) { break }
        }
        return parts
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

// MARK: - Subtitles

/// Subtitles under what Ambient and meetings heard in another language. Off until asked for,
/// and then into the language the iPhone is set to unless another is chosen.
public struct YapSubtitleSettings: Equatable, Sendable {
    public static let enabledKey = "yap.translation.subtitles.enabled"
    public static let targetKey = "yap.translation.subtitles.target"

    public var isEnabled: Bool
    public var target: YapTranslationLanguage

    public init(isEnabled: Bool = false, target: YapTranslationLanguage = .device()) {
        self.isEnabled = isEnabled
        self.target = target
    }

    public static func load(from defaults: UserDefaults) -> YapSubtitleSettings {
        YapSubtitleSettings(
            isEnabled: defaults.object(forKey: enabledKey) as? Bool ?? false,
            target: defaults.string(forKey: targetKey).flatMap { YapTranslationLanguage($0) } ?? .device()
        )
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(isEnabled, forKey: Self.enabledKey)
        defaults.set(target.tag, forKey: Self.targetKey)
    }
}

/// What stands under a turn.
public enum YapSubtitleLine: Equatable, Sendable, YapPrivateContent {
    case subtitle(YapBilingualSubtitle)
    /// "Install offline Hindi pack in Settings for subtitles".
    case missingPack(YapTranslationLanguage)

    public var note: String? {
        guard case .missingPack(let language) = self else { return nil }
        return "Install offline \(language.displayName()) pack in Settings for subtitles"
    }
}

public extension YapOfflineTranslationEngine {
    /// Makes the line for a turn. `nil` when it needs none, and when there is nothing to say
    /// about why there is none: the turn itself is always there to be read.
    func subtitleLine(
        for turn: YapTranscriptTurn, settings: YapSubtitleSettings,
        detect: (String) -> YapTranslationLanguage? = YapTurnLanguageDetector.language(of:)
    ) async -> YapSubtitleLine? {
        guard settings.isEnabled else { return nil }
        if let made = subtitle(for: turn), made.targetLanguage == settings.target { return .subtitle(made) }
        guard let source = detect(turn.text), source != settings.target else { return nil }
        switch await attachSubtitle(to: turn, from: source, to: settings.target) {
        case .success(let subtitle): return .subtitle(subtitle)
        case .failure(.packsMissing(let languages)): return languages.first.map { .missingPack($0) }
        case .failure: return nil
        }
    }
}

// MARK: - Storage

public extension YapSharedStore {
    /// The App Group's, or the standard ones where there is no group (Simulator, unit tests).
    var translationDefaults: UserDefaults {
        guard isUsingAppGroupContainer, let suite = UserDefaults(suiteName: appGroupID) else { return .standard }
        return suite
    }
}

// MARK: - Not Waiting For Ever

/// The system's translation service can fail to answer at all. A dictation is waiting to be
/// pasted, so no question to it is without a limit.
public enum YapTranslationDeadline {
    /// How long a finished dictation waits for its translation before it goes out as it was said.
    /// Most take well under a second; the first waits for iOS to load its models. Within what an
    /// Action Button dictation has in all (`YapIslandDictationTiming.finishSafetyCap`).
    public static let dictation: TimeInterval = 8

    /// What `work` comes to, or `nil` once `seconds` have passed. Returns then even when `work`
    /// takes no notice of being cancelled.
    public static func value<Value: Sendable>(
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
