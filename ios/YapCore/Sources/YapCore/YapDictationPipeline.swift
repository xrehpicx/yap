import Foundation

// The five stages every dictation goes through after speech recognition, in the order Yap
// for Mac runs them (`Dictation.finalizeDetailed` in `Transcriber.swift`):
//
//   1. the deterministic formatter                        (`YapMacFormatter`)
//   2. YapFormatter-65M: fillers, punctuation, paragraphs (Core ML, in the app)
//   3. YapRepair-22M: an abandoned first sentence         (Core ML, in the app)
//   4. snippets, vocabulary and learned corrections
//   5. a light polish by the on-device language model, kept only if the validator accepts it
//
// The order and the decisions are here, in plain Swift, so they can be unit tested. The
// models are handed in as closures by the app; without them the stages that need one are
// simply skipped, which is also what happens in the keyboard and Live Activity extensions.

/// What the on-device language model answered.
public enum YapRewriteResponse: Equatable, Sendable {
    /// The model's raw answer.
    case text(String)
    /// No model on this device, or it is switched off, still downloading, or not ready.
    case unavailable
    /// No answer in time.
    case timedOut
    /// The model refused or failed.
    case failed
    /// iOS is holding the model back (rate limit, or Yap is in the background). Nothing
    /// went wrong: the dictation goes out as the earlier stages left it.
    case throttled
}

/// The model-backed stages, supplied by the app.
public struct YapDictationStages: Sendable {
    /// Stage 2. Returns its input when the model is not installed.
    public var cleanDisfluencies: (@Sendable (String) -> String)?
    /// Stage 3. Returns its input when the model is not installed.
    public var repairSentences: (@Sendable (String) -> String)?
    /// Stage 5. Gets the exact request Yap for Mac would send.
    public var rewrite: (@Sendable (YapDictationRewriter.Request) async -> YapRewriteResponse)?

    public init(
        cleanDisfluencies: (@Sendable (String) -> String)? = nil,
        repairSentences: (@Sendable (String) -> String)? = nil,
        rewrite: (@Sendable (YapDictationRewriter.Request) async -> YapRewriteResponse)? = nil
    ) {
        self.cleanDisfluencies = cleanDisfluencies
        self.repairSentences = repairSentences
        self.rewrite = rewrite
    }

    /// Rules only: what a build without the models does.
    public static let rulesOnly = YapDictationStages()
}

/// What the user has set, as far as cleaning up a dictation goes.
public struct YapDictationOptions: Equatable, Sendable {
    public var formatting: YapFormattingConfig
    public var vocabulary: [YapVocabularyEntry]
    public var snippets: [YapSnippet]
    public var learned: [YapLearnedCorrection]
    /// "Neural Formatting & Repair".
    public var neuralFormattingEnabled: Bool
    /// "AI Dictation Polish".
    public var smartRewriteEnabled: Bool
    public var style: YapDictationStyle

    public init(
        formatting: YapFormattingConfig = YapFormattingConfig(),
        vocabulary: [YapVocabularyEntry] = [],
        snippets: [YapSnippet] = [],
        learned: [YapLearnedCorrection] = [],
        neuralFormattingEnabled: Bool = true,
        smartRewriteEnabled: Bool = true,
        style: YapDictationStyle = .standard
    ) {
        self.formatting = formatting
        self.vocabulary = vocabulary
        self.snippets = snippets
        self.learned = learned
        self.neuralFormattingEnabled = neuralFormattingEnabled
        self.smartRewriteEnabled = smartRewriteEnabled
        self.style = style
    }

    public init(settings: YapSettings, learned: [YapLearnedCorrection] = []) {
        self.init(
            formatting: settings.formatting,
            vocabulary: settings.activeVocabulary,
            snippets: settings.activeSnippets,
            learned: learned,
            neuralFormattingEnabled: settings.neuralFormattingEnabled,
            smartRewriteEnabled: settings.smartRewriteEnabled
        )
    }

    /// Stage 2 deletes fillers, so it only runs while "Remove Filler Words" is on.
    public var runsDisfluencyCleaner: Bool {
        neuralFormattingEnabled && formatting.removeFillerWords
    }

    /// Stage 3 drops an abandoned sentence, so it only runs while "Clean Up Restarts" is on.
    public var runsSentenceRepair: Bool {
        neuralFormattingEnabled && formatting.cleanSelfRepairs
    }

    /// Stage 5 punctuates, capitalizes and removes fillers. It only runs while the user
    /// wants all three: a polish that undid a switch they turned off would be a bug.
    public var runsRewrite: Bool {
        smartRewriteEnabled
            && formatting.removeFillerWords
            && formatting.smartPunctuation
            && formatting.autoCapitalize
    }
}

