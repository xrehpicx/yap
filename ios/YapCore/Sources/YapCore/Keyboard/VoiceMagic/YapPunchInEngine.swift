import Foundation

/// What to do to the text before the cursor to patch it with what was said.
///
/// Counts and offsets are grapheme clusters, one for each `deleteBackward()`. The plan is
/// for the context it was made from and for a cursor with nothing selected: check
/// `canApply(to:)` just before applying it, since the field may have changed while the
/// recognizer was working.
public struct YapPunchInEdit: Equatable, Sendable {
    public var deleteBackwardCount: Int
    /// Inserted once those are deleted. It ends with what was after the change, unchanged.
    public var replacementText: String
    /// The words that change. Empty text when words are only added.
    public var changedOriginalSpan: YapVoiceTextSpan
    /// What they become, at its offset in the new text. Empty when words are only removed.
    public var changedNewSpan: YapVoiceTextSpan
    /// 0 to 1.
    public var confidence: Double
    /// Show the change and wait for a tap. When false it is safe to apply at once.
    public var requiresConfirmation: Bool
    /// Exactly what was deleted. To undo: delete `undoDeleteBackwardCount`, insert this.
    public var undoRestoreText: String

    public var undoDeleteBackwardCount: Int { replacementText.count }

    /// Whether the text before the cursor still ends in what this edit is going to delete.
    public func canApply(to documentContextBeforeInput: String?) -> Bool {
        YapTextClass.ends(documentContextBeforeInput ?? "", with: undoRestoreText)
    }

    /// Whether the text before the cursor still ends in what this edit inserted.
    public func canUndo(in documentContextBeforeInput: String?) -> Bool {
        YapTextClass.ends(documentContextBeforeInput ?? "", with: replacementText)
    }
}

/// Punch-In: say a phrase again the way it should have been, and only the words that differ
/// change.
///
/// The words that were said are lined up with the end of the text. The ones that agree say
/// where the phrase belongs; the ones that do not are the edit. "Thursday at five" over
/// "Let's meet Tuesday at five by the pier." is held in place by "at five" and changes
/// "Tuesday".
///
/// An edit may be applied without asking only when it is plain: one stretch of words, held in
/// place by words around it, with no other place the phrase fits about as well.
public enum YapPunchInEngine {
    /// How far back a patch is looked for, and how long one may be.
    static let searchedCharacters = 600
    static let maximumPatchWords = 24
    static let minimumConfidence = 0.45
    static let automaticConfidence = 0.8
    /// Two places whose confidence is closer than this cannot be told apart.
    static let ambiguityMargin = 0.1

    /// - Parameters:
    ///   - documentContextAfterInput: when it goes on with the word before the cursor, that
    ///     word is only part of one and is left alone.
    ///   - isContextTruncated: the host reported less than the whole text. The edit always
    ///     asks first then.
    ///   - knownNames: contacts and vocabulary, which keep their capital in mid-sentence.
    /// - Returns: `nil` under Privacy Lock, in a sensitive field, when nothing would change, and when
    ///   the phrase does not fit anywhere: it is ordinary dictation then.
    public static func edit(
        documentContextBeforeInput: String?,
        spokenPatch: String,
        isPrivacyLocked: Bool,
        isSensitiveField: Bool,
        documentContextAfterInput: String? = nil,
        isContextTruncated: Bool = false,
        knownNames: [String] = []
    ) -> YapPunchInEdit? {
        guard !isPrivacyLocked, !isSensitiveField, let context = documentContextBeforeInput, !context.isEmpty else { return nil }
        let patch = YapVoiceMagicText.words(in: spokenPatch)
        guard !patch.isEmpty, patch.count <= maximumPatchWords else { return nil }

        let characters = Array(context)
        var target = searchedWords(in: characters, isContextTruncated: isContextTruncated)
        if let last = target.last, last.end == characters.count, let next = documentContextAfterInput?.first,
           YapTextClass.isWordCharacter(next) {
            target.removeLast()
        }
        guard !target.isEmpty else { return nil }
        let names = Set(knownNames.flatMap { YapVoiceMagicText.words(in: $0) }.map(\.normalized))

        // "No, Thursday at five": the "no" is said to Yap.
        let cue = leadingCue(of: patch)
        if cue > 0, let edit = edit(
            characters, target, Array(patch[cue...]), isContextTruncated: isContextTruncated, names: names
        ) { return edit }
        guard var whole = edit(characters, target, patch, isContextTruncated: isContextTruncated, names: names) else { return nil }
        if cue > 0 { whole.requiresConfirmation = true }
        return whole
    }

