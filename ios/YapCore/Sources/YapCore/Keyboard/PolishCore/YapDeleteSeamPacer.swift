import Foundation

// Delete, where it matters most that it stops in time. A held Delete that takes out words waits
// a moment at the end of the sentence before, and the first Delete after dictation takes back
// the last word that was said.

// MARK: - Steps

/// Where a held Delete waits.
public enum YapDeleteSeam: String, CaseIterable, Sendable {
    case sentenceEnd
    case newline
    case pasteBoundary
}

/// What one tick of a held Delete should do: delete, or wait.
public struct YapDeletePacerStep: Equatable, Sendable {
    /// Characters to delete, one `deleteBackward()` each. 0 while waiting, when there is nothing
    /// left, and when the time given cannot be.
    public var deleteCount: Int
    /// How long to wait before asking again. `nil` when this is not a pause, and the usual
    /// repeat interval applies.
    public var pause: TimeInterval?
    /// The seam being waited at.
    public var seam: YapDeleteSeam?
    /// To be felt now, once for each pause.
    public var hapticEvent: YapHapticEvent?

    public init(
        deleteCount: Int, pause: TimeInterval? = nil, seam: YapDeleteSeam? = nil, hapticEvent: YapHapticEvent? = nil
    ) {
        self.deleteCount = deleteCount
        self.pause = pause
        self.seam = seam
        self.hapticEvent = hapticEvent
    }
}

/// The last dictated word, taken out by one tap on Delete.
public struct YapWarmDictationDelete: Equatable, Sendable, YapRedactedDebugOutput {
    /// Characters to delete before the cursor.
    public var deleteCount: Int
    /// What they are. Inserting this at the cursor undoes the delete.
    public var undoText: String

    public init(deleteCount: Int, undoText: String) {
        self.deleteCount = deleteCount
        self.undoText = undoText
    }

    public var redactedSummary: String { "YapWarmDictationDelete(\(deleteCount) characters)" }
}

// MARK: - Pacer

/// Decides what Delete takes. It holds no timer and deletes nothing itself.
///
/// Times are seconds on any clock that only goes forward, the same one for every call. A time
/// that is negative, not finite or behind the last one never makes Delete take more.
public struct YapDeleteSeamPacer: Sendable, YapRedactedDebugOutput {
    /// How long a held Delete waits at a seam.
    public static let seamPause: TimeInterval = 0.250
    /// How long after dictation landed the first Delete takes a whole word.
    public static let warmDictationWindow: TimeInterval = 4.0
    /// Paste edges remembered at once.
    static let boundaryLimit = 16
    /// The most that is kept of what was dictated. Something longer is not a word, and takes an
    /// ordinary Delete.
    static let warmWordLimit = 64
    /// One character can be any number of bytes, so they are counted too.
    static let warmWordByteLimit = 256
    private static let clockTolerance: TimeInterval = 1e-6

    private var boundaries: [YapPolishTextPosition] = []
    /// Where this hold began, until its first word delete.
    private var holdStart: YapPolishTextPosition?
    /// The seam the cursor is at has been waited at, or is where the hold began.
    private var isPastSeam = false
    private var pausedUntil: (time: TimeInterval, seam: YapDeleteSeam)?
    private(set) var warmDictation: WarmDictation?
    /// When dictation last landed or Delete was last tapped.
    private var lastEventAt: TimeInterval?
    /// The last tick of this hold. Each hold starts afresh, so a clock that went wrong in one
    /// does not leave Delete stuck in the next.
    private var lastHoldTickAt: TimeInterval?

    /// What the first Delete needs to know, and no more: the dictated text itself is not kept.
    struct WarmDictation: Sendable, YapRedactedDebugOutput {
        /// The last word, as Delete would take it.
        var lastWord: String
        /// The end of the text, as a hash, to see that it is still what is before the cursor.
        var end: YapPolishTextPosition
        /// How many characters `end` stands for.
        var endLength: Int
        var landedAt: TimeInterval

        init?(_ text: String, landedAt: TimeInterval) {
            // One more than the limit is enough to see that a word is over it.
            let word = YapDeleteSeamPacer.lastSpokenWord(in: String(text.suffix(warmWordLimit + 1)))
            guard !word.isEmpty, word.count <= warmWordLimit, word.utf8.count <= warmWordByteLimit else { return nil }
            let tail = text.suffix(YapPolishTextPosition.length)
            lastWord = String(word)
            end = YapPolishTextPosition(tail)
            endLength = tail.count
            self.landedAt = landedAt
        }

        /// Whether the text before the cursor still ends in what was dictated. An app that
        /// reports only the end of a long text is still believed.
        func isAtEnd(of context: String) -> Bool {
            YapPolishTextPosition(context.suffix(endLength)) == end
                && (context.hasSuffix(lastWord) || lastWord.hasSuffix(context))
        }

        var redactedSummary: String { "WarmDictation(\(lastWord.count) characters)" }
    }

    public init() {}

    // MARK: What happened

    /// Pasted text went in. Both its edges are seams.
    ///
    /// - Parameter before: The text before the cursor when it did.
    public mutating func pasteLanded(_ text: String, before: String) {
        warmDictation = nil
        guard !text.isEmpty else { return }
        for edge in [YapPolishTextPosition(before), YapPolishTextPosition(before + text)] {
            boundaries.removeAll { $0 == edge }
            boundaries.append(edge)
        }
        boundaries.removeFirst(max(0, boundaries.count - Self.boundaryLimit))
    }

    /// Dictated text went in.
    ///
    /// - Parameter text: Exactly what was inserted, with the spaces round it. Only its last word
    ///   is kept.
    public mutating func dictationLanded(_ text: String, at now: TimeInterval) {
        // Whatever the time, what landed before is no longer at the cursor.
        warmDictation = nil
        guard YapPolishClock.isValid(now, after: lastEventAt) else { return }
        lastEventAt = now
        warmDictation = WarmDictation(text, landedAt: now)
    }