/// What became of Stage 5 for one dictation. Raw values are what the diagnostic log shows.
public enum YapRewriteOutcome: Equatable, Sendable {
    /// Switched off, or the app supplied no model.
    case off
    /// Too short to be worth it, or too long for the model.
    case skipped
    case unavailable
    case timedOut
    case failed
    /// Held back by iOS, not broken.
    case throttled
    /// The model answered and the answer was thrown away; the code says which rule fired.
    case rejected(code: String)
    /// The answer passed, but changed nothing.
    case unchanged
    case accepted

    public var logValue: String {
        switch self {
        case .off: return "off"
        case .skipped: return "skipped"
        case .unavailable: return "unavailable"
        case .timedOut: return "timeout"
        case .failed: return "failed"
        case .throttled: return "throttled"
        case .rejected(let code): return "rejected_\(code)"
        case .unchanged: return "unchanged"
        case .accepted: return "accepted"
        }
    }
}

/// The cleaned-up dictation and what each stage did. Nothing here but `text` is, or
/// contains, anything that was said, so the rest can be written to the diagnostic log.
public struct YapDictationResult: Equatable, Sendable {
    public var text: String
    /// The text before Stage 5 touched it: what is kept when the polish is rejected.
    public var textBeforeRewrite: String
    /// The whole dictation was one snippet's trigger phrase.
    public var wasWholeSnippet: Bool
    public var ranDisfluencyCleaner: Bool
    public var ranSentenceRepair: Bool
    /// Stage 2 or Stage 3 changed the text.
    public var neuralChangedText: Bool
    public var learnedApplied: Int
    public var hintCount: Int
    public var rewrite: YapRewriteOutcome
    /// Milliseconds spent in each stage, by its number.
    public var stage1Ms: Int
    public var stage2Ms: Int
    public var stage3Ms: Int
    public var stage4Ms: Int
    public var stage5Ms: Int

    public init(text: String) {
        self.text = text
        self.textBeforeRewrite = text
        self.wasWholeSnippet = false
        self.ranDisfluencyCleaner = false
        self.ranSentenceRepair = false
        self.neuralChangedText = false
        self.learnedApplied = 0
        self.hintCount = 0
        self.rewrite = .off
        self.stage1Ms = 0
        self.stage2Ms = 0
        self.stage3Ms = 0
        self.stage4Ms = 0
        self.stage5Ms = 0
    }

    public var totalMs: Int {
        stage1Ms + stage2Ms + stage3Ms + stage4Ms + stage5Ms
    }
}

public enum YapDictationPipeline {
    private static let formatter = YapTextFormatter()

    /// Runs all five stages on what the recognizer heard.
    public static func run(
        _ rawText: String,
        options: YapDictationOptions,
        stages: YapDictationStages = .rulesOnly
    ) async -> YapDictationResult {
        var result = runThroughPersonalization(rawText, options: options, stages: stages)
        guard !result.wasWholeSnippet, !result.text.isEmpty else { return result }

        // Stage 5: the on-device language model, guarded by the validator.
        guard options.runsRewrite, let rewrite = stages.rewrite else { return result }
        let before = result.text
        let hints = pendingHints(for: result, options: options)
        guard let request = YapDictationRewriter.makeRequest(before, style: options.style, hints: hints) else {
            result.rewrite = .skipped
            return result
        }
        let started = Date()
        let response = await rewrite(request)
        result.stage5Ms = milliseconds(since: started)

        switch response {
        case .unavailable:
            result.rewrite = .unavailable
        case .timedOut:
            result.rewrite = .timedOut
        case .failed:
            result.rewrite = .failed
        case .throttled:
            result.rewrite = .throttled
        case .text(let answer):
            result.rewrite = decide(
                answer: answer,
                request: request,
                before: before,
                options: options,
                text: &result.text
            )
        }
        return result
    }

    /// Stages 1 to 4 without waiting for anything: what is shown while Stage 5 would still be
    /// thinking, and all there is where no language model is available.
    public static func runWithoutRewrite(
        _ rawText: String,
        options: YapDictationOptions,
        stages: YapDictationStages = .rulesOnly
    ) -> YapDictationResult {
        runThroughPersonalization(rawText, options: options, stages: stages)
    }

    /// What to run on a dictation that a Linux server read. It has no vocabulary, no learned
    /// corrections and no formatter, so all of that is still to be done here.
    ///
    /// Its polish takes the place of Stage 5, and is held to what the model on this iPhone is held
    /// to: one that does not pass is dropped, and the dictation goes on from what was heard.
    public static func continuing(
        rawText: String, polishedText: String?, options: YapDictationOptions
    ) -> (text: String, options: YapDictationOptions) {
        guard options.runsRewrite, let polishedText, formatter.wholeSnippet(rawText, snippets: options.snippets) == nil,
              let request = YapDictationRewriter.makeRequest(rawText, style: options.style),
              case .accepted(let text) = YapDictationRewriter.resolve(request: request, response: polishedText)
        else { return (rawText, options) }
        var options = options
        options.smartRewriteEnabled = false
        return (text, options)
    }

