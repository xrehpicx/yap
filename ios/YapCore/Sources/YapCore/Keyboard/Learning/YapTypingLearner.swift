import Foundation

/// Watches one typing session and tells the model what turned out to be meant.
///
/// A finished word is held until the next one is finished, the cursor moves or the session
/// ends. Until then it can still be undone, swapped for another candidate or gone back into,
/// and a word that is never reaches the model. Only words typed, swiped or picked on this
/// keyboard count: text that was already in the field is not learned.
///
/// It holds a word or two of text at most, in memory, and nothing at all in a sensitive
/// field. The model checks the same conditions again before it learns anything.
struct YapTypingLearner {
    var model: YapPersonalKeyboardModel?
    /// Nothing is noted in this field. Whatever was held when it became so is dropped.
    var isSensitiveField = false {
        didSet { if isSensitiveField { forget() } }
    }

    private typealias Touch = (letter: Character, drift: YapThumbDrift)

    private struct Finished {
        var word: String
        var previous: String?
        var beforePrevious: String?
        var keepsSpelling: Bool
        /// Where the thumbs landed for it. Empty if it was corrected: the keys hit were not
        /// the ones that were meant.
        var touches: [Touch]
        /// What a swipe was read as, if it was swiped.
        var swipedAs: String?
        /// Swipes taken back just before it, which it is the right reading of.
        var refusedSwipes: [String]
        /// `resetCount` when it was finished.
        var resetCount: Int
    }

    private var finished: Finished?
    /// How many letters of the word at the cursor were typed here, by hand.
    private var typedLetters = 0
    private var touches: [Touch] = []
    /// The swipe behind the word at the cursor, once the user has gone back into it.
    private var reopenedSwipe: String?
    private var refusedSwipes: [String] = []

    init() {}

    var isActive: Bool {
        guard !isSensitiveField, let model else { return false }
        return model.allowsLearning(isSensitiveField: false)
    }

    /// The user's text this is holding. Empty once a session has ended.
    var heldText: [String] {
        [finished?.word, finished?.previous, finished?.beforePrevious, finished?.swipedAs, reopenedSwipe]
            .compactMap { $0 } + (finished?.refusedSwipes ?? []) + refusedSwipes
            + (touches.isEmpty ? [] : [String(touches.map(\.letter))])
    }

    // MARK: Keys

    mutating func letterTyped() {
        guard isActive else { return }
        typedLetters += 1
    }

    /// Where the thumb landed for the letter just typed.
    mutating func touched(_ letter: Character, _ drift: YapThumbDrift) {
        guard isActive, touches.count < typedLetters else { return }
        touches.append((letter, drift))
    }

    /// Something that is not part of a word went in. What follows starts a new one.
    mutating func wordBroken() {
        typedLetters = 0
        touches = []
        reopenedSwipe = nil
    }

    /// The word at the end of `text` was finished by a space, a Return or punctuation.
    ///
    /// - Parameters:
    ///   - text: The text before the cursor up to the end of the word, corrected if it was.
    ///   - correction: What autocorrection did to it.
    mutating func wordFinished(
        in text: String,
        startsAtFieldStart: Bool,
        correction: YapCorrectionDecision?,
        isCapsLockActive: Bool,
        traits: YapTextFieldTraits
    ) {
        defer { wordBroken() }
        // Nothing typed since the last word: a swiped or picked word is already held.
        guard isActive, typedLetters > 0 else { return }
        if correction?.source == .textReplacement {
            settle()
            refusedSwipes = []
            return
        }
        guard let token = YapKeyboardCorrectorEngine.trailingToken(in: text),
              typedLetters >= (correction?.original ?? token.text).count,
              YapKeyboardCorrectorEngine.isCorrectable(token),
              !YapSmartPunctuationEngine.isCodeLike(contextBefore: text, traits: traits)
        else { return }
        hold(
            token.text, after: token.prefix, startsAtFieldStart: startsAtFieldStart,
            isCapsLockActive: isCapsLockActive, traits: traits, touches: correction == nil ? touches : []
        )
    }