    // MARK: Lining Up

    private typealias Word = YapVoiceMagicText.Word

    /// How a word that was said goes with one in the text.
    private enum Fit: Equatable {
        case same
        /// Said the same way, spelled another.
        case sounds
        /// A day for a day, a number for a number.
        case kind
        case similar(Double)
        case unrelated
    }

    private enum Step {
        case pair(text: Int, patch: Int, fit: Fit)
        case insert(patch: Int)
        case delete(text: Int)
    }

    private struct Alignment {
        var steps: [Step]
        var score: Double
        var confidence: Double
        var start: Int
    }

    private static let insertCost = 0.5
    private static let deleteCost = 0.55

    private static func searchedWords(in characters: [Character], isContextTruncated: Bool) -> [Word] {
        let cut = max(0, characters.count - searchedCharacters)
        var words = YapVoiceMagicText.words(in: Array(characters[cut...]))
        // Whether the first word starts a sentence is not known when the text before it is
        // not, and it may be the end of a longer one.
        if cut > 0, !words.isEmpty { words.removeFirst() }
        if isContextTruncated, !words.isEmpty { words[0].startsSentence = false }
        for index in words.indices {
            words[index].start += cut
            words[index].end += cut
        }
        return words
    }

    private static func leadingCue(of patch: [Word]) -> Int {
        let said = patch.prefix(3).map(\.normalized)
        for cue in [["no", "i", "mean"], ["i", "mean"], ["make", "that"], ["no", "wait"], ["no"], ["sorry"], ["actually"], ["wait"]]
        where patch.count > cue.count && said.starts(with: cue) {
            return cue.count
        }
        return 0
    }

    private static func fit(_ text: Word, _ said: Word) -> Fit {
        if text.normalized == said.normalized { return .same }
        if let kind = YapVoiceMagicText.kind(of: text.normalized), kind == YapVoiceMagicText.kind(of: said.normalized) {
            return .kind
        }
        if YapPhoneticDistance.soundsTheSame(text.core, said.core) { return .sounds }
        guard text.isContent, said.isContent else { return .unrelated }
        let similarity = YapPhoneticDistance.similarity(text.core, said.core)
        return similarity >= 0.6 ? .similar(similarity) : .unrelated
    }

    private static func weight(_ word: Word) -> Double { word.isContent ? 1 : 0.5 }

    private static func score(_ fit: Fit, _ text: Word, _ said: Word) -> Double {
        switch fit {
        case .same: return weight(said)
        case .sounds: return weight(said) * 0.9
        case .kind: return 0.5
        case .similar(let similarity): return similarity * 0.6
        // A small word does not take the place of one that says something.
        case .unrelated: return text.isContent == said.isContent ? -0.3 : -0.9
        }
    }

    /// The best way to lay the whole patch over the text for each word it could start on.
    private static func alignments(of patch: [Word], over text: [Word]) -> [Alignment] {
        let fits = text.map { word in patch.map { fit(word, $0) } }
        // best[t][p]: the patch from p on over the text from t on, wherever that ends.
        var best = [[Double]](repeating: [Double](repeating: 0, count: patch.count + 1), count: text.count + 1)
        for p in patch.indices.reversed() { best[text.count][p] = best[text.count][p + 1] - insertCost }
        func pairScore(_ t: Int, _ p: Int) -> Double { score(fits[t][p], text[t], patch[p]) + best[t + 1][p + 1] }
        for t in text.indices.reversed() {
            for p in patch.indices.reversed() {
                best[t][p] = max(pairScore(t, p), best[t][p + 1] - insertCost, best[t + 1][p] - deleteCost)
            }
        }

        return text.indices.map { start in
            // Words said before the first that has a place in the text.
            var skipped = 0
            var score = -Double.infinity
            for p in patch.indices {
                let candidate = pairScore(start, p) - Double(p) * insertCost
                if candidate > score { (score, skipped) = (candidate, p) }
            }
            var steps: [Step] = (0..<skipped).map { .insert(patch: $0) }
            steps.append(.pair(text: start, patch: skipped, fit: fits[start][skipped]))
            var t = start + 1
            var p = skipped + 1
            while p < patch.count {
                if t < text.count, best[t][p] == pairScore(t, p) {
                    steps.append(.pair(text: t, patch: p, fit: fits[t][p]))
                    t += 1
                    p += 1
                } else if best[t][p] == best[t][p + 1] - insertCost {
                    steps.append(.insert(patch: p))
                    p += 1
                } else {
                    steps.append(.delete(text: t))
                    t += 1
                }
            }
            return Alignment(steps: steps, score: score, confidence: confidence(of: steps, patch: patch), start: start)
        }
    }