    // MARK: - Stages 1 to 4

    private static func runThroughPersonalization(
        _ rawText: String,
        options: YapDictationOptions,
        stages: YapDictationStages
    ) -> YapDictationResult {
        let input = YapTextFormatter.normalizeInput(rawText)
        var result = YapDictationResult(text: "")
        guard !input.isEmpty else { return result }

        if let expansion = formatter.wholeSnippet(input, snippets: options.snippets) {
            result.text = expansion
            result.textBeforeRewrite = expansion
            result.wasWholeSnippet = true
            return result
        }

        // Stage 1: the Mac's deterministic formatter.
        var started = Date()
        var text = formatter.deterministic(input, config: options.formatting)
        result.stage1Ms = milliseconds(since: started)
        let capitalize = options.formatting.autoCapitalize

        // Stage 2: YapFormatter-65M, then a tidy, exactly as on the Mac.
        if options.runsDisfluencyCleaner, let clean = stages.cleanDisfluencies, !text.isEmpty {
            started = Date()
            let cleaned = YapMacFormatter.tidy(clean(text), capitalize: capitalize)
            result.stage2Ms = milliseconds(since: started)
            result.ranDisfluencyCleaner = true
            // A tagger that deleted every word has misread the take: keep what was there.
            if !cleaned.isEmpty {
                if cleaned != text { result.neuralChangedText = true }
                text = cleaned
            }
        }

        // Stage 3: YapRepair-22M, then a tidy.
        if options.runsSentenceRepair, let repair = stages.repairSentences, !text.isEmpty {
            started = Date()
            let repaired = YapMacFormatter.tidy(repair(text), capitalize: capitalize)
            result.stage3Ms = milliseconds(since: started)
            result.ranSentenceRepair = true
            if !repaired.isEmpty {
                if repaired != text { result.neuralChangedText = true }
                text = repaired
            }
        }

        // Stage 4: snippets, vocabulary, learned corrections; then the finishing touches.
        started = Date()
        let personalized = formatter.personalize(
            text,
            vocabulary: options.vocabulary,
            snippets: options.snippets,
            learned: options.learned
        )
        result.learnedApplied = personalized.appliedCount
        result.hintCount = personalized.hints.count
        text = formatter.finish(personalized.text, config: options.formatting)
        result.stage4Ms = milliseconds(since: started)

        result.text = text
        result.textBeforeRewrite = text
        return result
    }

    // MARK: - Stage 5 Decisions

    /// The less certain learned corrections whose heard word is still in the text.
    private static func pendingHints(for result: YapDictationResult, options: YapDictationOptions) -> [YapLearnedHint] {
        guard result.hintCount > 0 else { return [] }
        // Stage 4 already replaced what was safe to replace, so only a correction it left
        // alone can be a hint: one the Mac is not sure of yet, or a contextual one whose
        // context was not there. One that would replace outright is never offered again.
        return YapLearnedCorrections.hints(
            options.learned.filter { $0.isContextual || $0.confidence < $0.applyConfidence },
            in: result.text
        )
    }

    private static func decide(
        answer: String,
        request: YapDictationRewriter.Request,
        before: String,
        options: YapDictationOptions,
        text: inout String
    ) -> YapRewriteOutcome {
        switch YapDictationRewriter.resolve(request: request, response: answer) {
        case .rejected(let reason):
            return .rejected(code: YapDictationRewriter.reasonCode(reason))
        case .accepted(let answer):
            let polished = matchQuoteStyle(of: before, in: answer)
            // The user's own spellings and snippet text are theirs: a polish that rewrote
            // one of them is not kept, however good the rest of it is.
            let protected = formatter.protectedTerms(in: before, vocabulary: options.vocabulary, snippets: options.snippets)
            if protected.contains(where: { !polished.contains($0) }) {
                return .rejected(code: "changed_personal_term")
            }
            guard polished != before else { return .unchanged }
            text = polished
            return .accepted
        }
    }

    /// Apple's model likes typographic quotes and apostrophes. If the dictation had none,
    /// the polish goes back to straight ones: "Let’s" for "Let's" is not an improvement,
    /// and a curly quote is wrong in a terminal or a search field.
    static func matchQuoteStyle(of original: String, in polished: String) -> String {
        var output = polished
        if !original.contains("’") && !original.contains("‘") {
            output = output.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        }
        if !original.contains("“") && !original.contains("”") {
            output = output.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        }
        return output
    }

    private static func milliseconds(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000).rounded()))
    }
}