    /// - Parameter removed: What went, if it is known.
    mutating func deleted(_ count: Int, removed: String?) {
        guard isActive else { return }
        if typedLetters > 0, count <= typedLetters {
            typedLetters -= count
            if touches.count > typedLetters { touches.removeLast(touches.count - typedLetters) }
            // A swiped word gone back into and rubbed out was not the word.
            if typedLetters == 0, let swipe = reopenedSwipe {
                refuse(swipe)
                reopenedSwipe = nil
            }
        } else if count == 1, typedLetters == 0, let held = finished, let removed,
                  removed.count == 1, removed.first?.isLetter == false {
            // The space after a word went: the user is back in it.
            finished = nil
            typedLetters = held.word.count
            touches = held.touches
            reopenedSwipe = held.swipedAs
            refusedSwipes = held.refusedSwipes
        } else {
            finished = nil
            wordBroken()
            refusedSwipes = []
        }
    }

    // MARK: Swipes

    /// - Parameter text: The text before the word, with the space that went in first.
    mutating func swiped(
        _ word: String, after text: String, startsAtFieldStart: Bool, isCapsLockActive: Bool, traits: YapTextFieldTraits
    ) {
        guard isActive else { return }
        wordBroken()
        hold(
            word, after: text, startsAtFieldStart: startsAtFieldStart,
            isCapsLockActive: isCapsLockActive, traits: traits, swipedAs: word
        )
    }

    /// Another candidate took the swiped word's place.
    mutating func swipeReplaced(by word: String) {
        guard isActive, finished?.swipedAs != nil else { return }
        finished?.word = word
    }

    /// The swiped word was taken back whole.
    mutating func swipeUndone() {
        guard isActive, let swipe = finished?.swipedAs else { return }
        refusedSwipes = finished?.refusedSwipes ?? []
        finished = nil
        wordBroken()
        refuse(swipe)
    }

    private mutating func refuse(_ swipe: String) {
        guard !refusedSwipes.contains(swipe) else { return }
        refusedSwipes = (refusedSwipes + [swipe]).suffix(3)
    }

    // MARK: Suggestions and undo

    /// A candidate from the bar went in after `text`, in place of `typed` if there was a
    /// word at the cursor.
    mutating func suggestionTaken(
        _ word: String, inPlaceOf typed: String?, after text: String,
        startsAtFieldStart: Bool, isCapsLockActive: Bool, traits: YapTextFieldTraits
    ) {
        guard isActive else { return }
        if word.first.map(YapTextClass.isEmoji) == true {
            emojiTyped(word, after: text + (typed ?? ""))
            return
        }
        wordBroken()
        hold(
            word, after: text, startsAtFieldStart: startsAtFieldStart,
            isCapsLockActive: isCapsLockActive, traits: traits
        )
    }

    /// A replacement was taken back and `original` is in the text again.
    ///
    /// - Parameter isOpen: The cursor is at the end of the word, with nothing after it.
    mutating func replacementUndone(original: String, isOpen: Bool, wasCorrection: Bool) {
        guard isActive else { return }
        if wasCorrection {
            model?.recordRefusedCorrection(of: original, isSensitiveField: isSensitiveField)
        }
        wordBroken()
        if isOpen {
            finished = nil
            typedLetters = original.count
        } else if YapPersonalKeyboardModel.term(original) != nil {
            finished?.word = original
        } else {
            finished = nil
        }
    }

    /// The user kept their own spelling where a correction was about to replace it.
    func correctionRefused(of original: String) {
        guard isActive else { return }
        model?.recordRefusedCorrection(of: original, isSensitiveField: isSensitiveField)
    }

    /// - Parameter text: The text before the emoji.
    mutating func emojiTyped(_ emoji: String, after text: String) {
        guard isActive else { return }
        let trimmed = String(text.suffix(64).reversed().drop(while: YapTextClass.isInlineSpace).reversed())
        if let token = YapKeyboardCorrectorEngine.trailingToken(in: trimmed),
           YapKeyboardCorrectorEngine.isCorrectable(token) {
            model?.recordEmoji(emoji, after: token.text, isSensitiveField: isSensitiveField)
        }
        wordBroken()
    }