    /// How much of the patch is accounted for by the text it is laid over.
    private static func confidence(of steps: [Step], patch: [Word]) -> Double {
        var sum = 0.0
        var deleted = 0.0
        for step in steps {
            switch step {
            case .pair(_, let p, let fit):
                switch fit {
                case .same: sum += weight(patch[p])
                case .sounds: sum += weight(patch[p]) * 0.95
                case .kind: sum += weight(patch[p]) * 0.7
                case .similar(let similarity): sum += weight(patch[p]) * similarity * 0.8
                case .unrelated: sum += weight(patch[p]) * 0.2
                }
            case .insert(let p): sum += weight(patch[p]) * 0.3
            case .delete: deleted += 0.15
            }
        }
        return min(max(sum / patch.reduce(0) { $0 + weight($1) } - deleted, 0), 1)
    }

    // MARK: The Edit

    private struct Change {
        var start: Int
        var end: Int
        var text: String
    }

    private static func edit(
        _ characters: [Character], _ text: [Word], _ patch: [Word], isContextTruncated: Bool, names: Set<String>
    ) -> YapPunchInEdit? {
        let all = alignments(of: patch, over: text)
        // The later of two that are as good: what was just written is what gets patched.
        guard let best = all.max(by: { ($0.score, $0.start) < ($1.score, $1.start) }),
              best.confidence >= minimumConfidence else { return nil }

        var anchors = 0
        var hasContentAnchor = false
        var soundAlikes = 0
        var changedSteps: [Int] = []
        var isPlain = true
        for (index, step) in best.steps.enumerated() {
            switch step {
            case .pair(let t, _, let fit):
                switch fit {
                case .same:
                    anchors += 1
                    hasContentAnchor = hasContentAnchor || text[t].isContent
                case .sounds: soundAlikes += 1
                case .kind, .similar: changedSteps.append(index)
                case .unrelated:
                    changedSteps.append(index)
                    // With nothing agreeing on both sides of it, this may be the start or the
                    // end of something else.
                    if index == 0 || index == best.steps.count - 1 { isPlain = false }
                }
            case .insert, .delete:
                changedSteps.append(index)
                isPlain = false
            }
        }
        // Said again with only the spelling different: the spelling is what is meant.
        let respells = changedSteps.isEmpty && soundAlikes > 0
        if respells { isPlain = false }
        guard respells || !changedSteps.isEmpty else { return nil }
        // Nothing agrees: only a word much like the one it replaces will do.
        if anchors == 0, best.steps.contains(where: { step in
            switch step {
            case .pair(_, _, .unrelated), .insert, .delete: return true
            case .pair: return false
            }
        }) { return nil }

        let changes = changes(for: best.steps, text: text, patch: patch, respells: respells, names: names)
            .filter { $0.text != String(characters[$0.start..<$0.end]) }
        guard let first = changes.first else { return nil }
        let end = changes.map(\.end).max() ?? first.end
        var changed = ""
        var position = first.start
        for change in changes {
            if change.start > position { changed += String(characters[position..<change.start]) }
            changed += change.text
            position = max(position, change.end)
        }

        let isAmbiguous = all.contains { $0.start != best.start && $0.confidence > best.confidence - ambiguityMargin }
        let isOneStretch = zip(changedSteps, changedSteps.dropFirst()).allSatisfy { $1 == $0 + 1 } && changedSteps.count <= 3
        let isHeld = hasContentAnchor || anchors >= 2
        var confidence = best.confidence
        if !isHeld { confidence = min(confidence, 0.6) }
        if isAmbiguous { confidence *= 0.7 }

        let tail = String(characters[end...])
        return YapPunchInEdit(
            deleteBackwardCount: characters.count - first.start,
            replacementText: changed + tail,
            changedOriginalSpan: YapVoiceTextSpan(text: String(characters[first.start..<end]), offset: first.start),
            changedNewSpan: YapVoiceTextSpan(text: changed, offset: first.start),
            confidence: confidence,
            requiresConfirmation: isContextTruncated || isAmbiguous || !isHeld || !isPlain || !isOneStretch
                || confidence < automaticConfidence,
            undoRestoreText: String(characters[first.start...])
        )
    }

