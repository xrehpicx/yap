import Foundation

/// The word or two of text a typing session holds, and nothing else does.
///
/// It is an object so that the model can clear it the moment Privacy Lock goes on or
/// everything is reset, from whatever thread that happens on.
final class YapHeldWords: @unchecked Sendable {
    typealias Touch = (letter: Character, drift: YapThumbDrift)

    struct Finished {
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
    }

    struct Contents {
        var finished: Finished?
        /// How many letters of the word at the cursor were typed here, by hand.
        var typedLetters = 0
        var touches: [Touch] = []
        /// The swipe behind the word at the cursor, once the user has gone back into it.
        var reopenedSwipe: String?
        var refusedSwipes: [String] = []
        /// What the user typed where a correction, a suggestion or a shortcut now stands.
        var replaced: String?
    }

    private let lock = NSLock()
    private var stored = Contents()

    var contents: Contents {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// Changes one thing and leaves the rest as it is, even if it was cleared a moment ago.
    func set<Value>(_ field: WritableKeyPath<Contents, Value>, to value: Value) {
        lock.lock()
        defer { lock.unlock() }
        stored[keyPath: field] = value
    }

    func clear() { set(\.self, to: Contents()) }
}

/// Watches one typing session and tells the model what turned out to be meant.
///
/// A finished word is held until the next one is finished, the cursor moves or the session
/// ends. Until then it can still be undone, swapped for another candidate or gone back into,
/// and a word that is never reaches the model. Only words typed, swiped or picked on this
/// keyboard count: text that was already in the field is not learned.
///
/// It holds a word or two of text at most, in memory, and nothing at all in a sensitive
/// field or under Privacy Lock. When either begins, or everything is reset, what is held is
/// dropped. What was typed meanwhile is still in the field afterwards, so from then on a word
/// counts only if every letter of it was seen going in, and the word before it only if that
/// one did too. The model checks the same conditions again before it learns anything.
struct YapTypingLearner {
    var model: YapPersonalKeyboardModel? {
        didSet {
            held.clear()
            model?.watch(held)
            epoch = model?.epoch ?? 0
        }
    }
    /// Nothing is noted in this field. Whatever was held when it became so is dropped.
    var isSensitiveField = false {
        didSet { if isSensitiveField { hide() } }
    }

    private typealias Touch = YapHeldWords.Touch
    private typealias Finished = YapHeldWords.Finished

    private let held = YapHeldWords()
    /// The model's epoch that everything held belongs to.
    private var epoch = 0
    /// Something may have been typed while nothing was noted, and may be in the text still.
    /// It stays so: the user can come back to that text at any time.
    private var mayFollowHiddenText = false

    private var finished: Finished? {
        get { held.contents.finished }
        nonmutating set { held.set(\.finished, to: newValue) }
    }
    private var typedLetters: Int {
        get { held.contents.typedLetters }
        nonmutating set { held.set(\.typedLetters, to: newValue) }
    }
    private var touches: [Touch] {
        get { held.contents.touches }
        nonmutating set { held.set(\.touches, to: newValue) }
    }
    private var reopenedSwipe: String? {
        get { held.contents.reopenedSwipe }
        nonmutating set { held.set(\.reopenedSwipe, to: newValue) }
    }
    private var refusedSwipes: [String] {
        get { held.contents.refusedSwipes }
        nonmutating set { held.set(\.refusedSwipes, to: newValue) }
    }
    private var replaced: String? {
        get { held.contents.replaced }
        nonmutating set { held.set(\.replaced, to: newValue) }
    }

    /// Where the letters are, for telling which swipes are alike.
    var letterKeys = YapLetterKeyMap.qwerty

    init() {}

    /// Whether what is typed now may be noted. Everything that notes something asks this
    /// first, and nothing held outlives a "no" or a change of epoch.
    mutating func isListening() -> Bool {
        guard let model else {
            hide()
            return false
        }
        let conditions = model.learningConditions
        if conditions.epoch != epoch {
            epoch = conditions.epoch
            hide()
        }
        guard conditions.allowsLearning, !isSensitiveField else {
            hide()
            return false
        }
        return true
    }

