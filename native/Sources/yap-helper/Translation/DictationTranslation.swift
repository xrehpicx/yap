import Foundation

// "Speak Spanish, paste English." Canary translates while it listens, for the pairs it knows.
// Everything else is recognized as it was said and translated afterwards by the packs macOS has.
// Without either, what was said is pasted as it was said.

/// How one take gets into the language it is to be pasted in, decided before it is recognized.
struct DictationTranslationPlan: Equatable, Sendable {
    /// What to tell a speech model that has to be told the language. Nil leaves it as it is.
    var recognition: ASROptions?
    /// The speech model's own output is the translation.
    var translatesInModel = false
    /// Nil: whatever the words turn out to be in.
    var source: TranslationLanguage?
    var target: TranslationLanguage

    static let automatic = "auto"

    /// Nil when nothing is to be translated.
    static func make(enabled: Bool, source sourceTag: String, target targetTag: String, model: ModelID) -> DictationTranslationPlan? {
        guard enabled, let target = TranslationLanguage(targetTag) else { return nil }
        let source = TranslationLanguage(sourceTag)
        guard source != target else { return nil }
        var plan = DictationTranslationPlan(source: source, target: target)
        switch model {
        case .canary:
            // Canary is told the language and cannot find it out. Not told, it hears English.
            let heard = source ?? .english
            let direct = ASROptions(language: heard.code, translateTo: target.code)
            if heard != target, (try? direct.validate(for: model)) != nil {
                plan.recognition = direct
                plan.translatesInModel = true
                plan.source = heard
            } else if source != nil {
                // Between two languages neither of which is English: heard first, translated after.
                let transcribing = ASROptions(language: heard.code)
                if (try? transcribing.validate(for: model)) != nil { plan.recognition = transcribing }
            }
        case .lfm3:
            let hint = ASROptions(language: source?.code ?? automatic)
            if (try? hint.validate(for: model)) != nil { plan.recognition = hint }
        default:
            break
        }
        return plan
    }

    /// The plan once the words are there. A model that was to translate and could not has heard
    /// them as they were said, and they are translated afterwards like any others.
    func after(isTranslated: Bool) -> DictationTranslationPlan {
        var plan = self
        plan.translatesInModel = isTranslated
        return plan
    }

    /// "ES → EN · Offline".
    static func badge(from source: TranslationLanguage?, to target: TranslationLanguage) -> String {
        "\(source?.badge ?? "Auto") → \(target.badge) · Offline"
    }
}

/// A take as it is to be pasted: translated, or as it was said and why.
struct DictationTranslation: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case translated(from: TranslationLanguage, inModel: Bool)
        /// Already in the language wanted, or too short to say which language it is.
        case notNeeded
        case packMissing(TranslationLanguage)
        case failed
    }

    /// Without the voice command, in either language.
    let text: String
    let target: TranslationLanguage
    let outcome: Outcome
    /// What the user said at the end for Yap to do. Only ever from their own words.
    var voiceCommand: VoiceCommandRule?

    var isTranslated: Bool {
        if case .translated = outcome { return true }
        return false
    }

    /// "es>en", "es>en canary": for the history, which has what was said beside it.
    var historyTag: String? {
        guard case .translated(let source, let inModel) = outcome else { return nil }
        return "\(source.tag)>\(target.tag)\(inModel ? " \(ModelID.canary.rawValue)" : "")"
    }

    /// The word or two shown once the text is in.
    var notice: (symbol: String, title: String, detail: String?)? {
        switch outcome {
        case .translated(let source, _):
            return ("translate", DictationTranslationPlan.badge(from: source, to: target), nil)
        case .packMissing(let language):
            return ("translate", "Not translated", "Get the \(language.displayName()) pack in Settings")
        case .failed:
            return ("translate", "Not translated", "Pasted as you said it")
        case .notNeeded:
            return nil
        }
    }
}

enum DictationTranslator {
    /// How long a take waits for its translation before it is pasted as it was said. Most take
    /// well under a second; the first after a while waits for macOS to load its models.
    static let limit: TimeInterval = 10

    private static let warmth = Warmth()

    private final class Warmth: @unchecked Sendable {
        private let lock = NSLock()
        private var lastHeard: TranslationLanguage?
        private var warmed: (pair: [TranslationLanguage], at: Date)?

        func heard(_ language: TranslationLanguage) { lock.withLock { lastHeard = language } }

        /// The pair to load for `plan`, unless it was loaded a moment ago.
        func pair(for plan: DictationTranslationPlan, now: Date) -> [TranslationLanguage]? {
            lock.withLock {
                guard !plan.translatesInModel, let source = plan.source ?? lastHeard, source != plan.target else { return nil }
                let pair = [source, plan.target]
                if let warmed, warmed.pair == pair, now.timeIntervalSince(warmed.at) < 60 { return nil }
                warmed = (pair, now)
                return pair
            }
        }
    }

    /// Has macOS load what the take will need while the user is still talking.
    static func warmUp(_ plan: DictationTranslationPlan, translator: any OfflineTranslating = AppleOfflineTranslator()) {
        guard let pair = warmth.pair(for: plan, now: Date()) else { return }
        Task.detached(priority: .userInitiated) {
            _ = try? await translator.translateIfInstalled("1, 2, 3.", from: pair[0], to: pair[1], while: isMacOpen)
        }
    }