    /// A key was typed, a suggestion went in or the cursor moved. The next Delete is an
    /// ordinary one.
    public mutating func edited() {
        warmDictation = nil
    }

    /// Another field.
    public mutating func reset() {
        self = YapDeleteSeamPacer()
    }

    // MARK: The first Delete after dictation

    /// Delete was tapped. Only the first tap after dictation can take a word.
    ///
    /// - Parameter contextBefore: The text before the cursor. `nil` when the app does not say,
    ///   and then what was dictated is trusted.
    /// - Returns: `nil` for an ordinary Delete.
    public mutating func deleteTapped(contextBefore: String?, at now: TimeInterval) -> YapWarmDictationDelete? {
        let warm = warmDictation
        warmDictation = nil
        guard YapPolishClock.isValid(now, after: lastEventAt) else { return nil }
        lastEventAt = now
        guard let warm, now - warm.landedAt <= Self.warmDictationWindow + Self.clockTolerance,
              contextBefore.map(warm.isAtEnd) ?? true
        else { return nil }
        return YapWarmDictationDelete(deleteCount: warm.lastWord.count, undoText: warm.lastWord)
    }

    /// The last word of `text` with its punctuation, the spaces after it and the space before it.
    /// Empty where words are not set apart by spaces, as in Chinese: a character at a time is
    /// right there.
    static func lastSpokenWord(in text: String) -> Substring {
        var start = text.endIndex
        func skipBack(while matches: (Character) -> Bool) {
            while start > text.startIndex, matches(text[text.index(before: start)]) {
                start = text.index(before: start)
            }
        }
        skipBack(while: YapTextClass.isInlineSpace)
        let end = start
        skipBack { !$0.isWhitespace }
        let word = text[start..<end]
        guard !word.isEmpty, !word.contains(where: YapSeamRepairEngine.isUnspacedScript) else { return "" }
        skipBack(while: YapTextClass.isInlineSpace)
        return text[start...]
    }

    // MARK: A held Delete

    /// Delete came down, before anything was deleted. A seam that is already at the cursor is
    /// not waited at: the user can see where they started.
    public mutating func beginHold(contextBefore: String) {
        endHold()
        holdStart = YapPolishTextPosition(contextBefore)
    }

    /// The finger was lifted, or the touch was cancelled.
    public mutating func endHold() {
        pausedUntil = nil
        isPastSeam = false
        holdStart = nil
        lastHoldTickAt = nil
    }

    /// The held Delete is about to take out a word. When the time cannot be, nothing is deleted
    /// and a pause goes on: a held Delete may be slow, but must not overshoot.
    public mutating func nextWordDelete(contextBefore: String, at now: TimeInterval) -> YapDeletePacerStep {
        guard YapPolishClock.isValid(now, after: lastHoldTickAt) else {
            guard let paused = pausedUntil, let lastHoldTickAt else { return YapDeletePacerStep(deleteCount: 0) }
            return YapDeletePacerStep(deleteCount: 0, pause: paused.time - lastHoldTickAt, seam: paused.seam)
        }
        lastHoldTickAt = now
        if let paused = pausedUntil {
            let left = paused.time - now
            if left > Self.clockTolerance {
                return YapDeletePacerStep(deleteCount: 0, pause: left, seam: paused.seam)
            }
            pausedUntil = nil
        }

        if let start = holdStart {
            isPastSeam = start == YapPolishTextPosition(contextBefore)
            holdStart = nil
        }
        let length = YapBackspaceEngine.wordDeletionLength(in: contextBefore)
        guard length > 0 else { return YapDeletePacerStep(deleteCount: 0) }
        if let seam = seam(at: contextBefore) {
            if !isPastSeam {
                isPastSeam = true
                pausedUntil = (now + Self.seamPause, seam)
                return YapDeletePacerStep(
                    deleteCount: 0, pause: Self.seamPause, seam: seam, hapticEvent: .sentenceSeam
                )
            }
        } else {
            isPastSeam = false
        }
        let count = lengthToBoundary(within: length, of: contextBefore)
        // A paste can sit right against a sentence end. Each edge is a stop of its own.
        if count < length { isPastSeam = false }
        return YapDeletePacerStep(deleteCount: count)
    }

    /// The seam right before the cursor.
    private func seam(at context: String) -> YapDeleteSeam? {
        guard !context.isEmpty else { return nil }
        let end = context.last { !YapTextClass.isInlineSpace($0) }
        if end?.isNewline == true { return .newline }
        // A full stop needs its space, or "yap.app" would be two sentences.
        if let end, ["!", "?", "…", "।"].contains(end) { return .sentenceEnd }
        if YapAutoCapEvaluator.isSentenceStart(contextBefore: context, startsAtFieldStart: false) {
            return .sentenceEnd
        }
        return !boundaries.isEmpty && boundaries.contains(YapPolishTextPosition(context)) ? .pasteBoundary : nil
    }

    /// `length`, or less when the edge of a paste is inside the word: "foo" typed, "bar" pasted.
    private func lengthToBoundary(within length: Int, of context: String) -> Int {
        guard !boundaries.isEmpty, length > 1 else { return length }
        var rest = context.dropLast()
        for count in 1..<min(length, 64) {
            if boundaries.contains(YapPolishTextPosition(rest)) { return count }
            rest = rest.dropLast()
        }
        return length
    }

    public var redactedSummary: String {
        "YapDeleteSeamPacer(\(boundaries.count) boundaries, warm: \(warmDictation != nil), "
            + "paused: \(pausedUntil != nil))"
    }
}