    private mutating func hide() {
        held.clear()
        mayFollowHiddenText = true
    }

    /// Whether the whole of `word`, which is at the cursor, was typed here and seen.
    private func sawTyped(_ word: String) -> Bool {
        typedLetters > 0 && typedLetters >= word.count
    }

    /// The user's text this is holding. Empty once a session has ended.
    var heldText: [String] {
        let held = held.contents
        return [
            held.finished?.word, held.finished?.previous, held.finished?.beforePrevious, held.finished?.swipedAs,
            held.reopenedSwipe, held.replaced
        ].compactMap { $0 } + (held.finished?.refusedSwipes ?? []) + held.refusedSwipes
            + (held.touches.isEmpty ? [] : [String(held.touches.map(\.letter))])
    }

    // MARK: Keys

    mutating func letterTyped() {
        guard isListening() else { return }
        typedLetters += 1
    }

    /// Where the thumb landed for the letter just typed.
    mutating func touched(_ letter: Character, _ drift: YapThumbDrift) {
        guard isListening(), touches.count < typedLetters else { return }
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
        guard isListening(), typedLetters > 0 else { return }
        replaced = correction.flatMap { sawTyped($0.original) ? $0.original : nil }
        if correction?.source == .textReplacement {
            settle()
            refusedSwipes = []
            return
        }
        guard let token = YapKeyboardCorrectorEngine.trailingToken(in: text),
              sawTyped(correction?.original ?? token.text), !continuesHiddenWord(token),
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
        guard isListening() else { return }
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
        guard isListening() else { return }
        wordBroken()
        hold(
            word, after: text, startsAtFieldStart: startsAtFieldStart,
            isCapsLockActive: isCapsLockActive, traits: traits, swipedAs: word
        )
    }

    /// The swiped word was taken back, and this one of its other readings was picked instead.
    ///
    /// Where the swipe itself was not noted, neither is this: it says what the hidden word was.
    mutating func swipeRetyped(
        _ word: String, after text: String, startsAtFieldStart: Bool, isCapsLockActive: Bool, traits: YapTextFieldTraits
    ) {
        guard isListening() else { return }
        wordBroken()
        guard let reading = refusedSwipes.last else { return }
        hold(
            word, after: text, startsAtFieldStart: startsAtFieldStart,
            isCapsLockActive: isCapsLockActive, traits: traits, swipedAs: reading
        )
    }

    /// Another candidate took the swiped word's place.
    mutating func swipeReplaced(by word: String) {
        guard isListening(), finished?.swipedAs != nil else { return }
        finished?.word = word
    }

    /// The swiped word was taken back whole.
    mutating func swipeUndone() {
        guard isListening(), let swipe = finished?.swipedAs else { return }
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
        guard isListening() else { return }
        if word.first.map(YapTextClass.isEmoji) == true {
            emojiTyped(word, after: text + (typed ?? ""))
            return
        }
        let wasSeen = typed.map(sawTyped) ?? true
        wordBroken()
        replaced = wasSeen ? typed : nil
        // It says what the hidden word was.
        guard wasSeen || !mayFollowHiddenText else { return }
        hold(
            word, after: text, startsAtFieldStart: startsAtFieldStart,
            isCapsLockActive: isCapsLockActive, traits: traits
        )
    }

    /// A replacement was taken back and `original` is in the text again.
    ///
    /// - Parameter isOpen: The cursor is at the end of the word, with nothing after it.
    mutating func replacementUndone(original: String, isOpen: Bool, wasCorrection: Bool) {
        guard isListening() else { return }
        // Otherwise `original` was there already, or was typed while nothing was noted.
        let wasSeen = replaced == original
        replaced = nil
        if wasSeen, wasCorrection { noteRefusal(of: original) }
        wordBroken()
        if isOpen {
            finished = nil
            if wasSeen { typedLetters = original.count }
        } else if wasSeen, YapPersonalKeyboardModel.term(original) != nil {
            finished?.word = original
        } else {
            finished = nil
        }
    }