    /// A Mac that is locked translates nothing.
    static let isMacOpen: @Sendable () -> Bool = { !BilingualSubtitles.engine.isMacLocked }

    /// The take in the language it is to be pasted in. A voice command at its end ("send
    /// message") is looked for in what was said, and never in the translation: a sentence
    /// whose translation ends in those words is no order to press Return. A model that translates by itself leaves nothing to look
    /// in, and then there is none.
    static func finish(
        _ text: String, plan: DictationTranslationPlan, voiceCommands: [VoiceCommandRule],
        translator: any OfflineTranslating = AppleOfflineTranslator(), limit: TimeInterval = limit,
        while isWanted: @escaping @Sendable () -> Bool = isMacOpen,
        detect: (String) -> TranslationLanguage? = SpokenLanguageDetector.language(of:)
    ) async -> DictationTranslation {
        if plan.translatesInModel {
            guard isWanted() else {
                return DictationTranslation(text: "", target: plan.target, outcome: .failed)
            }
            let source = plan.source ?? .english
            return DictationTranslation(
                text: text, target: plan.target,
                outcome: text.isEmpty ? .notNeeded : .translated(from: source, inModel: true))
        }
        let command = VoiceCommandMatcher.match(in: text, rules: voiceCommands)
        let body = command?.remainingText ?? text
        func result(_ text: String, _ outcome: DictationTranslation.Outcome) -> DictationTranslation {
            DictationTranslation(text: text, target: plan.target, outcome: outcome, voiceCommand: command?.rule)
        }
        guard !body.isEmpty, let source = plan.source ?? detect(body), source != plan.target else {
            return result(body, .notNeeded)
        }
        guard isWanted() else { return result(body, .failed) }
        let target = plan.target
        let answer = await TranslationDeadline.value(within: limit) { () -> Result<String, TranslationFailure> in
            do {
                return .success(try await translator.translateIfInstalled(body, from: source, to: target, while: isWanted))
            } catch {
                return .failure(error as? TranslationFailure ?? .failed)
            }
        }
        switch answer {
        case .success(let translated)?:
            guard isWanted() else { return result(body, .failed) }
            warmth.heard(source)
            return result(translated, .translated(from: source, inModel: false))
        case .failure(.packMissing(let language))?:
            return result(body, .packMissing(language))
        case .failure(.failed)?, nil:
            return result(body, .failed)
        }
    }
}

/// A take that a speech model translates while it listens, one window after the other. All of it
/// comes out translated, or all of it as it was said: never a translation with a hole in it.
enum DirectSpeechTranslation {
    struct Output: Equatable, Sendable {
        let text: String
        let isTranslated: Bool
    }

    /// `transcribe` gets a window, or all of the take, in the language that was spoken.
    static func run(
        _ windows: [Range<Int>],
        while isWanted: @escaping @Sendable () -> Bool = DictationTranslator.isMacOpen,
        translate: (Range<Int>) async throws -> String,
        transcribe: (Range<Int>) async throws -> String
    ) async throws -> Output {
        guard let first = windows.first, let last = windows.last else { return Output(text: "", isTranslated: false) }
        let clean = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        func asSaid(_ why: String) async throws -> Output {
            try Task.checkCancellation()
            Log.info("translate: the speech model \(why), writing down what was said")
            return Output(text: clean(try await transcribe(first.lowerBound..<last.upperBound)), isTranslated: false)
        }
        guard isWanted() else { return try await asSaid("stopped because the Mac is locked") }
        var parts: [String] = []
        for window in windows {
            try Task.checkCancellation()
            guard isWanted() else { return try await asSaid("stopped because the Mac is locked") }
            let part: String
            do { part = clean(try await translate(window)) } catch {
                return try await asSaid("could not translate part of it")
            }
            guard isWanted() else { return try await asSaid("stopped because the Mac is locked") }
            guard part.isEmpty else {
                parts.append(part)
                continue
            }
            // Either nobody spoke there, or their words were lost. Heard as they are, they say which.
            guard let heard = try? await transcribe(window), clean(heard).isEmpty else {
                return try await asSaid("left out part of it")
            }
        }
        guard isWanted() else { return try await asSaid("stopped because the Mac is locked") }
        return Output(text: parts.joined(separator: " "), isTranslated: !parts.isEmpty)
    }
}

/// Canary reads 15 seconds at a time. Longer speech is cut there with an overlap, and the
/// pieces matched up by the words they share, which two translations of the same words need not.
/// So speech that is translated is cut where it is quietest, and nothing overlaps.
enum TranslationAudioWindows {
    static func split(
        _ samples: [Float], longest: Int = 15 * 16_000, earliest: Int = 8 * 16_000, frame: Int = 1_600
    ) -> [Range<Int>] {
        var windows: [Range<Int>] = []
        var start = 0
        while samples.count - start > longest {
            var quietest = (energy: Float.infinity, at: start + longest)
            var at = start + earliest
            while at + frame <= start + longest {
                let energy = samples[at..<(at + frame)].reduce(Float(0)) { $0 + $1 * $1 }
                // The last of equals: the longer a piece, the more of a sentence it has.
                if energy <= quietest.energy { quietest = (energy, at + frame / 2) }
                at += frame
            }
            windows.append(start..<quietest.at)
            start = quietest.at
        }
        if start < samples.count { windows.append(start..<samples.count) }
        return windows
    }
}
