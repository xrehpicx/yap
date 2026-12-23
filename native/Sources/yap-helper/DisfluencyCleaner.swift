import CoreML
import Foundation

/// Native Core ML runner for Yap's 65M DistilBERT formatting tagger:
/// - Prefers `yap-formatter-65m-coreml/YapFormatter.mlmodelc` (3-head joint tagger:
///   action [keep/delete], boundary [comma/period/question/paragraph], and spoken quotes).
/// - Falls back to `fdt-disfluency-66m-v5-coreml/FDTDisfluency.mlmodelc` (deletion-only).
/// Runs in ~10-20 ms on Apple Silicon with closed-set token tags only (zero hallucination possible).
final class DisfluencyCleaner: @unchecked Sendable {
    /// Prefer bundled `Contents/Resources/yap-formatter-65m-coreml` inside Yap.app so fresh DMG installs
    /// ship with YapFormatter-65M-v3.1 out of the box; fall back to user cache directories.
    static var bundledJointDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("yap-formatter-65m-coreml", isDirectory: true)
    }
    static let jointDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/yap-formatter-65m-coreml", isDirectory: true)
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/fdt-disfluency-66m-v5-coreml", isDirectory: true)

    static let shared = DisfluencyCleaner()

    private let lock = NSLock()
    private var model: MLModel?
    private var isJointModel = false
    private var vocab: [String: Int32] = [:]
    private var clsID: Int32 = 101
    private var sepID: Int32 = 102
    private var unkID: Int32 = 100
    private var loaded = false
    private var loadFailed = false

    private let maxLength = 512

    // Conservative thresholds tuned on dev to eliminate false breaks / stray quotes while fixing walls of text & run-ons.
    var deleteProbThreshold: Float = 0.72
    var paragraphMinTotalWords = 58
    var paragraphMinWordsPerBlock = 20
    var paragraphMinTailWords = 16
    var paragraphProbThreshold: Float = 0.28
    var paragraphNoPunctProbThreshold: Float = 0.68
    var sentenceInsertProbThreshold: Float = 0.88
    var quoteSingleProbThreshold: Float = 0.82
    var quoteSpanProbThreshold: Float = 0.80
    var editProbThreshold: Float = 0.78

    private static let singleQuoteTriggers: Set<String> = [
        "say", "says", "said", "saying", "ask", "asks", "asked", "asking",
        "reply", "replies", "replied", "replying", "type", "types", "typed", "typing",
        "message", "messages", "messaged", "messaging", "write", "writes", "wrote", "writing",
        "click", "clicks", "clicked", "clicking", "select", "selects", "selected", "selecting",
        "labeled", "labelled", "called", "reads", "shows", "showing", "anything", "noting",
        "word", "button", "option", "tab", "status", "or",
    ]

    private static let nonTerminalWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "so", "that", "which", "who", "when", "where", "while",
        "of", "to", "in", "on", "at", "for", "from", "with", "about", "into", "through", "over", "after",
        "before", "between", "under", "as", "by", "is", "are", "was", "were", "be", "been", "have", "has",
        "had", "do", "does", "did", "can", "could", "will", "would", "should", "may", "might", "must",
        "my", "your", "our", "their", "his", "her", "its", "this", "these", "those", "very", "just",
    ]

    var isAvailable: Bool {
        hasJointModel || hasFDTModel
    }

    private static func hasValidJointModel(in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("YapFormatter.mlmodelc").path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent("vocab.txt").path)
    }

    private var activeJointDirectory: URL? {
        if let bundled = Self.bundledJointDirectory, Self.hasValidJointModel(in: bundled) {
            return bundled
        }
        if Self.hasValidJointModel(in: Self.jointDirectory) {
            return Self.jointDirectory
        }
        return nil
    }

    private var hasJointModel: Bool {
        activeJointDirectory != nil
    }

    private var hasFDTModel: Bool {
        let dir = Self.defaultDirectory
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("FDTDisfluency.mlmodelc").path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent("vocab.txt").path)
    }

    /// Loads the model and runs one throwaway prediction, so the first real take does not pay
    /// for Core ML's first-prediction setup.
    func warmUp() {
        autoreleasepool {
            if ensureLoaded() { _ = clean("so um I think we should ship it today") }
        }
        SentenceRepairer.shared.warmUp()
    }

    /// Runs neural disfluency + boundary/paragraph/quote formatting on `text`.
    /// Falls back to `text` unchanged if no model is installed or inference fails.
    func clean(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, ensureLoaded(), let model else { return text }

        if trimmed.contains("\n") {
            return trimmed
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    let s = String(line)
                    return s.trimmingCharacters(in: .whitespaces).isEmpty ? s : cleanLine(s, model: model)
                }
                .joined(separator: "\n")
        }
        return cleanLine(trimmed, model: model)
    }

    private struct WordPrediction {
        var action: Int = 0
        var deleteProb: Float = 0
        var boundaryClass: Int = 0
        var boundaryProb: Float = 0
        var paraProb: Float = 0
        var quoteClass: Int = 0
        var quoteProb: Float = 0
        /// Optional 4th head (v3): 0=NONE, 1=MERGE_NEXT, 2=INSERT_THE_BEFORE, 3=INSERT_A_BEFORE, 4=INSERT_FOR_BEFORE
        var editClass: Int = 0
        var editProb: Float = 0
    }

    private struct KeptToken {
        var text: String
        var pred: WordPrediction
        var origIndex: Int
    }

    private func cleanLine(_ line: String, model: MLModel) -> String {
        let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count >= 2 else { return line }

        // Chunk long transcripts by ACTUAL encoded WordPiece budget so dense technical words
        // never overflow 512 tokens and leave unscored gaps!
        let maxChunkWords = 280
        let overlapWords = 32
        var preds = [WordPrediction](repeating: WordPrediction(), count: words.count)

        var start = 0
        while start < words.count {
            let maxEnd = min(words.count, start + maxChunkWords)
            let slice = Array(words[start..<maxEnd])
            let (slicePreds, encodedWords) = predictChunk(slice, model: model)
            let safeEncoded = max(1, encodedWords)
            let reachedEnd = (start + safeEncoded) >= words.count
            let commitFrom = start == 0 ? 0 : min(overlapWords / 2, safeEncoded)
            let commitTo = reachedEnd ? safeEncoded : max(commitFrom, safeEncoded - overlapWords / 2)
            for i in commitFrom..<commitTo {
                preds[start + i] = slicePreds[i]
            }
            if reachedEnd { break }
            let advance = max(1, safeEncoded - overlapWords)
            start += advance
        }

        // Snapshot raw predicted deletions BEFORE thresholding so safety vetoes can detect when
        // confidence thresholding split an adjacent subject+verb deletion (e.g. keeping "I" while
        // deleting "think" -> "the I it's").
        let rawDeleted = preds.map { $0.action == 1 }

        // Pass 1: Apply confidence threshold to every predicted deletion BEFORE pair resolution,
        // so forced pair deletions aren't undone on the next loop iteration!
        if isJointModel {
            for i in 0..<words.count where preds[i].action == 1 && preds[i].deleteProb < deleteProbThreshold {
                preds[i].action = 0
            }
        }

        // Pass 2: Enforce atomic 2-word pairs ("kind of", "sort of", "I mean", "you know")
        // so neither half is ever left orphaned ("Mean, ...", "of content").
        for i in 0..<words.count {
            let cur = words[i].lowercased().trimmingCharacters(in: .punctuationCharacters)
            if i + 1 < words.count {
                let next = words[i + 1].lowercased().trimmingCharacters(in: .punctuationCharacters)
                if (cur == "kind" || cur == "sort") && next == "of" {
                    if preds[i].action == 1 || preds[i + 1].action == 1 {
                        preds[i].action = 0
                        preds[i + 1].action = 0
                    }
                } else if (cur == "i" && next == "mean") || (cur == "you" && next == "know") {
                    if Self.shouldPreserveFillerPair(words: words, at: i) {
                        if preds[i].action == 1 { preds[i].action = 0 }
                        if preds[i + 1].action == 1 { preds[i + 1].action = 0 }
                    } else if preds[i].action == 1 && (preds[i + 1].action == 1 || preds[i + 1].deleteProb >= 0.35) {
                        preds[i + 1].action = 1
                    } else if preds[i].action == 1 && preds[i + 1].action != 1 {
                        preds[i].action = 0
                    } else if preds[i].action != 1 && preds[i + 1].action == 1 {
                        preds[i + 1].action = 0
                    }
                }
            }
        }

        // Pass 2b: Sentence-atomic repair gate for short non-final sentences (2...10 words).
        // When the neural tagger predicts a multi-word sentence-level false-start repair, either
        // drop the entire false-start sentence cleanly (and capitalize the replacement sentence)
        // or revert partial non-filler deletions so we never emit a half-deleted garbled fragment.
        if isJointModel {
            applySentenceAtomicRepairGate(words: words, preds: &preds)
            applyDeletionSafetyVetoes(words: words, preds: &preds, rawDeleted: rawDeleted)
        }

        // 1) Filter kept words and apply action head (KEEP / DELETE / STRIP_COMMA / CAPITALIZE).
        var kept: [KeptToken] = []
        kept.reserveCapacity(words.count)
        for (i, rawWord) in words.enumerated() {
            let p = preds[i]
            switch p.action {
            case 1:
                continue
            case 2:
                var w = rawWord
                while w.last == "," { w.removeLast() }
                if !w.isEmpty { kept.append(KeptToken(text: w, pred: p, origIndex: i)) }
            case 3:
                if let first = rawWord.first {
                    kept.append(KeptToken(text: first.uppercased() + rawWord.dropFirst(), pred: p, origIndex: i))
                }
            default:
                kept.append(KeptToken(text: rawWord, pred: p, origIndex: i))
            }
        }
        guard !kept.isEmpty else { return line }

        // 2) If running the joint model, apply safe adjacent compound merges, balanced quotes,
        //    missing periods, and global DP paragraph segmentation.
        if isJointModel {
            applyClosedEdits(&kept)
            applyQuotes(&kept)
            return reconstructWithBoundaries(kept)
        }

        var result = kept.map(\.text).joined(separator: " ")
        result = Formatter.closingUpPunctuation(result)
        return result
    }

    /// Unambiguous closed compounds safe to merge (`team work` -> `teamwork`) without ever collapsing
    /// valid two-word phrases like `some time`, `every day`, `back up` (verb), or `set up` (verb).
    private static let safeClosedCompounds: Set<String> = [
        "teamwork", "workflow", "workflows", "codebase", "backend", "frontend", "endpoint", "endpoints",
        "workspace", "workspaces", "timestamp", "timestamps", "database", "databases", "username",
        "filename", "filepath", "hostname", "keyboard", "clipboard", "dropdown", "checkbox", "timeline",
        "deadline", "feedback", "fallback", "rollback", "cooldown", "shortcut", "shortcuts", "snapshot",
        "playback", "notebook", "playbook", "roadmap", "milestone", "overhead", "override", "overview",
        "pipeline", "sandbox", "toolbar", "tooltip", "upstream", "webhook", "webhooks", "webpage",
        "website", "websites", "weekend", "wildcard", "workaround", "changelog", "plaintext", "benchmark",
        "framework", "network", "homework", "paperwork", "checklist", "blacklist", "whitelist",
        "spreadsheet", "screenshot", "screenshots", "background", "foreground", "dashboard", "dashboards",
        "whiteboard", "runtime", "uptime", "downtime", "lifetime", "download", "upload", "payload", "workload",
    ]

    private static let atomicSkipFillers: Set<String> = [
        "um", "uh", "uhm", "erm", "hmm", "like", "you", "know", "i", "mean", "basically", "actually", "literally",
        "so", "well", "okay", "ok", "right",
    ]

    /// Enforces all-or-nothing sentence deletion when the neural tagger predicts a multi-word
    /// false-start repair on a short non-final sentence (2...10 words). Normal filler-word
    /// deletions ("Um", "like", "you know") stay untouched.
    private func applySentenceAtomicRepairGate(words: [String], preds: inout [WordPrediction]) {
        guard words.count >= 4 else { return }
        var sentences: [Range<Int>] = []
        var start = 0
        for i in 0..<words.count {
            let trimmed = words[i].trimmingCharacters(in: CharacterSet(charactersIn: "\"')]"))
            if let last = trimmed.last, ".!?".contains(last) {
                sentences.append(start..<(i + 1))
                start = i + 1
            }
        }
        if start < words.count {
            sentences.append(start..<words.count)
        }
        guard sentences.count >= 2 else { return }

        for sIdx in 0..<(sentences.count - 1) {
            let range = sentences[sIdx]
            let nextRange = sentences[sIdx + 1]
            let len = range.count
            guard (2...10).contains(len), nextRange.count >= len else { continue }

            var deletedIndices: [Int] = []
            var nonFillerDeleted = 0
            var probSum: Float = 0
            var minProb: Float = 1.0

            for i in range {
                let p = preds[i].deleteProb
                probSum += p
                if p < minProb { minProb = p }
                if preds[i].action == 1 {
                    deletedIndices.append(i)
                    let bare = words[i].lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if !Self.atomicSkipFillers.contains(bare) {
                        nonFillerDeleted += 1
                    }
                }
            }

            // Leave ordinary single-word / filler-only deletions untouched.
            guard nonFillerDeleted >= 1 else { continue }

            let meanProb = probSum / Float(len)
            let deletedFrac = Float(deletedIndices.count) / Float(len)
            let shouldDropWholeSentence =
                (meanProb >= 0.72 && minProb >= 0.35)
                || (deletedFrac >= 0.70 && meanProb >= 0.68 && minProb >= 0.25)

            if shouldDropWholeSentence {
                for i in range {
                    preds[i].action = 1
                }
                // Ensure the replacement sentence opens capitalized if it was lowercase.
                let nextFirst = nextRange.lowerBound
                if preds[nextFirst].action == 0, words[nextFirst].first?.isLowercase == true {
                    preds[nextFirst].action = 3
                }
            } else if deletedFrac >= 0.55 && deletedFrac < 1.0 && len >= 4 {
                // Only revert when >55% of a short sentence was deleted (a broken half-deleted
                // sentence repair that missed the full-sentence gate), never ordinary 2-word stutters.
                for i in deletedIndices {
                    let bare = words[i].lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if !Self.atomicSkipFillers.contains(bare) {
                        preds[i].action = 0
                    }
                }
            }
        }
    }

    private static let protectedNegations: Set<String> = [
        "not", "never", "no", "don't", "doesn't", "didn't", "won't", "can't", "cannot",
        "shouldn't", "wouldn't", "couldn't", "isn't", "aren't", "wasn't", "weren't", "hasn't", "haven't", "hadn't",
    ]

    private static let pairQuotingVerbs: Set<String> = [
        "say", "says", "said", "saying",
        "tell", "tells", "told", "telling",
        "type", "types", "typed", "typing",
        "write", "writes", "wrote", "writing",
        "ask", "asks", "asked", "asking",
        "reply", "replies", "replied", "replying",
        "answer", "answers", "answered", "answering",
        "message", "messages", "messaged", "messaging",
        "text", "texts", "texted", "texting",
        "hear", "hears", "heard", "hearing",
        "call", "calls", "called", "calling",
        "read", "reads", "show", "shows", "showed", "showing",
        "dictate", "dictates", "dictated", "dictating",
        "mean", "means", "meant",
    ]

    /// Words after `"I mean"` that make `"mean"` a transitive verb or clarification introducer rather than
    /// a removable verbal filler ("I mean where this bug is", "I mean the second one", "I mean to fix it").
    private static let iMeanComplementStarters: Set<String> = [
        "where", "what", "why", "how", "when", "which", "who", "whom", "whose", "whether", "if", "that",
        "to", "the", "this", "these", "those", "a", "an", "my", "your", "our", "his", "her", "their",
        "no", "not", "only", "just", "literally", "specifically", "both", "all", "every", "each", "some", "any",
        "about", "for", "with", "in", "on", "at", "like", "because", "since",
        "him", "them", "us", "one", "first", "second", "third", "last", "next", "other", "business", "everything",
        "something", "nothing", "today", "tomorrow", "tonight", "yesterday",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]

    /// Words before "I mean" that leave it no choice but to be the verb: "what I mean is", "if I mean it".
    private static let iMeanGovernors: Set<String> = [
        "what", "whatever", "which", "who", "whom", "how", "when", "where", "why", "if", "whether", "that", "do", "did",
        "all", "thing", "everything", "because", "as", "than", "until",
    ]

    /// Words that turn a sentence into a broken subordinate fragment if a leading `"I mean,"` is stripped.
    private static let fragmentStarters: Set<String> = [
        "where", "what", "why", "how", "when", "which", "who", "whom", "whose", "whether", "that",
        "because", "since", "for", "about", "with", "in", "on", "at", "to", "like",
    ]

    /// Words after `"you know"` that make `"know"` a main verb taking a complement ("you know what I mean",
    /// "you know where it lives", "you know about that").
    private static let youKnowComplementStarters: Set<String> = [
        "what", "where", "why", "how", "when", "which", "who", "whom", "whose", "whether", "if", "that",
        "about", "of", "him", "her", "them", "me", "us", "it", "this", "these", "those", "the",
        "my", "your", "our", "his", "their",
    ]

    /// Preserves 2-word discourse pairs ("I mean", "you know") when stripping them would gut a short
    /// sentence (`<= 4` words, e.g. "I mean now."), corrupt reported/quoted speech right after a
    /// quoting verb, or strip a transitive verb taking a clause/object complement ("I mean where this
    /// kind of bugs need to be fixed.", "you know what I mean").
    static func shouldPreserveFillerPair(words: [String], at index: Int) -> Bool {
        guard index >= 0 && index + 1 < words.count else { return false }

        func endsSentence(_ word: String) -> Bool {
            let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"')]"))
            guard let last = trimmed.last else { return false }
            return ".!?".contains(last)
        }

        // 1) Short sentence veto (<= 4 words in the containing sentence).
        var sentStart = index
        while sentStart > 0 && !endsSentence(words[sentStart - 1]) {
            sentStart -= 1
        }
        var sentEnd = index + 1
        while sentEnd + 1 < words.count && !endsSentence(words[sentEnd]) {
            sentEnd += 1
        }
        if (sentEnd - sentStart + 1) <= 4 {
            return true
        }

        // 2) Quoting / reporting verb immediately before the pair (within the same sentence).
        if index > 0 && !endsSentence(words[index - 1]) {
            let prevBare = words[index - 1].lowercased().trimmingCharacters(in: .punctuationCharacters)
            if pairQuotingVerbs.contains(prevBare) {
                return true
            }
        }

        // 3) Complement / object / fragment guard: when "I mean" or "you know" introduces a clause,
        //    referent, or clarification ("I mean where...", "I mean the second button", "you know how..."),
        //    stripping it destroys meaning or leaves an ungrammatical fragment.
        if index + 2 <= sentEnd {
            let firstBare = words[index].lowercased().trimmingCharacters(in: .punctuationCharacters)
            let secondWord = words[index + 1]
            let secondBare = secondWord.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let hasCommaAfter = secondWord.hasSuffix(",")
            let nextBare = words[index + 2].lowercased().trimmingCharacters(in: .punctuationCharacters)

            if firstBare == "i" && secondBare == "mean" {
                if !hasCommaAfter && iMeanComplementStarters.contains(nextBare) {
                    return true
                }
                // "what I mean is", "that's what I mean when…": the verb of its own clause. A pause on
                // either side ("the thing, I mean, is broken") makes it a filler again.
                if !hasCommaAfter && index > sentStart, let before = words[index - 1].last, !",;:—–".contains(before),
                    iMeanGovernors.contains(words[index - 1].lowercased().trimmingCharacters(in: .punctuationCharacters))
                {
                    return true
                }
                // "I mean it when I say…", "I mean it, stop": an object. "I mean it works" is a hedge.
                if !hasCommaAfter && nextBare == "it" {
                    let following = index + 3 <= sentEnd
                        ? words[index + 3].lowercased().trimmingCharacters(in: .punctuationCharacters) : ""
                    if index + 2 == sentEnd || words[index + 2].hasSuffix(",")
                        || ["when", "this", "every", "and", "but", "so", "seriously", "sincerely", "with"].contains(following)
                    {
                        return true
                    }
                }
                // Even with a comma ("I mean, where these bugs live."), never strip leading "I mean,"
                // if what follows is a non-question subordinate/prepositional fragment.
                let isQuestion = words[sentEnd].trimmingCharacters(in: CharacterSet(charactersIn: "\"')]")).hasSuffix("?")
                if index == sentStart && !isQuestion && fragmentStarters.contains(nextBare) {
                    return true
                }
                // "I mean, when are you doing?": opening a question, it presses the point being asked
                // and retracts nothing. Without it the question reads as a new, unrelated one.
                if index == sentStart && isQuestion {
                    return true
                }
            } else if firstBare == "you" && secondBare == "know" {
                if !hasCommaAfter && youKnowComplementStarters.contains(nextBare) {
                    return true
                }
            }
        }

        return false
    }

    private static let subjectPronouns: Set<String> = ["i", "we", "you", "they", "he", "she"]
    private static let clauseStartersAfterVerb: Set<String> = [
        "i", "i'm", "i've", "i'll", "i'd", "we", "we're", "we've", "we'll", "you", "you're",
        "they", "they're", "he", "he's", "she", "she's", "it", "it's", "that", "that's", "there", "there's", "this",
    ]
    private static let subjectBoundVerbs: Set<String> = [
        "think", "thought", "know", "knew", "want", "wanted", "need", "needed", "feel", "felt",
        "guess", "believe", "mean", "meant", "hope", "suppose", "assume", "say", "said", "can", "could",
        "should", "would", "will", "have", "had", "am", "are", "was", "were",
    ]

    /// Post-condition safety vetoes on single-word neural deletions:
    /// 1) Never drop a negation or numeric token outside an atomic whole-sentence drop.
    /// 2) Never drop a word if doing so creates a brand-new adjacent duplicate ("going on and on" -> "going on on").
    /// 3) Never drop a verb right after a kept subject pronoun when doing so orphans the pronoun next to another
    ///    subject/contraction (or when thresholding split a raw `(subject, verb)` deletion like `"I [think] it's"`).
    private func applyDeletionSafetyVetoes(words: [String], preds: inout [WordPrediction], rawDeleted: [Bool]) {
        for i in 0..<words.count where preds[i].action == 1 {
            // Leave multi-word contiguous deletions (e.g. whole-sentence atomic drops) alone.
            let prevDeleted = i > 0 && preds[i - 1].action == 1
            let nextDeleted = i + 1 < words.count && preds[i + 1].action == 1
            if prevDeleted || nextDeleted { continue }

            let bare = words[i].lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: .punctuationCharacters)
            if Self.protectedNegations.contains(bare) || bare.contains(where: \.isNumber) {
                preds[i].action = 0
                continue
            }
            if i > 0 && i + 1 < words.count {
                let prevBare = words[i - 1].lowercased()
                    .replacingOccurrences(of: "’", with: "'")
                    .trimmingCharacters(in: .punctuationCharacters)
                let nextBare = words[i + 1].lowercased()
                    .replacingOccurrences(of: "’", with: "'")
                    .trimmingCharacters(in: .punctuationCharacters)
                // Allow dropping pure speech fillers ("that, like, that" -> "that that" for stutter cleanup),
                // but never drop a real conjunction/word ("going on and on" -> "going on on").
                if !prevBare.isEmpty && prevBare == nextBare && bare != prevBare && !Self.atomicSkipFillers.contains(bare) {
                    preds[i].action = 0
                    continue
                }
                // Never split a subject+verb pair leaving an orphaned pronoun before another clause starter
                // (e.g. "the I [think] it's" -> "the I it's").
                if Self.subjectPronouns.contains(prevBare) && Self.subjectBoundVerbs.contains(bare),
                    rawDeleted[i - 1] || Self.clauseStartersAfterVerb.contains(nextBare)
                {
                    preds[i].action = 0
                    continue
                }
            }
        }
    }

    private func applyClosedEdits(_ kept: inout [KeptToken]) {
        // High-precision compound merge only ("team work" -> "teamwork"):
        // require adjacent original tokens (never merge across a deleted word!) AND an unambiguous closed compound.
        guard kept.contains(where: { $0.pred.editClass == 1 && $0.pred.editProb >= editProbThreshold }) else { return }
        var out: [KeptToken] = []
        out.reserveCapacity(kept.count)
        var i = 0
        while i < kept.count {
            let cur = kept[i]
            if cur.pred.editClass == 1,
                cur.pred.editProb >= editProbThreshold,
                i + 1 < kept.count,
                kept[i + 1].origIndex == cur.origIndex + 1,
                cur.text.allSatisfy(\.isLetter),
                let nextFirst = kept[i + 1].text.first, nextFirst.isLowercase
            {
                let nextBare = kept[i + 1].text.trimmingCharacters(in: .punctuationCharacters)
                let mergedBare = (cur.text + nextBare).lowercased()
                if nextBare.allSatisfy(\.isLetter), Self.safeClosedCompounds.contains(mergedBare) {
                    var merged = kept[i + 1]
                    merged.text = cur.text + kept[i + 1].text
                    out.append(merged)
                    i += 2
                    continue
                }
            }
            out.append(cur)
            i += 1
        }
        kept = out
    }

    private func applyQuotes(_ kept: inout [KeptToken]) {
        // Never double-quote text that already contains quotation marks.
        guard !kept.contains(where: { $0.text.contains("\"") }) else { return }

        var i = 0
        while i < kept.count {
            let p = kept[i].pred
            if p.quoteClass == 3 && p.quoteProb >= quoteSingleProbThreshold {
                let prevBare = i > 0 ? kept[i - 1].text.lowercased().trimmingCharacters(in: .punctuationCharacters) : ""
                let nextBare = i + 1 < kept.count ? kept[i + 1].text.lowercased().trimmingCharacters(in: .punctuationCharacters) : ""
                if Self.singleQuoteTriggers.contains(prevBare) || nextBare == "mode" || nextBare == "button" {
                    kept[i].text = wrapSingleQuote(kept[i].text)
                }
                i += 1
            } else if p.quoteClass == 1 && p.quoteProb >= quoteSpanProbThreshold {
                // Find balanced closing quote within 1..18 words.
                let searchEnd = min(kept.count - 1, i + 18)
                var closeIdx: Int?
                if i + 1 <= searchEnd {
                    for j in (i + 1)...searchEnd {
                        if kept[j].pred.quoteClass == 2 && kept[j].pred.quoteProb >= quoteSpanProbThreshold {
                            closeIdx = j
                            break
                        }
                        if kept[j].pred.quoteClass == 1 { break }
                    }
                }
                if let end = closeIdx {
                    kept[i].text = "\"" + kept[i].text
                    kept[end].text = appendClosingQuote(kept[end].text)
                    i = end + 1
                } else {
                    i += 1
                }
            } else {
                i += 1
            }
        }
    }

    private func wrapSingleQuote(_ token: String) -> String {
        var core = token
        var trailing = ""
        while let last = core.last, ".,!?;:".contains(last) {
            trailing = String(last) + trailing
            core.removeLast()
        }
        guard !core.isEmpty else { return token }
        return "\"\(core)\"\(trailing)"
    }

    private func appendClosingQuote(_ token: String) -> String {
        var core = token
        var trailing = ""
        while let last = core.last, ",;:".contains(last) {
            trailing = String(last) + trailing
            core.removeLast()
        }
        guard !core.isEmpty else { return token }
        return "\(core)\"\(trailing)"
    }

    // In long runs the tagger can split its confidence between a full stop and a paragraph.
    // Both end the sentence. Only combine them at plausible new clauses, never before a
    // dependent phrase such as "to get work done" or "because I was late".
    static func longSentenceBoundary(next: String, boundaryClass: Int, probability: Float,
                                     paragraph: Float, threshold: Float) -> Bool {
        guard boundaryClass == 2, probability >= 0.6, probability + paragraph >= threshold else { return false }
        return ["i", "you", "we", "they", "he", "she", "it", "and", "but", "so", "then"].contains(next.lowercased())
    }

    private static let dependentOpeners: Set<String> = [
        "because", "which", "whose", "that", "where", "unless", "although", "whereas", "to", "of", "with",
    ]

    private func longSentenceBreaks(_ kept: [KeptToken]) -> Set<Int> {
        guard kept.count >= 37 else { return [] }
        var breaks: Set<Int> = []
        var start = 0
        for i in 0..<(kept.count - 5) {
            let word = kept[i].text
            let pred = kept[i].pred
            if let last = word.last, ".!?".contains(last) {
                start = i + 1
                continue
            }
            guard i - start >= 31, !word.contains("."), word.last?.isLetter == true,
                  !Self.nonTerminalWords.contains(word.lowercased()),
                  Self.longSentenceBoundary(next: kept[i + 1].text, boundaryClass: pred.boundaryClass,
                      probability: pred.boundaryProb, paragraph: pred.paraProb, threshold: sentenceInsertProbThreshold)
            else { continue }
            breaks.insert(i)
            start = i + 1
        }
        return breaks
    }

    /// Global dynamic-programming paragraph boundary decoder:
    /// Scores all candidate sentence ends (and high-confidence run-on boundaries) jointly with
    /// the model's paragraph probability + a soft block-length prior, choosing the globally optimal
    /// sequence of paragraph breaks (including 0 breaks for short/cohesive notes).
    private func chooseParagraphBreaks(_ kept: [KeptToken], sentenceBreaks: Set<Int>) -> Set<Int> {
        let total = kept.count
        guard total >= paragraphMinTotalWords else { return [] }

        // Collect candidate break indices (word index i means break AFTER kept[i]).
        struct Candidate {
            let index: Int
            let bonus: Double
        }
        var candidates: [Candidate] = []
        for i in 0..<(total - 1) {
            let wordsBefore = i + 1
            let wordsAfter = total - 1 - i
            guard wordsBefore >= paragraphMinWordsPerBlock, wordsAfter >= paragraphMinTailWords else { continue }
            let token = kept[i].text
            let pred = kept[i].pred
            // Inspect punctuation inside closing quotes (`done."`) so quoted sentence ends are recognized.
            let strippedDelims = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"')]"))
            let hasTerminal = sentenceBreaks.contains(i) || (strippedDelims.last.map { ".!?".contains($0) } ?? false)
            let bare = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if !hasTerminal && (Self.nonTerminalWords.contains(bare) ||
                Self.dependentOpeners.contains(kept[i + 1].text.lowercased())) { continue }
            // Let the length penalty consider existing sentence ends in very long notes.
            // Their original log-odds still compete with stronger breaks. No words are dropped.
            let fallback = hasTerminal && total >= 150 && pred.boundaryClass == 2 && pred.boundaryProb >= 0.6
            let minP = hasTerminal ? paragraphProbThreshold : paragraphNoPunctProbThreshold
            guard pred.paraProb >= minP || (fallback && pred.paraProb >= 0.1) else { continue }
            // Log-odds evidence from the neural paragraph head, slightly favoring real sentence ends.
            let p = Double(min(max(pred.paraProb, 1e-4), 1 - 1e-4))
            let logOdds = log(p / (1.0 - p)) + (hasTerminal ? 0.85 : -0.45)
            candidates.append(Candidate(index: i, bonus: logOdds))
        }
        guard !candidates.isEmpty else { return [] }

        // Soft length prior for a paragraph block of `len` words.
        // Prefers ~35-85 word blocks, allows tail blocks down to `paragraphMinTailWords` (16w),
        // and penalizes giant >105w walls of text so long notes reliably split at the best boundary.
        func blockScore(_ len: Int, isTail: Bool = false) -> Double {
            let minLen = isTail ? paragraphMinTailWords : paragraphMinWordsPerBlock
            if len < minLen { return -1e9 }
            if len < 26 { return -1.1 * Double(26 - len) / 10.0 }
            if len <= 85 { return 0.0 }
            let excess = Double(len - 85)
            return -(excess * excess) / 1600.0
        }

        // DP over candidate positions: nodes are start=-1, candidates[0..m-1], end=total-1.
        // `dp[k]` = best score ending a paragraph at candidate k.
        let m = candidates.count
        let breakCost = 1.45  // parsimony penalty calibrated for v3.1's sharper paragraph logits
        var dp = [Double](repeating: -1e9, count: m)
        var prev = [Int](repeating: -1, count: m)

        for k in 0..<m {
            let idx = candidates[k].index
            // Option 1: first break in the note at candidate k
            let firstLen = idx + 1
            dp[k] = blockScore(firstLen) + candidates[k].bonus - breakCost
            prev[k] = -1
            // Option 2: previous break at j < k
            for j in 0..<k {
                let blockLen = idx - candidates[j].index
                if blockLen < paragraphMinWordsPerBlock { continue }
                let score = dp[j] + blockScore(blockLen) + candidates[k].bonus - breakCost
                if score > dp[k] {
                    dp[k] = score
                    prev[k] = j
                }
            }
        }

        // Compare 0-break solution against best ending at each candidate k + tail block.
        var bestScore = blockScore(total)
        var bestLast = -1
        for k in 0..<m {
            let tailLen = total - 1 - candidates[k].index
            let score = dp[k] + blockScore(tailLen, isTail: true)
            if score > bestScore {
                bestScore = score
                bestLast = k
            }
        }

        var chosen: Set<Int> = []
        var cur = bestLast
        while cur >= 0 {
            chosen.insert(candidates[cur].index)
            cur = prev[cur]
        }
        return chosen
    }

    private func reconstructWithBoundaries(_ kept: [KeptToken]) -> String {
        let totalWords = kept.count
        let sentenceBreaks = longSentenceBreaks(kept)
        let paragraphBreaks = chooseParagraphBreaks(kept, sentenceBreaks: sentenceBreaks)

        var out = ""
        var capitalizeNext = false

        for i in 0..<totalWords {
            var token = kept[i].text
            let pred = kept[i].pred

            if capitalizeNext {
                token = capitalizeFirstLetter(token)
                capitalizeNext = false
            }

            if i > 0 && !out.hasSuffix("\n") {
                out += " "
            }

            let remaining = totalWords - 1 - i
            let strippedDelims = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"')]"))
            let hasTerminalPunct = strippedDelims.last.map { ".!?".contains($0) } ?? false
            let hasAnyPunct = strippedDelims.last.map { ".,!?;:".contains($0) } ?? false
            let bareWord = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let isGlueWord = Self.nonTerminalWords.contains(bareWord)

            // 1) Globally-chosen paragraph break
            if paragraphBreaks.contains(i) {
                if !hasTerminalPunct {
                    while let last = token.last, ",;:".contains(last) { token.removeLast() }
                    token += (pred.boundaryClass == 3 ? "?" : ".")
                }
                out += token + "\n\n"
                capitalizeNext = true
                continue
            }

            // 2) Missing sentence end in run-on transcripts (never removes existing ASR punctuation
            //    and never splits right after a dotted filename/version like `Updater.swift` or `v0.1.7`)
            if !hasAnyPunct,
                !token.contains("."),
                !isGlueWord,
                remaining >= 1,
                (pred.boundaryClass == 2 || pred.boundaryClass == 3),
                pred.boundaryProb >= sentenceInsertProbThreshold || sentenceBreaks.contains(i)
            {
                token += (pred.boundaryClass == 3 ? "?" : ".")
                out += token
                capitalizeNext = true
                continue
            }

            out += token
        }

        out = Formatter.closingUpPunctuation(out)
        return out
    }

    private func capitalizeFirstLetter(_ token: String) -> String {
        let chars = Array(token)
        for idx in chars.indices {
            if chars[idx].isLetter {
                let upper = String(chars[idx]).uppercased()
                return String(chars[..<idx]) + upper + String(chars[(idx + 1)...])
            }
        }
        return token
    }

    private func predictChunk(_ words: [String], model: MLModel) -> ([WordPrediction], Int) {
        var tokenIDs: [Int32] = [clsID]
        var wordIDs: [Int?] = [nil]
        var encodedWords = 0

        for (wordIndex, word) in words.enumerated() {
            let subTokens = tokenizeWord(word)
            if tokenIDs.count + subTokens.count + 1 > maxLength {
                // Always encode at least 1 word (truncated if absurdly long) so the chunk loop makes progress.
                if encodedWords == 0 {
                    let room = max(1, maxLength - tokenIDs.count - 1)
                    for id in subTokens.prefix(room) {
                        tokenIDs.append(id)
                        wordIDs.append(wordIndex)
                    }
                    encodedWords = 1
                }
                break
            }
            for id in subTokens {
                tokenIDs.append(id)
                wordIDs.append(wordIndex)
            }
            encodedWords += 1
        }
        tokenIDs.append(sepID)
        wordIDs.append(nil)

        let seqLen = tokenIDs.count
        let empty = [WordPrediction](repeating: WordPrediction(), count: words.count)
        guard seqLen >= 2 else { return (empty, max(1, encodedWords)) }

        return autoreleasepool {
            guard
                let idsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                let posArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32)
            else { return (empty, encodedWords) }

            let idsPtr = idsArray.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            let maskPtr = maskArray.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            let posPtr = posArray.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            for i in 0..<seqLen {
                idsPtr[i] = tokenIDs[i]
                maskPtr[i] = 1
                posPtr[i] = Int32(i)
            }

            guard
                let provider = try? MLDictionaryFeatureProvider(dictionary: [
                    "input_ids": MLFeatureValue(multiArray: idsArray),
                    "attention_mask": MLFeatureValue(multiArray: maskArray),
                    "position_ids": MLFeatureValue(multiArray: posArray),
                ]),
                let out = try? model.prediction(from: provider)
            else { return (empty, encodedWords) }

            let actionLogits = (out.featureValue(for: "action_logits") ?? out.featureValue(for: "logits"))?.multiArrayValue
            guard let actionLogits, hasShape(actionLogits, seqLen: seqLen, minClasses: 4) else { return (empty, encodedWords) }
            let rawBoundary = out.featureValue(for: "boundary_logits")?.multiArrayValue
            let boundaryLogits = rawBoundary.flatMap { hasShape($0, seqLen: seqLen, minClasses: 5) ? $0 : nil }
            let rawQuote = out.featureValue(for: "quote_logits")?.multiArrayValue
            let quoteLogits = rawQuote.flatMap { hasShape($0, seqLen: seqLen, minClasses: 4) ? $0 : nil }
            let rawEdit = out.featureValue(for: "edit_logits")?.multiArrayValue
            let editLogits = rawEdit.flatMap { hasShape($0, seqLen: seqLen, minClasses: 5) ? $0 : nil }

            var preds = [WordPrediction](repeating: WordPrediction(), count: words.count)
            var seen = [Bool](repeating: false, count: words.count)
            let aStrideSeq = actionLogits.strides[1].intValue
            let aStrideCls = actionLogits.strides[2].intValue
            let bStrideSeq = boundaryLogits?.strides[1].intValue ?? 0
            let bStrideCls = boundaryLogits?.strides[2].intValue ?? 0
            let qStrideSeq = quoteLogits?.strides[1].intValue ?? 0
            let qStrideCls = quoteLogits?.strides[2].intValue ?? 0
            let eStrideSeq = editLogits?.strides[1].intValue ?? 0
            let eStrideCls = editLogits?.strides[2].intValue ?? 0

            for ti in 0..<seqLen {
                guard let wid = wordIDs[ti], !seen[wid] else { continue }
                seen[wid] = true

                var pred = WordPrediction()
                let aProbs = softmaxProbs(actionLogits, base: ti * aStrideSeq, stride: aStrideCls, count: 4)
                var aBest = 0
                for c in 1..<4 where aProbs[c] > aProbs[aBest] { aBest = c }
                pred.action = aBest
                pred.deleteProb = aProbs[1]

                if let boundaryLogits {
                    let probs = softmaxProbs(boundaryLogits, base: ti * bStrideSeq, stride: bStrideCls, count: 5)
                    var bestIdx = 0
                    for c in 1..<5 where probs[c] > probs[bestIdx] { bestIdx = c }
                    pred.boundaryClass = bestIdx
                    pred.boundaryProb = probs[bestIdx]
                    pred.paraProb = probs[4]
                }

                if let quoteLogits {
                    let (qBest, qProb) = softmaxArgmax(quoteLogits, base: ti * qStrideSeq, stride: qStrideCls, count: 4)
                    pred.quoteClass = qBest
                    pred.quoteProb = qProb
                }

                if let editLogits {
                    let (eBest, eProb) = softmaxArgmax(editLogits, base: ti * eStrideSeq, stride: eStrideCls, count: 5)
                    pred.editClass = eBest
                    pred.editProb = eProb
                }

                preds[wid] = pred
            }
            return (preds, encodedWords)
        }
    }

    private func hasShape(_ array: MLMultiArray, seqLen: Int, minClasses: Int) -> Bool {
        array.shape.count == 3
            && array.strides.count == 3
            && array.shape[1].intValue >= seqLen
            && array.shape[2].intValue >= minClasses
    }

    private func softmaxProbs(_ array: MLMultiArray, base: Int, stride: Int, count: Int) -> [Float] {
        var vals = [Float](repeating: 0, count: count)
        var maxV: Float = -.infinity
        for c in 0..<count {
            let v = value(in: array, at: base + c * stride)
            vals[c] = v
            if v > maxV { maxV = v }
        }
        var sum: Float = 0
        for c in 0..<count {
            let e = exp(vals[c] - maxV)
            vals[c] = e
            sum += e
        }
        if sum > 0 {
            for c in 0..<count { vals[c] /= sum }
        }
        return vals
    }

    private func softmaxArgmax(_ array: MLMultiArray, base: Int, stride: Int, count: Int) -> (Int, Float) {
        let probs = softmaxProbs(array, base: base, stride: stride, count: count)
        var best = 0
        for c in 1..<count where probs[c] > probs[best] { best = c }
        return (best, probs[best])
    }

    private func value(in array: MLMultiArray, at offset: Int) -> Float {
        switch array.dataType {
        case .float16:
            return Float(array.dataPointer.bindMemory(to: Float16.self, capacity: offset + 1)[offset])
        case .float32:
            return array.dataPointer.bindMemory(to: Float.self, capacity: offset + 1)[offset]
        default:
            return array[offset].floatValue
        }
    }

    // MARK: - Loading & BERT Cased WordPiece Tokenizer

    private func ensureLoaded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if loaded && model != nil { return true }
        if loadFailed { return false }

        // Try candidates in order: bundled joint model -> user-cached joint model -> FDT fallback.
        // If a damaged joint artifact fails to load, fall through to FDT instead of permanently disabling formatting.
        var candidates: [(URL, String, Bool)] = []
        if let bundled = Self.bundledJointDirectory, Self.hasValidJointModel(in: bundled) {
            candidates.append((bundled, "YapFormatter.mlmodelc", true))
        }
        if Self.hasValidJointModel(in: Self.jointDirectory) {
            candidates.append((Self.jointDirectory, "YapFormatter.mlmodelc", true))
        }
        if hasFDTModel {
            candidates.append((Self.defaultDirectory, "FDTDisfluency.mlmodelc", false))
        }
        guard !candidates.isEmpty else { return false }

        for (chosenDir, modelFile, joint) in candidates {
            let modelURL = chosenDir.appendingPathComponent(modelFile)
            let vocabURL = chosenDir.appendingPathComponent("vocab.txt")
            guard
                FileManager.default.fileExists(atPath: modelURL.path),
                let vocabText = try? String(contentsOf: vocabURL, encoding: .utf8)
            else { continue }

            let config = MLModelConfiguration()
            // On Apple Silicon, CPU/AMX runs YapFormatter-65M in ~1.9 ms (identical to ANE,
            // 0/218 label diffs) with zero ANE contention against the streaming ASR encoder!
            #if arch(arm64)
            config.computeUnits = .cpuOnly
            #else
            config.computeUnits = .cpuAndNeuralEngine
            #endif
            guard let loadedModel = try? MLModel(contentsOf: modelURL, configuration: config) else { continue }

            var map: [String: Int32] = [:]
            map.reserveCapacity(32_000)
            var idx: Int32 = 0
            for line in vocabText.split(separator: "\n", omittingEmptySubsequences: false) {
                let token = String(line)
                if !token.isEmpty { map[token] = idx }
                idx += 1
            }
            self.vocab = map
            self.clsID = map["[CLS]"] ?? 101
            self.sepID = map["[SEP]"] ?? 102
            self.unkID = map["[UNK]"] ?? 100
            self.model = loadedModel
            self.isJointModel = joint
            self.loaded = true
            return true
        }
        self.loadFailed = true
        Log.info("DisfluencyCleaner: all candidate models failed to load; disabling for this session")
        return false
    }

    /// Splits a single whitespace-delimited word the way BERT's BasicTokenizer + WordPieceTokenizer does (cased).
    private func tokenizeWord(_ word: String) -> [Int32] {
        var pieces: [String] = []
        var current = ""
        for scalar in word.unicodeScalars {
            if isBertPunctuation(scalar) {
                if !current.isEmpty {
                    pieces.append(current)
                    current = ""
                }
                pieces.append(String(scalar))
            } else {
                current.unicodeScalars.append(scalar)
            }
        }
        if !current.isEmpty { pieces.append(current) }

        var ids: [Int32] = []
        for piece in pieces {
            ids.append(contentsOf: wordPiece(piece))
        }
        return ids.isEmpty ? [unkID] : ids
    }

    private func wordPiece(_ token: String) -> [Int32] {
        let chars = Array(token)
        guard !chars.isEmpty, chars.count <= 100 else { return [unkID] }
        if let exact = vocab[token] { return [exact] }

        var subIDs: [Int32] = []
        var start = 0
        while start < chars.count {
            var end = chars.count
            var matchedID: Int32?
            while start < end {
                var slice = String(chars[start..<end])
                if start > 0 { slice = "##" + slice }
                if let id = vocab[slice] {
                    matchedID = id
                    break
                }
                end -= 1
            }
            guard let id = matchedID else { return [unkID] }
            subIDs.append(id)
            start = end
        }
        return subIDs
    }

    private func isBertPunctuation(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if (v >= 33 && v <= 47) || (v >= 58 && v <= 64) || (v >= 91 && v <= 96) || (v >= 123 && v <= 126) {
            return true
        }
        return CharacterSet.punctuationCharacters.contains(scalar)
    }
}