    /// Changes to the text, in order. Punctuation and spaces around a word that is replaced
    /// are not part of the change, so they stay.
    private static func changes(
        for steps: [Step], text: [Word], patch: [Word], respells: Bool, names: Set<String>
    ) -> [Change] {
        var changes: [Change] = []
        var previous: Int?
        // The words so far have moved the start of a sentence.
        var opensSentence = false
        for step in steps {
            switch step {
            case .pair(let t, let p, let fit):
                let word = text[t]
                let isKept = fit == .same || (fit == .sounds && !respells)
                if !isKept {
                    var new = cased(patch[p], at: p, replacing: word, names: names)
                    if opensSentence { new = YapVoiceMagicText.capitalizingFirst(new) }
                    changes.append(Change(start: word.start, end: word.end, text: new))
                } else if opensSentence {
                    changes.append(Change(start: word.start, end: word.end, text: YapVoiceMagicText.capitalizingFirst(word.core)))
                } else if previous == nil, p > 0, word.startsSentence, fit == .same,
                          patch[p].core.first?.isLowercase == true {
                    // A word was put in front of it.
                    changes.append(Change(start: word.start, end: word.end, text: YapVoiceMagicText.lowercasingFirst(word.core)))
                }
                opensSentence = false
                previous = t
            case .insert(let p):
                if let previous {
                    let end = text[previous].end
                    changes.append(Change(start: end, end: end, text: " " + cased(patch[p], at: p, replacing: nil, names: names)))
                } else if let next = firstText(in: steps) {
                    var new = cased(patch[p], at: p, replacing: nil, names: names)
                    if p == 0, text[next].startsSentence { new = YapVoiceMagicText.capitalizingFirst(new) }
                    changes.append(Change(start: text[next].start, end: text[next].start, text: new + " "))
                }
            case .delete(let t):
                // There is always a word after it: a patch never ends in words it left out.
                changes.append(Change(start: text[t].start, end: text[t + 1].start, text: ""))
                if text[t].startsSentence { opensSentence = true }
            }
        }
        return changes.enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
    }

    private static func firstText(in steps: [Step]) -> Int? {
        for case .pair(let t, _, _) in steps { return t }
        return nil
    }

    /// The word as it is written where it goes. A recognizer starts every phrase with a
    /// capital, which says nothing about the word.
    private static func cased(_ said: Word, at index: Int, replacing old: Word?, names: Set<String>) -> String {
        let core = said.core
        if YapVoiceMagicText.hasOwnSpelling(core) { return core }
        if old?.startsSentence == true || YapVoiceMagicText.isAlwaysCapitalized(said.normalized)
            || YapVoiceMagicText.isFirstPerson(core) || names.contains(said.normalized) {
            return YapVoiceMagicText.capitalizingFirst(core)
        }
        guard index == 0, core.first?.isUppercase == true else { return core }
        let replacesName = old.map { old in
            old.core.first?.isUppercase == true && !YapVoiceMagicText.isAlwaysCapitalized(old.normalized)
                && !YapVoiceMagicText.isFirstPerson(old.core)
        } ?? false
        return replacesName ? core : YapVoiceMagicText.lowercasingFirst(core)
    }
}
