import CryptoKit
import Foundation

/// The deterministic text cleanup dictation gets, made safe for a record of what other people said.
///
/// A dictation is an instruction to Yap, so "at three, wait no, four" becomes "at four". In an Ambient
/// transcript somebody said both. Every pass here is therefore checked: fillers, stutters and
/// half-words may go, but a number, a negation or a word that carries meaning may not. A pass that
/// would lose one is undone for that turn and the next, gentler one is tried. Spoken commands
/// ("question mark", "new line") are left as speech. No language model takes part.
enum AmbientTextFormatter {
    struct Outcome: Equatable, Sendable {
        var changedTurns = 0
        /// Turns left closer to what was heard because a pass would have dropped content.
        var keptVerbatimTurns = 0
        /// Fillers as they were heard, by speaker: the finished text no longer has them.
        var fillers: [String: [String: Int]] = [:]
    }

    /// `useModels`: also the two small on-device taggers dictation uses, where they are installed.
    /// Both run on the CPU, so the Neural Engine stays free for dictation.
    @discardableResult
    static func apply(to doc: inout MeetingTranscriptDocument, useModels: Bool = true) -> Outcome {
        var outcome = Outcome()
        for i in doc.segments.indices where !doc.segments[i].isPeerMuted {
            let heard = doc.segments[i].text
            guard heard.contains(where: \.isLetter) else { continue }
            for (filler, count) in fillers(in: heard) {
                outcome.fillers[doc.segments[i].speakerId, default: [:]][filler, default: 0] += count
            }
            let result = clean(heard, useModels: useModels)
            if result.refusedAPass { outcome.keptVerbatimTurns += 1 }
            guard result.text != heard else { continue }
            doc.segments[i].text = result.text
            if !doc.segments[i].words.isEmpty {
                doc.segments[i].words = MeetingVocabularyCorrector.reconcileWords(
                    doc.segments[i].words, updatedText: result.text)
            }
            outcome.changedTurns += 1
        }
        return outcome
    }

    static func clean(_ heard: String, useModels: Bool = true) -> (text: String, refusedAPass: Bool) {
        var refused = false
        var text = heard
        func attempt(_ pass: (String) -> String) -> Bool {
            let next = singleLine(pass(text), like: heard)
            guard preservesContent(from: text, to: next) else {
                refused = true
                return false
            }
            text = next
            return true
        }
        let full = Formatter.Options(
            removeFillers: true, cleanRestarts: true, spokenPunctuation: false, capitalizeSentences: false)
        let fillersOnly = Formatter.Options(
            removeFillers: true, cleanRestarts: false, spokenPunctuation: false, capitalizeSentences: false)
        _ = attempt(HesitationCleaner.clean)
        if !attempt({ Formatter.format($0, options: full) }) {
            _ = attempt { Formatter.format($0, options: fillersOnly) }
        }
        if useModels, DisfluencyCleaner.shared.isAvailable {
            _ = attempt { before in
                let after = Formatter.collapseSpliceDuplicates(DisfluencyCleaner.shared.clean(before), original: before)
                return Formatter.tidy(after, capitalize: false)
            }
        }
        if useModels, SentenceRepairer.shared.isAvailable {
            _ = attempt { before in
                let after = Formatter.collapseSpliceDuplicates(SentenceRepairer.shared.repair(before), original: before)
                return Formatter.tidy(after, capitalize: false)
            }
        }
        _ = attempt(Vocabulary.unifyWithinNote)
        return (text, refused)
    }

    private static func singleLine(_ text: String, like heard: String) -> String {
        guard !heard.contains("\n"), text.contains("\n") else { return text }
        return text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    // MARK: - What may not be lost

    private static let hums: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "hm", "hmm", "mm", "mhm"]
    /// Words that are only sometimes fillers. Losing one of them loses nothing that was said.
    private static let softFillers: Set<String> = [
        "like", "know", "mean", "well", "basically", "actually", "literally", "just", "sort", "kind", "okay", "yeah",
    ]
    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "neither", "nor", "without", "cannot",
    ]
    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
        "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
        "half", "quarter", "first", "second", "third", "dozen",
    ]

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    private static func isNegation(_ word: String) -> Bool { negations.contains(word) || word.hasSuffix("n't") }

    /// Whether `after` still says everything `before` did.
    static func preservesContent(from before: String, to after: String) -> Bool {
        guard before != after else { return true }
        let said = words(before), kept = words(after)
        guard !kept.isEmpty || said.isEmpty else { return false }
        let keptSet = Set(kept)

        guard said.allSatisfy({ !isNegation($0) || keptSet.contains($0) }) else { return false }

        let saidDigits = said.filter { $0.contains(where: \.isNumber) }
        let keptDigits = kept.filter { $0.contains(where: \.isNumber) }
        guard Set(saidDigits).isSubset(of: Set(keptDigits)) else { return false }
        let newDigits = Set(keptDigits).subtracting(saidDigits)
        let saidNumbers = Set(said).intersection(numberWords), lostNumbers = saidNumbers.subtracting(keptSet)
        // "twenty five" may become "25", and only then may the words go. No digits out of nowhere.
        guard newDigits.isEmpty == lostNumbers.isEmpty else { return false }

        let run = String(after.lowercased().filter { $0.isLetter || $0.isNumber })
        for word in Set(said) where word.count >= 3 && !keptSet.contains(word) {
            if hums.contains(word) || softFillers.contains(word) || numberWords.contains(word) { continue }
            // Joined ("open router" → "OpenRouter"), or the first try at a word that was then finished.
            let letters = word.filter { $0.isLetter || $0.isNumber }
            if run.contains(letters) || kept.contains(where: { $0.hasPrefix(word) }) { continue }
            if word.count == 3, Vocabulary.isEveryday(word), !newDigits.isEmpty { continue } // "five and a half"
            return false
        }
        // The other direction: a cleanup takes away, it does not make things up.
        let saidRun = String(before.lowercased().filter { $0.isLetter || $0.isNumber })
        for word in keptSet.subtracting(said) where word.count >= 4 && !word.contains(where: \.isNumber) {
            let letters = word.filter(\.isLetter)
            if saidRun.contains(letters) { continue }
            let nearest = said.contains { Vocabulary.looksLikeMishearing($0, of: word) }
            guard nearest else { return false }
        }
        return true
    }

    /// Hums, and "you know" / "I mean" / "like" between commas, as they were said.
    static func fillers(in text: String) -> [String: Int] {
        var out: [String: Int] = [:]
        for word in words(text) where hums.contains(word) { out[word, default: 0] += 1 }
        let lower = text.lowercased()
        for phrase in ["you know", "i mean", "like"] {
            let count = lower.components(separatedBy: ", \(phrase),").count - 1
            if count > 0 { out[phrase, default: 0] += count }
        }
        return out
    }

    /// SHA-256 of every turn's text, to tell whether two transcripts say the same.
    static func transcriptHash(_ segments: [MeetingSegment]) -> String {
        let text = segments.lazy.filter { !$0.isPeerMuted }.map(\.text).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