    // MARK: Session

    /// The cursor is somewhere else. What was finished stands.
    mutating func placeLost() {
        settle()
        wordBroken()
        refusedSwipes = []
    }

    /// Drops everything held, and learns none of it.
    mutating func forget() {
        finished = nil
        wordBroken()
        refusedSwipes = []
    }

    /// Nothing can change the finished word any more: the model learns it.
    private mutating func settle() {
        guard let word = finished else { return }
        finished = nil
        guard let model, model.resetCount == word.resetCount else { return }
        model.recordWord(
            word.word, previous: word.previous, beforePrevious: word.beforePrevious,
            keepsSpelling: word.keepsSpelling, isSensitiveField: isSensitiveField
        )
        for touch in word.touches {
            model.recordTouch(touch.drift, for: touch.letter, isSensitiveField: isSensitiveField)
        }
        for swipe in [word.swipedAs].compactMap({ $0 }) + word.refusedSwipes {
            model.recordSwipeCorrection(predicted: swipe, intended: word.word, isSensitiveField: isSensitiveField)
        }
    }

    private mutating func hold(
        _ word: String,
        after prefix: String,
        startsAtFieldStart: Bool,
        isCapsLockActive: Bool,
        traits: YapTextFieldTraits,
        touches: [Touch] = [],
        swipedAs: String? = nil
    ) {
        settle()
        defer { refusedSwipes = [] }
        guard let model, YapPersonalKeyboardModel.term(word) != nil else { return }

        let nearby = String(prefix.suffix(96))
        let previous = Self.wordBefore(nearby)
        let beforePrevious = previous.flatMap { Self.wordBefore($0.prefix) }
        // A capital the keyboard or the sentence put there says nothing about the word.
        let isCapitalGiven: Bool
        switch YapKeyboardCorrectorEngine.casePattern(of: word) {
        case .title:
            isCapitalGiven = traits.resolvedAutocapitalization == .words || YapAutoCapEvaluator.isSentenceStart(
                contextBefore: nearby, startsAtFieldStart: startsAtFieldStart && nearby.count == prefix.count
            )
        case .upper:
            isCapitalGiven = traits.resolvedAutocapitalization == .allCharacters
                || YapKeyboardCorrectorEngine.endsWithAllCapsWord(nearby)
        case .lower, .mixed:
            isCapitalGiven = false
        }
        finished = Finished(
            word: word,
            previous: previous?.text,
            beforePrevious: beforePrevious?.text,
            keepsSpelling: isCapsLockActive || isCapitalGiven,
            touches: touches,
            swipedAs: swipedAs,
            refusedSwipes: refusedSwipes.filter { $0 != swipedAs && Self.couldBeOneSwipe($0, word) },
            resetCount: model.resetCount
        )
    }

    /// The word before the cursor, with nothing but spaces after it.
    private static func wordBefore(_ text: String) -> YapTypedToken? {
        guard text.last.map(YapTextClass.isInlineSpace) == true else { return nil }
        return YapKeyboardCorrectorEngine.trailingToken(
            in: String(text.reversed().drop(while: YapTextClass.isInlineSpace).reversed())
        )
    }

    /// Whether one path could have been drawn for either word: they start and end on the
    /// same keys or on neighbours. A swipe taken back and followed by some other word
    /// altogether was a change of mind, and says nothing about the swipe.
    static func couldBeOneSwipe(_ first: String, _ second: String) -> Bool {
        guard let a = YapGlideLexicon.keyPath(of: first), let b = YapGlideLexicon.keyPath(of: second),
              let aStart = a.first, let bStart = b.first, let aEnd = a.last, let bEnd = b.last
        else { return false }
        func near(_ x: UInt8, _ y: UInt8) -> Bool {
            x == y || YapKeyboardEditDistance.areAdjacent(
                Character(UnicodeScalar(x + 97)), Character(UnicodeScalar(y + 97))
            )
        }
        return near(aStart, bStart) && near(aEnd, bEnd)
    }
}