    /// The user kept their own spelling where a correction was about to replace it.
    mutating func correctionRefused(of original: String) {
        guard isListening(), sawTyped(original) else { return }
        noteRefusal(of: original)
    }

    private func noteRefusal(of original: String) {
        guard let model else { return }
        model.ifCurrent(epoch) {
            model.recordRefusedCorrection(of: original, isSensitiveField: isSensitiveField)
        }
    }

    /// - Parameter text: The text before the emoji.
    mutating func emojiTyped(_ emoji: String, after text: String) {
        guard isListening() else { return }
        let trimmed = String(text.suffix(64).reversed().drop(while: YapTextClass.isInlineSpace).reversed())
        if let model, let token = YapKeyboardCorrectorEngine.trailingToken(in: trimmed),
           YapKeyboardCorrectorEngine.isCorrectable(token), !continuesHiddenWord(token),
           finished?.word == token.text || sawTyped(token.text) {
            model.ifCurrent(epoch) {
                model.recordEmoji(emoji, after: token.text, isSensitiveField: isSensitiveField)
            }
        }
        wordBroken()
    }

    // MARK: Session

    /// The cursor is somewhere else. What was finished stands.
    mutating func placeLost() {
        // A session may begin before there is a model: nothing has been typed yet.
        guard model != nil else { return }
        if isListening() { settle() }
        held.clear()
    }

    /// Nothing can change the finished word any more: the model learns it.
    ///
    /// Call after `isListening`. An epoch that has ended since then is caught by `ifCurrent`.
    private mutating func settle() {
        guard let model, let word = finished else { return }
        finished = nil
        model.ifCurrent(epoch) {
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
    }

    /// Whether `token` may be the end of something longer that was begun while nothing was
    /// noted: "known" in "well-known". The letters alone do not show it.
    private func continuesHiddenWord(_ token: YapTypedToken) -> Bool {
        mayFollowHiddenText && token.prefix.last.map(\.isWhitespace) == false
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
        let last = finished
        settle()
        defer { refusedSwipes = [] }
        guard YapPersonalKeyboardModel.term(word) != nil else { return }

        let nearby = String(prefix.suffix(96))
        let before = Self.wordBefore(nearby)
        var previous = before?.text
        var beforePrevious = before.flatMap { Self.wordBefore($0.prefix) }?.text
        if mayFollowHiddenText {
            // The text cannot say which of its words were hidden. The last one held was not.
            let wasSeen = previous != nil && previous == last?.word
            previous = wasSeen ? previous : nil
            beforePrevious = wasSeen ? last?.previous : nil
        }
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
            previous: previous,
            beforePrevious: beforePrevious,
            keepsSpelling: isCapsLockActive || isCapitalGiven,
            touches: touches,
            swipedAs: swipedAs,
            refusedSwipes: refusedSwipes.filter { $0 != swipedAs && Self.couldBeOneSwipe($0, word, on: letterKeys) }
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
    static func couldBeOneSwipe(_ first: String, _ second: String, on keys: YapLetterKeyMap = .qwerty) -> Bool {
        guard let a = YapGlideLexicon.keyPath(of: first), let b = YapGlideLexicon.keyPath(of: second),
              let aStart = a.first, let bStart = b.first, let aEnd = a.last, let bEnd = b.last
        else { return false }
        func near(_ x: UInt8, _ y: UInt8) -> Bool {
            x == y || YapKeyboardEditDistance.areAdjacent(
                Character(UnicodeScalar(x + 97)), Character(UnicodeScalar(y + 97)), on: keys
            )
        }
        return near(aStart, bStart) && near(aEnd, bEnd)
    }
}
