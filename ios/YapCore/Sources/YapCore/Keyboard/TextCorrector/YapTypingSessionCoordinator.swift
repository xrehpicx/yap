import Foundation

/// What one keyboard action did, and what the keyboard should show afterwards.
public struct YapTypingResult: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case inserted
        case autocorrected
        case textReplacementExpanded
        case suggestionAccepted
        case curlyQuote
        case smartDash
        case doubleSpacePeriod
        case autoSpaceEaten
        case deleted(graphemes: Int)
        case undidReplacement
        case undidAutoPeriod
        case undidSmartDash
        /// A word was typed by sliding from letter to letter.
        case glideInserted
        /// A tapped alternate took the place of the word a glide typed.
        case glideReplaced
        /// Backspace took a whole swiped word back out, with the space that went in before it.
        case undidGlide
        /// A swipe left from Delete took out one more character or word.
        case sweepDeleted(graphemes: Int)
        /// Sliding back to the right put the last of it back.
        case sweepRestored(graphemes: Int)
        /// The Undo pill was tapped: everything a Delete swipe took out went back in.
        case sweepUndone
        /// A Backspace undo is waiting for the host to catch up. Nothing was deleted yet.
        case deferredBackspace
        case backspaceStopped
        case cursorMoved
        /// Provisional text is in the field, or is another one than it was.
        case inkStaged
        /// It is in for good, or was taken out again.
        case inkLanded
        case inkDiscarded
        case shiftChanged
        /// The shadow buffer and every record were cleared.
        case wiped
        /// The action did nothing: a disabled Return, an empty key, a stale suggestion.
        case ignored
    }

    public var events: [Event]
    public var shiftState: YapShiftState
    /// The next letter will be a capital. Draw the letter keys accordingly.
    public var isUppercaseActive: Bool
    /// The QuickType bar. `nil` in deferred mode: call `refreshQuickType()` when ready.
    public var quickType: YapQuickTypeBarState?
    /// A keyboard on the numbers or symbols layer should go back to letters now.
    public var returnsToLettersLayer: Bool
    public var isReturnEnabled: Bool
    /// When to call `handleBackspaceRepeat` next. `nil` when the repeat has stopped.
    public var nextBackspaceDelay: TimeInterval?
    public var backspaceStep: YapBackspaceStep?
    public var trackpadStep: YapTrackpadStep?
    public var reconcile: YapShadowReconcileOutcome?
    /// Call `handleHostCallback` again on the next run loop: the host is behind.
    public var needsReconcileRetry: Bool
    /// A bar the typing engine decided by itself, to show at once and whatever the mode: the
    /// other words a swipe that was just taken back could have been, or the Undo pill after a
    /// Delete swipe. `nil` when there is neither. It stands until the next edit or cursor move.
    public var pinnedQuickType: YapQuickTypeBarState? = nil

    public func contains(_ event: Event) -> Bool {
        events.contains(event)
    }

    func retrying(_ isNeeded: Bool) -> YapTypingResult {
        var result = self
        result.needsReconcileRetry = result.needsReconcileRetry || isNeeded
        return result
    }
}

/// One typing session in one text field.
///
/// This is the only type the keyboard surface needs to call. It puts the shadow buffer, the
/// Shift machine, smart punctuation, the corrector, Backspace and the trackpad behind one
/// call per key, and applies every edit to the bridge itself. It owns no timers, views or
/// haptics: every call that depends on time takes `now`, a monotonic clock in seconds.
///
/// Call it on the main thread, in touch-down order.
public final class YapTypingSessionCoordinator {
    public enum QuickTypeMode: Sendable {
        /// Every result carries a freshly computed bar.
        case inline
        /// Results carry no bar. Call `refreshQuickType()` from a debounced task.
        case deferred
    }

    public let bridge: any YapTextInputBridge
    public private(set) var traits: YapTextFieldTraits
    public private(set) var policy: YapKeyboardPrivacyPolicy
    public private(set) var shadowEngine = YapTextShadowEngine()
    public private(set) var shift = YapShiftEngine()
    public private(set) var punctuation = YapSmartPunctuationEngine()
    public private(set) var corrector: YapKeyboardCorrectorEngine
    public private(set) var backspace = YapBackspaceEngine()
    public private(set) var trackpad = YapTrackpadEngine()
    /// The bar as last computed.
    public private(set) var quickType = YapQuickTypeBarState.empty

    public var quickTypeMode = QuickTypeMode.inline
    /// The user's "." shortcut setting. The field's own policy still applies.
    public var isDoubleSpacePeriodEnabled = true

    /// What has been learned from this user, and where what they type is learned. `nil`, as
    /// it starts, learns nothing. Its own `isPrivacyLocked` and `isLearningEnabled` decide
    /// whether anything is learned or suggested.
    public var personalModel: YapPersonalKeyboardModel? {
        didSet {
            learner.model = personalModel
            corrector.personalModel = personalModel
            if let personalModel { sentenceEngine?.personalModel = personalModel }
        }
    }
    /// What finishes sentences, and where the ones typed here are learned. `nil`, as it
    /// starts, offers and learns none. Its own `isPrivacyLocked` and `isLearningEnabled`
    /// decide what it may know, and nothing is learned where `personalModel` may not learn.
    public var sentenceEngine: YapSentencePredictionEngine? {
        didSet {
            typedRun.forget()
            if let personalModel { sentenceEngine?.personalModel = personalModel }
        }
    }
    /// Where the text being typed is going, if the keyboard can tell places apart: a sentence
    /// is offered a little sooner where it was written before.
    public var sentenceContextKey: String?
    /// The field holds an email address, a web address or a name of an account although its
    /// traits do not say so: nothing typed in it is learned. Set it before the call that
    /// starts the field.
    public var isSensitiveContent = false {
        didSet {
            syncLearner()
            if isSensitiveContent {
                typedRun.forget()
                faultLines.forget()
            }
        }
    }
    /// The conveniences that are on. None, unless the keyboard asks for them.
    public var superpowers: YapTextSuperpowers = [] {
        didSet {
            corrector.offersInlineMath = superpowers.contains(.inlineMath)
            corrector.emojiPredictor = superpowers.contains(.predictsEmoji) ? YapEmojiPredictionEngine() : nil
        }
    }
    /// Where the letters are on the deck: `YapKeyboardAlphaLayout.letterKeys`, or
    /// `YapLetterKeyMap(snapshot:)` for the deck as it is laid out.
    public var letterKeys = YapLetterKeyMap.qwerty {
        didSet {
            corrector.letterKeys = letterKeys
            learner.letterKeys = letterKeys
        }
    }
    /// The words Silent & Fast Typing knows to be short for something: not put right one by one.
    public var tokenGuard: (any YapSilentTokenGuard)? {
        didSet { corrector.tokenGuard = tokenGuard }
    }
    /// What `.expandsTriggers` expands: Yap's dates, the user's own triggers and iOS's.
    public var triggerExpander = YapTriggerExpander()
    /// The date `/today` and the others are worked out from.
    public var currentDate: () -> Date = { Date() }
    private var learner = YapTypingLearner()
    /// How much of the text before the cursor was typed here, for a sentence to be learned.
    private var typedRun = YapTypedRun()

    /// Punctuation that finishes the word before it, as Space does.
    public static let correctionTriggers: Set<Character> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}", "\"", "”"
    ]

    /// What ends a sentence when it is typed, besides Return.
    private static let sentenceEnders: Set<Character> = [".", "!", "?", "…"]

    /// A Backspace that found an undo the host did not show yet, and the cursor position it
    /// was pressed at. It deletes nothing anywhere else.
    private struct DeferredBackspace {
        var attempts: Int
        var documentID: String?
        var cursorToken: UInt64
    }

    private var deferredBackspace: DeferredBackspace?

    /// Words in the field that may still change: a dictation as it is heard, or a rewrite that
    /// is only a suggestion.
    public private(set) var ink = YapLiveInkEngine()
    /// The user typed, or moved the cursor, while there was ink. The words stayed in the field
    /// as they were, and are ordinary text from here on. Handed those words.
    public var onInkLeft: ((String) -> Void)?
    /// The cursor went to another field while there was ink. The words are in the last one, and
    /// nothing more may be done about them from here.
    public var onInkLeftBehind: (() -> Void)?

    private var quickTypeGeneration: UInt64 = 0

    // MARK: Host reads

    /// What the host has been asked during the action in hand, so that nothing is asked
    /// twice. In a keyboard extension every one of these is a call out to the app in
    /// front, made on the main thread between the tap and the character.
    ///
    /// The text, `hasText` and the selection are forgotten whenever the keyboard changes
    /// the text itself: the host may answer differently afterwards.
    private struct ProxySnapshot {
        var before: String??
        var after: String??
        var hasText: Bool?
        var documentID: String??
        var selectedText: String??
    }

    private var reads = ProxySnapshot()
    /// The text before the cursor as the action in hand last worked it out. Kept so the
    /// capital, Return and the next bar are all decided from one look; dropped whenever
    /// the text, the cursor or the shadow changes.
    private var settled: YapEffectiveContext?

    /// The text before the cursor as an edit of the keyboard's own left it, worked out
    /// from what was known just before the edit instead of asked of a host that has had
    /// no time to show it. It stands for the rest of the turn (the capital after it, the
    /// bar's next request, the hitbox model's previous character) and is dropped by the
    /// next action, the next edit, a cursor move or the host's own callback.
    private struct ProjectedContext {
        var generation: UInt64
        var context: YapEffectiveContext
    }

    private var projectedContext: ProjectedContext?
    /// How much projected text is kept: more than the corrector ever reads.
    private static let projectedContextLimit = 192

    /// What the keyboard knows of a selection without asking: what the host said the last
    /// time it was looked at, and that an edit of the keyboard's own leaves none.
    private enum SelectionKnowledge {
        case unknown
        case none
        case some
    }

    private var selection = SelectionKnowledge.unknown
    /// The selected text last reported by the host (up to `selectionEditLimit`), cleared on
    /// own edits, restricted/secure fields, session end, or Privacy Lock.
    private var lastKnownSelection: String?
    /// The host showed what the shadow holds the last time it was looked at, or an earlier
    /// state of the keyboard's own edits that it was still catching up from. Every action
    /// but a letter in running text looks again; the letters between two looks are typed
    /// on this, for no longer than `laggingHostGrace` without a look.
    private var hostAgreedAtLastLook = false
    /// The action in hand decides from the shadow alone: a letter typed while the host is
    /// known to agree with it. Ends with the next action that is not one.
    private var trustsShadow = false

    private func hostBefore() -> String? {
        if let known = reads.before { return known }
        let value = bridge.documentContextBeforeInput
        reads.before = .some(value)
        return value
    }

    private func hostAfter() -> String? {
        if let known = reads.after { return known }
        let value = bridge.documentContextAfterInput
        reads.after = .some(value)
        return value
    }

    private func hostHasText() -> Bool {
        if let known = reads.hasText { return known }
        let value = bridge.hasText
        reads.hasText = value
        return value
    }

    /// Whether the field has text, without asking where the answer is already in hand:
    /// text before the cursor is text. The shadow engine reads `hasText` only where the
    /// host shows nothing before the cursor.
    private func hostHasText(given before: String?) -> Bool {
        if let before, !before.isEmpty { return true }
        return hostHasText()
    }

    /// The text after the cursor, asked for only where it can matter: the host shows
    /// nothing before the cursor in a field that has text, and only what follows tells
    /// the very start of the field from a host that shows nothing at all.
    private func hostAfter(given before: String?, hasText: Bool) -> String? {
        guard (before ?? "").isEmpty, hasText else { return nil }
        return hostAfter()
    }

    private func hostDocumentID() -> String? {
        if let known = reads.documentID { return known }
        let value = bridge.documentIdentifier
        reads.documentID = .some(value)
        return value
    }

    private func hostSelectedText() -> String? {
        if let known = reads.selectedText { return known }
        let value = bridge.selectedText
        reads.selectedText = .some(value)
        return value
    }

    /// A new action: nothing read for the last one still holds, and the host is asked again.
    private func beginAction() {
        reads = ProxySnapshot()
        settled = nil
        projectedContext = nil
        trustsShadow = false
    }

    /// An action that changes no text: a key let go, Shift. What the keyboard's own last
    /// edit left still stands (the shadow where it is trusted, or what was worked out
    /// from the edit), so the capital and Return are decided from that and the host is
    /// not asked again. Once the host has called back, or after an action that edited
    /// nothing, there is no such thing in hand and the host is asked afresh.
    private func beginPassiveAction() {
        reads = ProxySnapshot()
        settled = nil
    }

    /// Something between two actions wants to know how the text stands: the bar's next
    /// request, the hitbox model. It gets what the last action worked out, and the host is
    /// only asked when that is gone.
    private func beginRead() {
        if settled == nil { reads = ProxySnapshot() }
    }

    /// The keyboard changed the text: what the host said of it before no longer holds.
    /// The document is still the same one.
    private func forgetTextReads() {
        settled = nil
        reads.before = nil
        reads.after = nil
        reads.hasText = nil
        reads.selectedText = nil
    }

    /// Text is selected. An insert replaces it and a delete removes it, so nothing may
    /// delete "the characters before the cursor" on the strength of the shadow buffer.
    ///
    /// Asked only where something before the cursor could be deleted: a key that only
    /// inserts replaces a selection whether the keyboard knows of it or not. What the
    /// host answers is kept as what is known of the selection.
    private var hasSelection: Bool {
        let raw = hostSelectedText()
        noteSelection(raw)
        return selection == .some
    }

    private func noteSelection(_ raw: String?) {
        let isNonEmpty = !(raw ?? "").isEmpty
        selection = isNonEmpty ? .some : .none
        let kept: String?
        if isNonEmpty, !isPrivacyLocked, !policy.isRestricted, shadowEngine.isEnabled,
           let raw, raw.count <= Self.selectionEditLimit {
            kept = raw
        } else {
            kept = nil
        }
        if lastKnownSelection != kept {
            lastKnownSelection = kept
            editGeneration &+= 1
        }
    }

    // MARK: Glide and sweep records

    /// The word a glide just typed, for Backspace to take out whole and for one of its
    /// alternates to take the place of. Gone with the next edit or cursor move.
    private struct GlideRecord {
        /// The space that went in before the word, or nothing.
        var prefix: String
        /// The word as it stands in the text.
        var word: String
        /// It and the others the swipe could have been, best first, each in the case it would
        /// be typed in. The bar offers the others once Backspace has taken this one out.
        var candidates: [String]
        var documentID: String?
        var cursorToken: UInt64
        /// The edit generation it was made in: any edit after it retires it.
        var generation: UInt64

        var inserted: String { prefix + word }
    }

    private var glide: GlideRecord?

    /// The swipe Backspace just took back, for the bar to offer the other words it could have
    /// been. Gone with the next edit or cursor move.
    private struct UndoneGlide {
        /// The space that went in before the word, and goes in before whichever is picked.
        var prefix: String
        var candidates: [String]
        var documentID: String?
        var cursorToken: UInt64
        var generation: UInt64
    }

    private var undoneGlide: UndoneGlide?

    /// The sentence that was just picked, while Backspace would take it back out.
    private struct PickedSentence {
        var text: String
        /// The text it was offered after.
        var context: String
        /// With the space before it and the one after.
        var insertedCount: Int
        var generation: UInt64
    }

    private var pickedSentence: PickedSentence?

    /// How much an edit of Silent & Fast Typing put in, while Backspace would take it back out.
    private struct SilentInsertion {
        var count: Int
        var generation: UInt64
    }

    private var silentInsertion: SilentInsertion?

    /// A swipe left from Delete, while the finger is still down.
    private struct Sweep {
        /// All that is out, with what the key deleted as it went down.
        var taken: YapDeleteScrubText
        /// The swipe itself has changed the text.
        var hasSwept = false
        /// A step is a place under the finger, and not travel. Steps with nothing known to
        /// delete are then walked back first, so that the words come back where they left from.
        var countsEmptySteps: Bool
        var emptySteps = 0
        var documentID: String?
        var cursorToken: UInt64
    }

    private var sweep: Sweep?

    /// What the last Delete swipe took out, for the Undo pill.
    private struct SweepUndo {
        var text: String
        var documentID: String?
        var cursorToken: UInt64
        var generation: UInt64
    }

    private var sweepUndo: SweepUndo?

    /// What the Delete key has taken out since it came down, one character and then
    /// whatever its repeat took, while every part of it is known and nothing else has
    /// happened. A swipe left that follows gives it back with the rest.
    private struct TouchDeleted {
        var text: String
        var generation: UInt64
    }

    private var touchDeleted: TouchDeleted?

    /// The text `handleSelectionEdit(.cycleCase)` just put in. The selection is gone by
    /// then, so the next step of the cycle works on this instead.
    private struct CaseCycle {
        var text: String
        var generation: UInt64
    }

    private var caseCycle: CaseCycle?

    /// The doubtful words typed here, for the Lens to mark. Empty unless `tracksFaultLines`.
    public private(set) var faultLines = YapFaultLineLedger()
    /// Doubtful words are remembered while the field is open. Off, none are, and those that
    /// were are forgotten.
    public var tracksFaultLines = false {
        didSet { if !tracksFaultLines { faultLines.forget() } }
    }
    private var notesFaultLines: Bool {
        tracksFaultLines && policy.allowsShadowBuffer && !isSensitiveContent
    }
    /// What closes each pair the keyboard opened, the innermost last. Typing one that is
    /// already there steps over it.
    private var pairClosers: [Character] = []
    /// What the plain delete of the action in hand removed, as far as the shadow knew it.
    /// Never kept past the action: `finish` lets it go.
    private var lastRemoved: String?

    /// Lets go of every piece of the user's text that is kept to be given back: the word
    /// a glide typed and its alternates, a sentence picked from the bar, what a Delete swipe
    /// has taken and its Undo pill, and what the Delete key took out as it came down.
    ///
    /// Every way a session ends comes through here (another document, a field that
    /// became secure or restricted, the keyboard going away, short memory), so nothing
    /// typed or deleted in one field can be offered, or sit in memory, in the next.
    private func forgetRememberedText() {
        glide = nil
        undoneGlide = nil
        pickedSentence = nil
        silentInsertion = nil
        typedRun.forget()
        faultLines.forget()
        sweep = nil
        sweepUndo = nil
        touchDeleted = nil
        lastRemoved = nil
        caseCycle = nil
        lastKnownSelection = nil
        pairClosers = []
        // Not text to give back, but text all the same: neither outlives the session.
        settled = nil
        projectedContext = nil
    }

    /// The user's text this is holding to give back, piece by piece. For the tests, which
    /// ask that it is empty once a session has ended. What the shadow buffer holds is not
    /// counted: `shadowEngine` answers for that.
    var rememberedText: [String] {
        var held: [String] = []
        if let glide { held += [glide.inserted] + glide.candidates }
        if let undoneGlide { held += undoneGlide.candidates }
        if let pickedSentence { held += [pickedSentence.text, pickedSentence.context] }
        if let sweep { held.append(sweep.taken.text) }
        if let sweepUndo { held.append(sweepUndo.text) }
        if let touchDeleted { held.append(touchDeleted.text) }
        if let lastKnownSelection { held.append(lastKnownSelection) }
        if let lastRemoved { held.append(lastRemoved) }
        if let caseCycle { held.append(caseCycle.text) }
        held += [trackpadBefore, trackpadAfter].compactMap { $0 }
        held += learner.heldText
        held += faultLines.heldText
        held += [ink.text, ink.original].compactMap { $0 }
        return held.filter { !$0.isEmpty }
    }
    private var reconcilesSinceLocalEdit = 0
    private var trackpadBefore: String?
    /// `trackpadBefore` is only the end of the text before the cursor: the host showed a
    /// window, and what lies before it has not been seen. Its start is not the field's start.
    private var trackpadBeforeIsWindow = false
    private var trackpadAfter: String?

    public init(
        bridge: any YapTextInputBridge,
        spellChecker: any YapSpellChecking,
        traits: YapTextFieldTraits = YapTextFieldTraits(),
        language: String = "en_US",
        lexicon: [YapSupplementaryLexiconEntry] = [],
        learnedCorrections: [YapLearnedCorrection] = [],
        now: TimeInterval = 0
    ) {
        self.bridge = bridge
        self.traits = traits
        self.policy = traits.policy
        self.corrector = YapKeyboardCorrectorEngine(
            spellChecker: spellChecker,
            language: language,
            lexicon: lexicon,
            learnedCorrections: learnedCorrections
        )
        beginSession(now: now, resetCorrector: true)
        refresh()
    }

    // MARK: - State the surface reads

    public var shiftState: YapShiftState { shift.state }
    public var isUppercaseActive: Bool { shift.isUppercaseActive }

    /// When Privacy Lock is on, selected text is never retained or forwarded to suggestions.
    public var isPrivacyLocked = false {
        didSet {
            guard isPrivacyLocked != oldValue else { return }
            if isPrivacyLocked, lastKnownSelection != nil {
                lastKnownSelection = nil
                editGeneration &+= 1
            }
        }
    }

    /// The selected text last reported by the host, or `nil` in restricted/secure fields or under Privacy Lock.
    public var selectedText: String? {
        guard !isPrivacyLocked, !policy.isRestricted, shadowEngine.isEnabled else { return nil }
        return lastKnownSelection
    }

    /// Return is disabled only when the field asked for that and neither the host nor the
    /// shadow buffer knows of any text.
    public var isReturnEnabled: Bool {
        reads.hasText = nil
        return returnEnabled()
    }

    /// The host is only asked where its answer can matter: a field that switches Return
    /// off while it is empty, with nothing in the shadow either.
    private func returnEnabled() -> Bool {
        let shadowHasText = !shadowEngine.shadow.tail.isEmpty
        guard traits.enablesReturnKeyAutomatically, !shadowHasText else { return true }
        return traits.isReturnEnabled(hostHasText: hostHasText(), shadowHasText: shadowHasText)
    }

    /// The text before the cursor that decisions are made from, as the host reports it
    /// right now. Always asks the host.
    public var effectiveContext: YapEffectiveContext {
        reads = ProxySnapshot()
        return hostContext()
    }

    /// The text before the cursor as the last action left it: what the capital after it,
    /// Return and the bar were decided from. Asks the host nothing after a key that typed.
    public var typingContext: YapEffectiveContext {
        beginRead()
        return context()
    }

    /// The character before the cursor as the keyboard already has it, without ever
    /// asking the host: what the last action worked out, what its edit left, or the end
    /// of the shadow. For the hitbox model, which is asked at every touch-down. `nil` in a
    /// secure or restricted field, where nothing is kept, and where nothing is known.
    public var lastKnownCharacterBeforeCursor: Character? {
        guard shadowEngine.isEnabled else { return nil }
        if let settled { return settled.text.last }
        if let projected = currentProjection() { return projected.text.last }
        return shadowEngine.shadow.tail.last
    }

    /// The trailing word prefix before the cursor from the coordinator's local state, without
    /// querying the host. Empty at word boundaries, in secure/restricted fields, or when
    /// Privacy Lock is active.
    public var lastKnownWordPrefixBeforeCursor: String {
        guard !isPrivacyLocked, shadowEngine.isEnabled else { return "" }
        let text: String
        if let settled {
            text = settled.text
        } else if let projected = currentProjection() {
            text = projected.text
        } else {
            text = shadowEngine.shadow.tail
        }
        guard let token = YapKeyboardCorrectorEngine.trailingToken(in: text) else { return "" }
        return token.text
    }

    /// The field as the app showed it to the last action, for telling when a message was sent.
    /// Straight after `handleHostCallback` nearly all of it is in hand already.
    public var hostLook: YapHostLook {
        let before = hostBefore()
        let hasText = hostHasText(given: before)
        let selected: YapHostLook.Selection
        switch selection {
        case .unknown: selected = .unknown
        case .none: selected = .none
        case .some: selected = .some
        }
        return YapHostLook(
            before: before ?? "", hasTextAfter: hostAfter(given: before, hasText: hasText)?.isEmpty == false,
            hasText: hasText, selection: selected, documentID: hostDocumentID()
        )
    }

    /// Recomputes the QuickType bar. In deferred mode, call this off the touch path.
    @discardableResult
    public func refreshQuickType() -> YapQuickTypeBarState {
        beginRead()
        quickType = computeQuickType()
        return quickType
    }

    /// Counts every change to the text, the cursor or the field. A bar computed for an older
    /// generation is out of date.
    public private(set) var editGeneration: UInt64 = 0

    /// What the corrector needs to compute the bar for the text as it is now. Take it with
    /// `corrector` and `editGeneration` on the main thread, compute
    /// `corrector.barState(in:)` on a serial queue, and hand the result to
    /// `publishQuickType(_:forGeneration:)`. `nil` where predictions are not allowed.
    public var quickTypeRequest: YapCorrectorContext? {
        guard policy.allowsPredictions, shadowEngine.isEnabled else { return nil }
        beginRead()
        return correctorContext(barContext())
    }

    /// The last word before the cursor, when the cursor follows it directly or after
    /// spaces: what a swipe's candidates may be weighed against. `nil` where nothing is
    /// predicted.
    public var previousWordHint: String? {
        guard policy.allowsNextWordPrediction, shadowEngine.isEnabled else { return nil }
        beginRead()
        let text = context().text
        let trimmed = String(text.reversed().drop(while: YapTextClass.isInlineSpace).reversed())
        return YapKeyboardCorrectorEngine.trailingToken(in: trimmed)?.text
    }

    /// The bar the typing engine pins by itself: the other words a swipe that was just taken
    /// back could have been, or the Undo pill after a Delete swipe. `nil` when there is
    /// neither. A word that was just swiped pins nothing: the bar goes on to the next one.
    public var pinnedQuickType: YapQuickTypeBarState? {
        pinnedBar()
    }

    /// Stores a bar computed elsewhere, unless the text, the cursor or the field has changed
    /// since. Returns whether it was stored.
    ///
    /// The field's policy is checked again here, whatever the generation says: a bar computed
    /// for a prose field is never shown in a web address, email, secure or restricted field.
    @discardableResult
    public func publishQuickType(_ state: YapQuickTypeBarState, forGeneration generation: UInt64) -> Bool {
        guard policy.allowsPredictions, shadowEngine.isEnabled else {
            quickType = pinnedBar() ?? .suppressed
            return false
        }
        guard generation == editGeneration else { return false }
        quickType = merged(state)
        return true
    }

    // MARK: - Lexicon

    /// Not taken in a secure or restricted field, where `dropLexicons` has let go of the last.
    public func updateSupplementaryLexicon(_ entries: [YapSupplementaryLexiconEntry]) {
        guard !policy.isRestricted || entries.isEmpty else { return }
        corrector.updateSupplementaryLexicon(entries)
    }

    /// The same goes for these.
    public func updateLearnedCorrections(_ corrections: [YapLearnedCorrection]) {
        guard !policy.isRestricted || corrections.isEmpty else { return }
        corrector.updateLearnedCorrections(corrections)
    }

    /// The names of the user's contacts and what Yap has learned are let go of: the field is a
    /// restricted one, or Privacy Lock went on. Whoever handed them over does so again after.
    public func dropLexicons() {
        guard corrector.holdsLexicons else { return }
        corrector.updateSupplementaryLexicon([])
        corrector.updateLearnedCorrections([])
    }

    /// Names and terms that belong to this field, the likeliest first: the people in a meeting,
    /// while notes on it are taken.
    public func updateFieldTerms(_ terms: [String]) {
        corrector.updateFieldTerms(terms)
    }

    // MARK: - Characters

    /// A character key was committed. Pass the key's base character: Shift, curly quotes,
    /// smart dashes and space-eating are applied here.
    ///
    /// - Parameter isShiftChord: The key was reached by sliding off Shift.
    @discardableResult
    public func handleCharacter(_ input: String, now: TimeInterval, isShiftChord: Bool = false) -> YapTypingResult {
        if notesFaultLines, let letter = input.first, letter.isLetter { faultLines.letterTyped(at: now) }
        if ink.isLive {
            beginAction()
            leaveInk(beforeTyping: input.first, now: now)
        }
        if let result = typeLetterFromShadow(input, now: now, isShiftChord: isShiftChord) {
            return result
        }
        prepare(now: now)
        guard !input.isEmpty else { return finish([.ignored]) }
        backspace.end()

        var text = input
        if input.count == 1, let only = input.first, only.isLetter,
           isShiftChord || shift.isUppercaseActive {
            text = input.uppercased()
        }

        guard text.count == 1, let character = text.first, shadowEngine.isEnabled else {
            // A restricted field, or a key that types several characters (".com"): as typed.
            insert(text, now: now)
            shadowEngine.invalidateTransientRecords()
            punctuation.noteUnrelatedAction()
            learner.wordBroken()
            shift.consumeForInsertedCharacter(
                isLetter: text.contains(where: \.isLetter), isChord: isShiftChord
            )
            return finish(
                [.inserted],
                returnsToLettersLayer: YapSmartPunctuationEngine.returnsToLettersLayer(after: text)
            )
        }

        var events: [YapTypingResult.Event] = [.inserted]
        var current = context()
        var applied: YapCorrectionDecision?
        let isTrigger = Self.correctionTriggers.contains(character)
        // Typing over a selection replaces it. Nothing before it is touched. The host is
        // only asked whether there is one where this key could delete something before
        // the cursor (a correction, an eaten space, a dash): a key that only inserts does
        // the same either way, and is spared the read.
        var knownSelection: Bool?
        func replacesSelection() -> Bool {
            if let knownSelection { return knownSelection }
            let value = hasSelection
            knownSelection = value
            return value
        }

        if let result = typeWithSuperpowers(character, in: current, replacesSelection: replacesSelection, now: now) {
            return result
        }

        // A sentence mark finishes the word before it, exactly as Space does.
        if isTrigger, currentGlide() == nil, !replacesSelection(),
           let decision = verifiedCorrection(in: current) {
            replace(deleting: decision.original.count, inserting: decision.replacement, now: now)
            applied = decision
            events.append(decision.source == .textReplacement ? .textReplacementExpanded : .autocorrected)
            // What the replacement left, from the shadow or the projection: not the host.
            current = context()
        }

        let autoSpace = shadowEngine.autoSpace
        let canEatAutoSpace = autoSpace.active
            && shadowEngine.isCurrent(documentID: autoSpace.documentID, cursorToken: autoSpace.cursorToken)
            && YapSmartPunctuationEngine.eatsAutoSpace(character, typedByHand: autoSpace.typedByHand)
            && !replacesSelection()
            && verify(autoSpace.expectedTail).allowsDestructiveEdit
        let canReplaceHyphen = character == "-" && current.text.last == "-"
            && !replacesSelection()
            && verify("-").allowsDestructiveEdit
        let edit = punctuation.edit(
            forCharacter: character,
            contextBefore: current.text,
            canEatAutoSpace: canEatAutoSpace,
            canReplacePreviousHyphen: canReplaceHyphen,
            traits: traits,
            policy: policy
        )
        // A letter or digit typed straight after a swiped word starts the next word: the
        // space between them goes in with it, as it would before another swipe.
        let startsWordAfterGlide = edit.deleteBefore == 0
            && (character.isLetter || character.isNumber)
            && currentGlide().map { current.text.hasSuffix($0.word) } == true
            && !replacesSelection()
        let typedBefore = typedRun.count
        if edit.deleteBefore > 0 {
            replace(deleting: edit.deleteBefore, inserting: edit.insert, now: now)
        } else {
            insert((startsWordAfterGlide ? " " : "") + edit.insert, now: now)
        }
        if character.isNewline || Self.sentenceEnders.contains(character) {
            learnSentence(endingIn: current, with: character, typed: typedBefore)
        }

        shadowEngine.invalidateTransientRecords()
        if edit.ateAutoSpace { events.append(.autoSpaceEaten) }
        switch edit.transform {
        case .none:
            break
        case .curlyQuote:
            events.append(.curlyQuote)
        case .smartDash:
            events.append(.smartDash)
            shadowEngine.smartDashUndo = SmartDashUndo(
                expectedTail: edit.insert,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
        }
        if let applied {
            shadowEngine.lastAutoReplacement = LastAutoReplacement(
                original: applied.original,
                replacement: applied.replacement,
                triggerSuffix: edit.insert,
                kind: applied.replacementKind,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
        }

        if character.isLetter || YapTextClass.isApostrophe(character) {
            if startsWordAfterGlide { learner.wordBroken() }
            learner.letterTyped()
        } else if YapTextClass.isEmoji(character) {
            noteWordFinished(in: current, correction: applied)
            learner.emojiTyped(text, after: current.text)
        } else if isTrigger || character.isWhitespace {
            noteWordFinished(in: current, correction: applied)
        } else {
            learner.wordBroken()
        }

        if isTrigger || character.isWhitespace {
            shift.handleSeparator()
        }
        shift.consumeForInsertedCharacter(isLetter: character.isLetter, isChord: isShiftChord)
        return finish(events, returnsToLettersLayer: edit.returnsToLettersLayer)
    }

    /// The fast path for a letter in running text: the character goes to the host first,
    /// and nothing is asked of the host before it or after it.
    ///
    /// Taken only while the host was seen to agree with the shadow at the last look, no
    /// text was selected then, and no Backspace is waiting on the host. A letter deletes
    /// nothing, corrects nothing and eats no space, so none of what the slow path asks the
    /// host for can change what it does: only when it appears. The capital it gets, the
    /// Return key and the next bar are all worked out from the shadow, which the host's own
    /// callback checks a moment later, off the touch path.
    ///
    /// Every so many letters the slow path is taken anyway, so a host that never calls
    /// back is still looked at.
    private func typeLetterFromShadow(_ input: String, now: TimeInterval, isShiftChord: Bool) -> YapTypingResult? {
        guard input.count == 1, let base = input.first, base.isLetter,
              shadowEngine.isEnabled, shadowEngine.hasBasis, hostAgreedAtLastLook,
              selection == .none, deferredBackspace == nil, sweep == nil,
              currentGlide() == nil, hostIsKeepingUp(now: now)
        else { return nil }

        let text = isShiftChord || shift.isUppercaseActive ? input.uppercased() : input
        // "ß" has no single capital: the slow path types it as it always did.
        guard text.count == 1 else { return nil }

        reads = ProxySnapshot()
        bridge.insertText(text)

        // Everything from here on is bookkeeping, done after the character is on its way.
        settled = nil
        projectedContext = nil
        trustsShadow = true
        backspace.end()
        shadowEngine.recordInsert(text, now: now)
        noteTyped(text)
        noteLocalEdit()
        learner.letterTyped()
        punctuation.noteLetter()
        shadowEngine.invalidateTransientRecords()
        shift.consumeForInsertedCharacter(isLetter: true, isChord: isShiftChord)
        return finish([.inserted])
    }

    /// Whether the host has shown every edit but the newest few. A host that has gone
    /// `laggingHostGrace` without showing one is looked at again before anything more is
    /// typed on the shadow's word alone.
    private func hostIsKeepingUp(now: TimeInterval) -> Bool {
        let pending = shadowEngine.shadow.pendingOperations
        guard let oldest = pending.first else { return true }
        return pending.count < YapTextShadow.maxPendingOperations - 2
            && now - oldest.timestamp < YapTextShadowEngine.laggingHostGrace
    }

    /// Space was typed by hand. Finishes the word, or turns two spaces into a full stop.
    @discardableResult
    public func handleSpace(now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()

        guard shadowEngine.isEnabled else {
            insert(" ", now: now)
            shift.handleSeparator()
            return finish([.inserted], returnsToLettersLayer: true)
        }

        let current = context()
        var events: [YapTypingResult.Event]
        let replacesSelection = hasSelection
        var firstSpaceVerified = false
        if !replacesSelection, let first = punctuation.firstManualSpace {
            firstSpaceVerified = shadowEngine.isCurrent(documentID: first.documentID, cursorToken: first.cursorToken)
                && verify(first.expectedTail).allowsDestructiveEdit
        }
        let spaceEdit = isDoubleSpacePeriodEnabled
            ? punctuation.edit(
                forManualSpaceAt: now,
                contextBefore: current.text,
                firstSpaceVerified: firstSpaceVerified,
                traits: traits,
                policy: policy
            )
            : .space

        switch spaceEdit {
        case .period(let deleteBefore, let inserted):
            let typedBefore = typedRun.count
            replace(deleting: deleteBefore, inserting: inserted, now: now)
            shadowEngine.invalidateTransientRecords()
            shadowEngine.autoPeriodUndo = AutoPeriodUndo(
                expectedTail: inserted,
                deleteCount: inserted.count,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
            punctuation.noteUnrelatedAction()
            learnSentence(endingIn: current, with: ".", typed: typedBefore)
            events = [.doubleSpacePeriod]

        case .space:
            // A word that was swiped was chosen from the dictionary: it is not second-guessed.
            if !replacesSelection, currentGlide() == nil, let decision = verifiedCorrection(in: current) {
                replace(deleting: decision.original.count, inserting: decision.replacement + " ", now: now)
                noteWordFinished(in: current, applying: decision)
                shadowEngine.invalidateTransientRecords()
                shadowEngine.lastAutoReplacement = LastAutoReplacement(
                    original: decision.original,
                    replacement: decision.replacement,
                    triggerSuffix: " ",
                    kind: decision.replacementKind,
                    documentID: shadowEngine.shadow.documentID,
                    cursorToken: shadowEngine.shadow.cursorToken,
                    timestamp: now
                )
                // The space went in with the replacement, so the next punctuation mark takes
                // it away again. It was still typed by hand: a second Space makes a full stop.
                markAutoSpace(after: decision.replacement, typedByHand: true)
                noteManualSpace(after: decision.replacement, now: now)
                events = [.inserted, decision.source == .textReplacement ? .textReplacementExpanded : .autocorrected]
            } else {
                insert(" ", now: now)
                noteWordFinished(in: current, correction: nil)
                shadowEngine.invalidateTransientRecords()
                noteManualSpace(after: current.text, now: now)
                events = [.inserted]
            }
        }

        shift.handleSeparator()
        return finish(events, returnsToLettersLayer: true)
    }

    /// Return was pressed. Does nothing while Return is disabled.
    @discardableResult
    public func handleReturn(now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        guard isReturnEnabled else { return finish([.ignored]) }
        backspace.end()

        var events: [YapTypingResult.Event] = [.inserted]
        var applied: YapCorrectionDecision?
        // The text as `prepare` just saw it. What Return leaves is worked out from it.
        let current: YapEffectiveContext? = shadowEngine.isEnabled ? context() : nil
        if let current, !hasSelection, currentGlide() == nil,
           let decision = verifiedCorrection(in: current) {
            replace(deleting: decision.original.count, inserting: decision.replacement + "\n", now: now)
            noteWordFinished(in: current, applying: decision)
            var corrected = current
            corrected.text = current.text.dropLast(decision.original.count) + decision.replacement
            learnSentence(endingIn: corrected, with: "\n", typed: typedRun.count - 1)
            applied = decision
            events.append(decision.source == .textReplacement ? .textReplacementExpanded : .autocorrected)
        } else {
            insert("\n", now: now)
            if let current {
                noteWordFinished(in: current, correction: nil)
                learnSentence(endingIn: current, with: "\n", typed: typedRun.count - 1)
            }
        }
        shadowEngine.invalidateTransientRecords()
        if let applied {
            shadowEngine.lastAutoReplacement = LastAutoReplacement(
                original: applied.original,
                replacement: applied.replacement,
                triggerSuffix: "\n",
                kind: applied.replacementKind,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
        }
        punctuation.noteUnrelatedAction()
        shift.handleSeparator()
        return finish(events, returnsToLettersLayer: true)
    }

    // MARK: - Backspace

    /// Backspace came down. An automatic replacement, full stop or dash made by the last
    /// action is taken back first; otherwise one grapheme cluster is deleted.
    @discardableResult
    public func handleBackspaceDown(now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        punctuation.noteUnrelatedAction()
        lastRemoved = nil
        // How the text stands before the delete, from the look `prepare` just took. What
        // the delete leaves is worked out from it, so nothing is asked of the host again.
        if shadowEngine.isEnabled { _ = context() }

        var events: [YapTypingResult.Event]
        if !hasSelection, let undo = pendingUndo() {
            let verification = verify(undo.expectedTail)
            if verification.allowsDestructiveEdit {
                events = [perform(undo, now: now)]
            } else if verification == .mismatch {
                events = [plainDelete(now: now)]
            } else {
                // The host does not show the replacement. Wait for it rather than guess: if it
                // never does, this Backspace becomes one plain delete, never the undo.
                deferredBackspace = DeferredBackspace(
                    attempts: 0,
                    documentID: shadowEngine.shadow.documentID,
                    cursorToken: shadowEngine.shadow.cursorToken
                )
                events = [.deferredBackspace]
            }
        } else {
            events = [plainDelete(now: now)]
        }

        // What this press has taken out so far, for a swipe left that may follow it: the
        // one character, or the swiped word it took back whole.
        if events == [.deleted(graphemes: 1)], let removed = lastRemoved, removed.count == 1 {
            touchDeleted = TouchDeleted(text: removed, generation: editGeneration)
        } else if events == [.undidGlide], let removed = lastRemoved {
            touchDeleted = TouchDeleted(text: removed, generation: editGeneration)
        } else {
            touchDeleted = nil
        }

        let delay = backspace.begin()
        return finish(
            events,
            nextBackspaceDelay: delay,
            needsReconcileRetry: deferredBackspace != nil
        )
    }

    /// The repeat timer fired while Backspace is still down.
    @discardableResult
    public func handleBackspaceRepeat(now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        guard backspace.isActive else { return finish([.ignored]) }

        let before = hostBefore()
        let current = context()
        let step = backspace.repeatTick(
            observedContext: before,
            hasText: hostHasText(given: before),
            effectiveContext: current.text,
            shadowHasContent: shadowEngine.isEnabled && !shadowEngine.shadow.tail.isEmpty
        )
        guard step.graphemesToDelete > 0 else {
            return finish([.backspaceStopped], backspaceStep: step)
        }

        if hasSelection {
            bridge.deleteBackward()
            forgetTextReads()
            projectedContext = nil
            selection = .none
            touchDeleted = nil
        } else {
            let earlier = touchDeleted.flatMap { $0.generation == editGeneration ? $0.text : nil }
            for _ in 0..<step.graphemesToDelete {
                bridge.deleteBackward()
            }
            forgetTextReads()
            let removed = shadowEngine.recordDelete(graphemes: step.graphemesToDelete, now: now)
            learner.deleted(step.graphemesToDelete, removed: removed)
            typedRun.deleted(step.graphemesToDelete)
            noteLocalEdit()
            project(from: current, deleting: step.graphemesToDelete, inserting: "")
            // Still the whole of what this press took out, while every part of it is known.
            if let earlier, removed.count == step.graphemesToDelete {
                touchDeleted = TouchDeleted(text: removed + earlier, generation: editGeneration)
            } else {
                touchDeleted = nil
            }
        }
        shadowEngine.invalidateTransientRecords()
        punctuation.noteUnrelatedAction()
        return finish(
            [.deleted(graphemes: step.graphemesToDelete)],
            nextBackspaceDelay: step.nextDelay,
            backspaceStep: step
        )
    }

    /// Backspace was released or its touch was cancelled.
    @discardableResult
    public func handleBackspaceUp(now: TimeInterval) -> YapTypingResult {
        beginPassiveAction()
        backspace.end()
        return finish([])
    }

    // MARK: - Delete swipe

    /// How far one step of a Delete swipe may reach. A word longer than this goes in
    /// two steps: a step is one move of the finger, and must not stall it.
    public static let sweepStepLimit = 48
    /// How much of the swept text the Undo pill shows.
    public static let sweepUndoLabelLimit = 18

    /// The finger on Delete slid left: the key stops repeating and takes out a character or a
    /// word for every step the finger goes on, putting as much back for every step it comes back.
    ///
    /// Nothing is swept in a secure or restricted field: the text would have to be
    /// remembered to be put back, and nothing typed there is.
    ///
    /// - Parameter isRelative: The steps are the finger's travel (`YapDeleteScrubEngine`): one
    ///   that turns round is answered at once, however far past the start of the text it went.
    @discardableResult
    public func handleBackspaceSweepBegan(now: TimeInterval, isRelative: Bool = false) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        punctuation.noteUnrelatedAction()
        guard shadowEngine.isEnabled else {
            sweep = nil
            return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        var seed = ""
        if let touchDeleted, touchDeleted.generation == editGeneration {
            seed = touchDeleted.text
        }
        touchDeleted = nil
        sweep = Sweep(
            taken: YapDeleteScrubText(seed: seed),
            countsEmptySteps: !isRelative,
            documentID: shadowEngine.shadow.documentID,
            cursorToken: shadowEngine.shadow.cursorToken
        )
        return finish([], reevaluatesAutoCap: false, refreshesQuickType: false)
    }

    /// The swiping finger went one step further left: the character before the cursor goes, or
    /// the word there with the spaces after it.
    @discardableResult
    public func handleBackspaceSweepDelete(
        now: TimeInterval, unit: YapDeleteScrubEngine.Unit = .word
    ) -> YapTypingResult {
        prepare(now: now)
        guard var active = currentSweep() else {
            return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        let current = context()
        var count = 0
        // Only text that is known: what the host shows, or what the shadow typed there.
        if !hasSelection, current.source != .unknown, current.relation != .contradictory {
            count = min(YapDeleteScrubText.length(of: unit, in: current.text), Self.sweepStepLimit)
        }
        guard count > 0 else {
            if active.countsEmptySteps { active.emptySteps += 1 }
            sweep = active
            return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        let chunk = String(current.text.suffix(count))
        for _ in 0..<count {
            bridge.deleteBackward()
        }
        forgetTextReads()
        selection = .none
        shadowEngine.recordDelete(graphemes: count, now: now)
        shadowEngine.invalidateTransientRecords()
        learner.deleted(count, removed: chunk)
        typedRun.deleted(count)
        noteLocalEdit()
        project(from: current, deleting: count, inserting: "")
        active.taken.took(chunk)
        active.hasSwept = true
        sweep = active
        return finish([.sweepDeleted(graphemes: count)])
    }

    /// The swiping finger came one step back to the right: the last character or word that is
    /// out goes back in, exactly as it was. What the key took as it came down is the last to
    /// return, so a swipe that is walked back leaves the text as it found it.
    @discardableResult
    public func handleBackspaceSweepRestore(
        now: TimeInterval, unit: YapDeleteScrubEngine.Unit = .word
    ) -> YapTypingResult {
        prepare(now: now)
        guard var active = currentSweep() else {
            return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        if active.emptySteps > 0 {
            active.emptySteps -= 1
            sweep = active
            return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        guard !hasSelection, !active.taken.isEmpty else {
            return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        let chunk = active.taken.giveBack(unit, limit: Self.sweepStepLimit)
        active.hasSwept = true
        insert(chunk, now: now)
        // It may have been there before the keyboard was.
        typedRun.forget()
        learner.wordBroken()
        shadowEngine.invalidateTransientRecords()
        sweep = active
        return finish([.sweepRestored(graphemes: chunk.count)])
    }

    /// The swiping finger lifted, or its touch was cancelled. What it took stays out, and
    /// the bar offers it back until the next edit or cursor move.
    @discardableResult
    public func handleBackspaceSweepEnded(now: TimeInterval) -> YapTypingResult {
        beginPassiveAction()
        backspace.end()
        let ended = currentSweep()
        sweep = nil
        guard let active = ended, active.hasSwept, !active.taken.isEmpty else { return finish([]) }
        sweepUndo = SweepUndo(
            text: active.taken.text,
            documentID: active.documentID,
            cursorToken: active.cursorToken,
            generation: editGeneration
        )
        return finish([])
    }

    /// What the Undo pill says for a swept block: its first words, in quotation marks.
    public static func sweepUndoLabel(for text: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > sweepUndoLabelLimit else { return "Undo “\(flat)”" }
        var head = String(flat.prefix(sweepUndoLabelLimit - 1))
        while let last = head.last, last.isWhitespace { head.removeLast() }
        return "Undo “\(head)…”"
    }

    // MARK: - Glide

    /// The word that goes in and one for each of the bar's three slots, once that is taken back.
    public static let maximumGlideCandidates = 4

    /// A word was swiped. The best candidate goes in at once, after a space where the
    /// text before the cursor ends in a word or closing punctuation, and the bar goes on to
    /// what may come next. Backspace takes the word back out and has the bar offer the others.
    ///
    /// - Parameter candidates: The decoder's words, best first, as the lexicon writes
    ///   them. Shift and Caps Lock are applied here.
    @discardableResult
    public func handleGlide(candidates: [String], now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        guard !policy.isRestricted else { return finish([.ignored]) }

        let current = context()
        let replacesSelection = hasSelection
        let prefix = !replacesSelection && Self.needsSpaceBeforeWord(after: current.text) ? " " : ""
        // The space that goes in first may be what starts a sentence: "Done." and then a
        // swiped word is "Done. Thanks", as it would be had Space been pressed.
        let startsSentence = !prefix.isEmpty && shift.state == .off && YapAutoCapEvaluator.shouldCapitalize(
            contextBefore: current.text + prefix,
            startsAtFieldStart: current.startsAtFieldStart,
            traits: traits,
            policy: policy
        )

        var shaped: [String] = []
        for candidate in candidates where !candidate.isEmpty {
            let word = shapedForShift(candidate, capitalizes: startsSentence)
            if !shaped.contains(word) { shaped.append(word) }
        }
        guard let word = shaped.first else { return finish([.ignored]) }

        insert(prefix + word, now: now)
        noteWordFinished(in: current, correction: nil)
        if notesFaultLines, shaped.count > 1 {
            faultLines.note(YapFaultLineCandidate(word: word, reason: .glide, alternates: Array(shaped.dropFirst())))
        }
        learner.swiped(
            word, after: current.text + prefix, startsAtFieldStart: current.startsAtFieldStart,
            isCapsLockActive: shift.state == .capsLock, traits: traits
        )
        shadowEngine.invalidateTransientRecords()
        punctuation.noteUnrelatedAction()
        shift.consumeForInsertedCharacter(isLetter: true)
        if shadowEngine.isEnabled {
            glide = GlideRecord(
                prefix: prefix,
                word: word,
                candidates: Array(shaped.prefix(Self.maximumGlideCandidates)),
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                generation: editGeneration
            )
        }
        return finish([.glideInserted])
    }

    /// Whether a word that starts here needs a space put before it: the text ends in a
    /// word, an emoji or punctuation that closes. Never at the start of the field, after
    /// whitespace, after anything that opens (a bracket, an opening quote) or after a mark
    /// a word is written against, as in `@name`, `#tag`, `well-known` and `a/b`.
    public static func needsSpaceBeforeWord(after contextBefore: String) -> Bool {
        guard let last = contextBefore.last else { return false }
        if last.isWhitespace || YapTextClass.openingDelimiters.contains(last) { return false }
        if YapTextClass.isEmoji(last) { return true }
        if last.isLetter || last.isNumber { return true }
        if last == "\"" || last == "'" {
            // A straight quote closes when it follows something, and opens otherwise.
            guard let previous = contextBefore.dropLast().last else { return false }
            return !previous.isWhitespace && !YapTextClass.openingDelimiters.contains(previous)
        }
        return wordClosers.contains(last)
    }

    /// Punctuation a new word stands a space away from.
    private static let wordClosers: Set<Character> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}", "”", "’", "»", "…", "%"
    ]

    /// A swiped word in the case Shift asks for: capitals under Caps Lock, a capital first
    /// letter where the next letter would be one. A word with capitals of its own keeps them.
    private func shapedForShift(_ word: String, capitalizes: Bool = false) -> String {
        if shift.state == .capsLock { return word.uppercased() }
        guard capitalizes || shift.isUppercaseActive, let first = word.first, first.isLowercase
        else { return word }
        return first.uppercased() + word.dropFirst()
    }

    // MARK: - Suggestions

    /// A QuickType slot was tapped.
    @discardableResult
    public func handleSuggestionTap(slot: Int, now: TimeInterval) -> YapTypingResult {
        guard quickType.slots.indices.contains(slot), let candidate = quickType.slots[slot] else {
            beginAction()
            return finish([.ignored])
        }
        return handleSuggestionTap(candidate, now: now)
    }

    /// A QuickType candidate was tapped. The word under the cursor is replaced and followed
    /// by a space of Yap's own, which the next punctuation mark takes away again.
    @discardableResult
    public func handleSuggestionTap(_ candidate: YapQuickTypeCandidate, now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        // The Undo pill is no prediction: it is there wherever a Delete swipe was.
        if candidate.kind == .restoreDeleted {
            guard !hasSelection, let undo = currentSweepUndo(), undo.text == candidate.text else {
                return finish([.ignored])
            }
            sweepUndo = nil
            insert(undo.text, now: now)
            typedRun.forget()
            learner.wordBroken()
            shadowEngine.invalidateTransientRecords()
            punctuation.noteUnrelatedAction()
            return finish([.sweepUndone])
        }
        guard policy.allowsPredictions, shadowEngine.isEnabled else { return finish([.ignored]) }

        if candidate.kind == .glide, let undone = currentUndoneGlide() {
            // The swipe was taken back, and this is what it was meant for.
            guard !hasSelection, undone.candidates.contains(candidate.text) else { return finish([.ignored]) }
            return retype(candidate.text, for: undone, now: now)
        }
        if candidate.kind == .selectionReplacement {
            guard !policy.isRestricted, shadowEngine.isEnabled, hasSelection,
                  let selected = hostSelectedText(), selected.count <= Self.selectionEditLimit
            else { return finish([.ignored]) }
            insert(candidate.text, now: now)
            learner.placeLost()
            typedRun.forget()
            shadowEngine.invalidateTransientRecords()
            punctuation.noteUnrelatedAction()
            corrector.noteAccepted(candidate.displayText)
            return finish([.suggestionAccepted])
        }

        if candidate.kind == .glide {
            // One of the other words the swipe could have been: it takes the place of the
            // one that went in, once the host shows that word before the cursor.
            guard !hasSelection, var record = currentGlide(), record.candidates.contains(candidate.text),
                  candidate.text != record.word, verify(record.word).allowsDestructiveEdit
            else { return finish([.ignored]) }
            replace(deleting: record.word.count, inserting: candidate.text, now: now)
            learner.swipeReplaced(by: candidate.text)
            shadowEngine.invalidateTransientRecords()
            punctuation.noteUnrelatedAction()
            record.word = candidate.text
            record.generation = editGeneration
            glide = record
            return finish([.glideReplaced])
        }

        // With text selected there is no word under the cursor to replace.
        let current = context()
        // A word that was just swiped is finished: what the bar offers next goes in after it,
        // with the space nobody has typed yet.
        let gap = candidate.kind == .nextWord && currentGlide() != nil && !hasSelection
            && Self.needsSpaceBeforeWord(after: current.text) ? " " : ""
        let token = hasSelection || !gap.isEmpty ? nil : YapKeyboardCorrectorEngine.trailingToken(in: current.text)
        func noteTaken() {
            learner.suggestionTaken(
                candidate.text, inPlaceOf: token?.text, after: token?.prefix ?? current.text + gap,
                startsAtFieldStart: current.startsAtFieldStart,
                isCapsLockActive: shift.state == .capsLock, traits: traits
            )
        }
        var events: [YapTypingResult.Event] = [.suggestionAccepted]

        switch candidate.kind {
        case .undo:
            guard !hasSelection, let replacement = shadowEngine.lastAutoReplacement,
                  shadowEngine.isCurrent(documentID: replacement.documentID, cursorToken: replacement.cursorToken),
                  verify(replacement.expectedTail).allowsDestructiveEdit
            else { return finish([.ignored]) }
            replace(
                deleting: replacement.expectedTail.count,
                inserting: replacement.original + replacement.triggerSuffix,
                now: now
            )
            shadowEngine.invalidateTransientRecords()
            corrector.suppress(replacement.original)
            learner.replacementUndone(
                original: replacement.original, isOpen: false, wasCorrection: replacement.kind == .correction
            )
            events = [.undidReplacement]

        case .verbatim:
            guard let token else { return finish([.ignored]) }
            // Space would have corrected it, and the user chose their own spelling.
            if let pending = quickType.primary, pending.willAutoApply, pending.kind != .textReplacement {
                learner.correctionRefused(of: token.text)
            }
            corrector.suppress(token.text)
            insert(" ", now: now)
            noteWordFinished(in: current, correction: nil)
            shadowEngine.invalidateTransientRecords()
            markAutoSpace(after: token.text)

        case .nextWord where token == nil:
            insert(gap + candidate.text + " ", now: now)
            noteTaken()
            shadowEngine.invalidateTransientRecords()
            corrector.noteAccepted(candidate.text)
            markAutoSpace(after: candidate.text)

        case .glide, .restoreDeleted, .selectionReplacement:
            // Dealt with above.
            return finish([.ignored])

        case .nextWord, .correction, .completion, .contraction, .textReplacement, .learnedTerm:
            guard let token, verify(token.text).allowsDestructiveEdit else { return finish([.ignored]) }
            replace(deleting: token.text.count, inserting: candidate.text + " ", now: now)
            noteTaken()
            shadowEngine.invalidateTransientRecords()
            shadowEngine.lastAutoReplacement = LastAutoReplacement(
                original: token.text,
                replacement: candidate.text,
                triggerSuffix: " ",
                kind: candidate.kind == .textReplacement ? .textReplacement : .suggestion,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
            corrector.noteAccepted(candidate.text)
            markAutoSpace(after: candidate.text)
        }

        punctuation.noteUnrelatedAction()
        shift.handleSeparator()
        shift.consumeForInsertedCharacter(isLetter: true)
        return finish(events)
    }

    /// Puts in another word the swipe that was just taken back could have been. It stands as
    /// the swiped word from here on: Backspace takes it out whole, and offers what is left.
    private func retype(_ word: String, for undone: UndoneGlide, now: TimeInterval) -> YapTypingResult {
        let current = context()
        insert(undone.prefix + word, now: now)
        learner.swipeRetyped(
            word, after: current.text + undone.prefix, startsAtFieldStart: current.startsAtFieldStart,
            isCapsLockActive: shift.state == .capsLock, traits: traits
        )
        shadowEngine.invalidateTransientRecords()
        punctuation.noteUnrelatedAction()
        shift.consumeForInsertedCharacter(isLetter: true)
        undoneGlide = nil
        glide = GlideRecord(
            prefix: undone.prefix,
            word: word,
            candidates: [word] + undone.candidates.filter { $0 != word },
            documentID: shadowEngine.shadow.documentID,
            cursorToken: shadowEngine.shadow.cursorToken,
            generation: editGeneration
        )
        return finish([.glideReplaced])
    }

    // MARK: - Sentences

    /// Sentences, or the rest of one, that may go in at the cursor, likeliest first, each
    /// written as it would go in. A word right before the cursor counts as finished, whether
    /// it was typed or swiped.
    ///
    /// Empty without a `sentenceEngine`, where nothing is predicted, and in a field that holds
    /// an address or a name. It reads what the last action worked out: ask after every one.
    public func sentencePredictions(limit: Int = 3) -> [YapSentenceCandidate] {
        guard let sentenceEngine, limit > 0, policy.allowsPredictions, shadowEngine.isEnabled,
              !isSensitiveContent, selection != .some
        else { return [] }
        beginRead()
        let current = context()
        let gap = Self.needsSpaceBeforeWord(after: current.text) ? " " : ""
        let text = current.text + gap
        // Not in the middle of "#tag" or "(aside".
        if let last = text.last, !last.isWhitespace { return [] }
        let startsSentence = YapAutoCapEvaluator.isSentenceStart(
            contextBefore: text, startsAtFieldStart: current.startsAtFieldStart
        )
        let found = sentenceEngine.predictions(
            after: text,
            limit: limit,
            startsSentence: startsSentence,
            contextKey: sentenceContextKey,
            isSensitiveField: personalModel?.isPrivacyLocked == true
        )
        // As for a swiped word: the space that goes in first may be what starts a sentence.
        var isCapital = shift.isUppercaseActive
        if !gap.isEmpty, shift.state == .off {
            isCapital = YapAutoCapEvaluator.shouldCapitalize(
                contextBefore: text, startsAtFieldStart: current.startsAtFieldStart, traits: traits, policy: policy
            )
        }
        return found.map { candidate in
            var shaped = candidate
            shaped.text = shapedSentence(candidate.text, isCapital: isCapital)
            return shaped
        }
    }

    /// A message of Yap's own as it goes in at the start of an empty field.
    public func shapedOpening(_ text: String) -> String {
        shapedSentence(text, isCapital: shift.isUppercaseActive)
    }

    private func shapedSentence(_ text: String, isCapital: Bool) -> String {
        let cased = shift.state == .capsLock ? text.uppercased() : YapSentenceText.opening(text, isCapital: isCapital)
        return YapKeyboardCorrectorEngine.apostrophe(cased, curly: policy.allowsSmartQuotes)
    }

    /// One of `sentencePredictions` was tapped. It goes in after a space where the text needs
    /// one, and before one of Yap's own, which the next punctuation mark takes away again.
    /// Backspace straight after it takes all of it back out.
    @discardableResult
    public func handleSentenceSuggestionTap(_ candidate: YapSentenceCandidate, now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        guard policy.allowsPredictions, shadowEngine.isEnabled, !isSensitiveContent, !candidate.text.isEmpty
        else { return finish([.ignored]) }

        let current = context()
        let replacesSelection = hasSelection
        let gap = !replacesSelection && Self.needsSpaceBeforeWord(after: current.text) ? " " : ""
        let inserted = gap + candidate.text + " "
        insert(inserted, now: now)
        // The word before it stands as it is. The sentence's own words are not learned one by
        // one: the engine counts the sentence.
        noteWordFinished(in: current, correction: nil)
        learner.placeLost()
        shadowEngine.invalidateTransientRecords()

        let offeredAfter = current.text + gap
        let isUnlocked = personalModel?.isPrivacyLocked != true
        if isUnlocked, policy.allowsLearning {
            sentenceEngine?.noteAccepted(candidate.text, after: offeredAfter)
        }
        if !replacesSelection {
            var undo = LastAutoReplacement(
                original: "",
                replacement: gap + candidate.text,
                triggerSuffix: " ",
                kind: .suggestion,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
            // The shadow keeps no more than this of a long one to know it again by.
            undo.expectedTail = YapTextClass.tail(inserted, graphemes: YapTextShadow.maxTailGraphemes)
            shadowEngine.lastAutoReplacement = undo
            pickedSentence = PickedSentence(
                text: candidate.text,
                context: YapTextClass.tail(offeredAfter, graphemes: YapSentenceText.contextLimit),
                insertedCount: inserted.count,
                generation: editGeneration
            )
        }
        markAutoSpace(after: candidate.text)
        punctuation.noteUnrelatedAction()
        shift.handleSeparator()
        shift.consumeForInsertedCharacter(isLetter: true)
        return finish([.suggestionAccepted])
    }

    // MARK: - Silent & Fast Typing

    /// Puts in what a lane wrote, in the place of what was typed for it. Backspace straight after
    /// it takes all of it back out, and what was typed is there again as it was.
    ///
    /// Ignored, with nothing touched, in a private field, over a selection, when the text before
    /// the cursor is no longer what the edit was made for, and when the app does not show it.
    @discardableResult
    public func handleSilentEdit(_ edit: YapSilentEdit, now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        guard edit.changesText, !policy.isRestricted, policy.allowsShadowBuffer, shadowEngine.isEnabled, !isSensitiveContent,
              !hasSelection
        else { return finish([.ignored]) }
        if !edit.replaced.isEmpty {
            // The shadow only knows the end of a long sentence. The rest is what the app shows.
            guard YapTextClass.ends(context().text, with: edit.replaced),
                  verify(YapTextClass.tail(edit.replaced, graphemes: YapTextShadow.maxTailGraphemes)).allowsDestructiveEdit
            else { return finish([.ignored]) }
        }
        replace(deleting: edit.replaced.count, inserting: edit.inserted, now: now)
        // Nobody typed these words one by one: none is learned from.
        learner.placeLost()
        typedRun.forget()
        shadowEngine.invalidateTransientRecords()
        var undo = LastAutoReplacement(
            original: edit.replaced, replacement: edit.inserted, triggerSuffix: "", kind: .suggestion,
            documentID: shadowEngine.shadow.documentID, cursorToken: shadowEngine.shadow.cursorToken, timestamp: now
        )
        undo.expectedTail = YapTextClass.tail(edit.inserted, graphemes: YapTextShadow.maxTailGraphemes)
        shadowEngine.lastAutoReplacement = undo
        silentInsertion = SilentInsertion(count: edit.inserted.count, generation: editGeneration)
        punctuation.noteUnrelatedAction()
        shift.handleSeparator()
        shift.consumeForInsertedCharacter(isLetter: true)
        if notesFaultLines {
            faultLines.startWord()
            for doubt in edit.doubts { faultLines.note(doubt) }
        }
        return finish([.suggestionAccepted])
    }

    // MARK: - Live ink

    /// Words that may still change go in at the cursor as marked text, or take the place of
    /// the ones that did last. The app is handed the text before anything else happens here, and
    /// what it shows of it is only looked at when it calls back.
    ///
    /// Ignored in a secure or restricted field, over a selection (it could not be put back),
    /// where nothing is known of the text before the cursor, and in a field whose app made a
    /// mess of marked text before: the words then go in when they are final.
    @discardableResult
    public func handleInkStaged(_ text: String, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard !leavesInkBehind() else { return finish([.ignored], reevaluatesAutoCap: false) }
        if !ink.isLive {
            guard !text.isEmpty, ink.mayInk(documentID: hostDocumentID()), !ink.isTidying,
                  beginInk(original: nil, now: now)
            else { return finish([.ignored], reevaluatesAutoCap: false) }
        }
        return stageInk(text, now: now)
    }

    /// The text right before the cursor is shown rewritten, in its place, until the user takes
    /// it (`handleInkLanded`) or not (`handleInkDiscarded`, which puts the text back).
    ///
    /// Ignored unless the app itself shows `original` before the cursor.
    @discardableResult
    public func handleRewriteStaged(_ text: String, replacing original: String, now: TimeInterval) -> YapTypingResult {
        if ink.isLive, ink.original == original {
            beginAction()
            guard !leavesInkBehind() else { return finish([.ignored]) }
            return stageInk(text, now: now)
        }
        prepare(now: now)
        guard !text.isEmpty, !original.isEmpty, original.count <= Self.selectionEditLimit, !hasSelection,
              context().relation == .confirmed, hostBefore()?.hasSuffix(original) == true,
              ink.mayInk(documentID: hostDocumentID()), canInk
        else { return finish([.ignored]) }
        replace(deleting: original.count, inserting: "", now: now)
        guard beginInk(original: original, now: now) else {
            insert(original, now: now)
            return finish([.ignored])
        }
        return stageInk(text, now: now)
    }

    /// The words are final: `text` in the place of what is marked, or what is marked as it is.
    /// The app is looked at once more a moment later: `checkInk`.
    @discardableResult
    public func handleInkLanded(_ text: String? = nil, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard !leavesInkBehind(), ink.isLive else { return finish([.ignored], reevaluatesAutoCap: false) }
        if let text, text != ink.text { setMarkedText(text, now: now) }
        bridge.unmarkText()
        ink.land(ink.text, at: now)
        noteInkEnded()
        return finish([.inkLanded])
    }

    /// The words are not wanted: the field is as it was before them.
    @discardableResult
    public func handleInkDiscarded(now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard !leavesInkBehind(), ink.isLive else { return finish([.ignored], reevaluatesAutoCap: false) }
        let original = ink.original, before = ink.textBefore
        let marked = ink.text
        bridge.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        bridge.unmarkText()
        forgetTextReads()
        projectedContext = nil
        ink.leave()
        // As it was, and not only without the words: a long one pushed the text before it out.
        let isKnown = shadowEngine.shadow.tail.hasSuffix(YapTextClass.tail(marked, graphemes: YapTextShadow.maxTailGraphemes))
        shadowEngine.recordReplace(
            deleting: isKnown ? shadowEngine.shadow.tail.count : 0, inserting: isKnown ? before : "", now: now
        )
        noteLocalEdit()
        if let original { insert(original, now: now) }
        noteInkEnded()
        return finish([.inkDiscarded])
    }

    /// Takes the mark off, with the words staying, because something else is about to happen.
    @discardableResult
    public func handleInkLeft(now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard ink.isLive || ink.isTidying || ink.isSettling else { return finish([.ignored], reevaluatesAutoCap: false) }
        leaveInk(now: now)
        return finish([.inkLanded])
    }

    /// Looks at what the app made of the ink, off the touch path: a moment after it landed, and
    /// after an app that cannot do it was handed some. Looks at nothing else.
    @discardableResult
    public func checkInk(now: TimeInterval) -> YapTypingResult {
        beginAction()
        if !leavesInkBehind(), hostDocumentID() == shadowEngine.shadow.documentID, let result = lookAtInk(now: now) {
            return result
        }
        return finish([], reevaluatesAutoCap: false)
    }

    private var canInk: Bool {
        bridge.supportsMarkedText && policy.allowsShadowBuffer && shadowEngine.isEnabled && !isSensitiveContent
            && deferredBackspace == nil && sweep == nil && trackpad.phase != .active
    }

    private func beginInk(original: String?, now: TimeInterval) -> Bool {
        if original == nil {
            prepare(now: now)
            guard !hasSelection else { return false }
        }
        guard canInk else { return false }
        let current = context()
        // An app that shows nothing could not be seen to make a mess of it either.
        guard current.source != .unknown, current.relation != .contradictory, current.relation != .unobservable,
              ink.begin(
                  documentID: hostDocumentID(), before: current.text, startsAtFieldStart: current.startsAtFieldStart,
                  original: original
              )
        else { return false }
        backspace.end()
        shadowEngine.invalidateTransientRecords()
        return true
    }

    private func stageInk(_ text: String, now: TimeInterval) -> YapTypingResult {
        guard ink.text != text else { return finish([], reevaluatesAutoCap: false) }
        setMarkedText(text, now: now)
        return finish([.inkStaged], reevaluatesAutoCap: false)
    }

    private func setMarkedText(_ text: String, now: TimeInterval) {
        let last = ink.text
        guard ink.stage(text) else { return }
        bridge.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0))
        forgetTextReads()
        projectedContext = nil
        selection = .none
        // The shadow has the field as it is with the words in it. The app is not believed over
        // it while there is ink, however late it is.
        hostAgreedAtLastLook = false
        trustsShadow = true
        let known = YapTextClass.tail(last, graphemes: YapTextShadow.maxTailGraphemes)
        shadowEngine.recordReplace(
            deleting: shadowEngine.shadow.tail.hasSuffix(known) ? known.count : 0, inserting: text, now: now
        )
        // Not typed, and nothing is learned from it.
        typedRun.forget()
        learner.placeLost()
        noteLocalEdit()
    }

    private func noteInkEnded() {
        typedRun.forget()
        learner.placeLost()
        pairClosers = []
        hostAgreedAtLastLook = false
        shadowEngine.invalidateTransientRecords()
        punctuation.reset()
        shift.handleCursorMove()
    }

    /// The one way ink ends other than by landing or being thrown away. The app is told first,
    /// and only then is anything forgotten here: a mark nobody knows of any more would stay in
    /// the field for good.
    ///
    /// - Parameter clearing: the words go too. For a field that turns out to be for a password:
    ///   they may not stay in it. What a rewrite took the place of is the user's own, and is put
    ///   back.
    /// - Returns: the words that stay in this field. `nil` when none do, or it is another field.
    private func releaseInk(clearing: Bool = false) -> String? {
        guard ink.isLive else {
            if ink.isTidying { bridge.unmarkText() }
            if ink.isTidying || ink.isSettling { ink.leave() }
            return nil
        }
        let isHere = hostDocumentID() == shadowEngine.shadow.documentID
        let words = ink.text
        if clearing, isHere {
            let original = ink.original ?? ""
            bridge.setMarkedText(original, selectedRange: NSRange(location: original.utf16.count, length: 0))
        }
        bridge.unmarkText()
        forgetTextReads()
        projectedContext = nil
        ink.leave()
        noteInkEnded()
        editGeneration &+= 1
        if !isHere { onInkLeftBehind?() }
        return isHere && !clearing ? words : nil
    }

    /// Ends the ink because the session on this field does.
    private func endInk(in policy: YapKeyboardPrivacyPolicy) {
        if let words = releaseInk(clearing: policy.isRestricted), !words.isEmpty { onInkLeft?(words) }
    }

    /// The cursor is in another field than the ink: what was to be done about it is not done.
    private func leavesInkBehind() -> Bool {
        guard ink.isLive, hostDocumentID() != shadowEngine.shadow.documentID else { return false }
        _ = releaseInk()
        return true
    }

    /// Words the user has seen are never lost: before anything is typed, deleted or moved the
    /// mark comes off and they stay.
    ///
    /// - Parameter character: what is about to be typed. A new word gets a space before it, as
    ///   the dictation would have left one.
    private func leaveInk(beforeTyping character: Character? = nil, now: TimeInterval) {
        guard let words = releaseInk() else { return }
        // The next Space does not put a dictated word right.
        if let last = YapKeyboardCorrectorEngine.trailingToken(in: words) { corrector.suppress(last.text) }
        if let character, character.isLetter || character.isNumber, let last = words.last, !last.isWhitespace {
            insert(" ", now: now)
        }
        // The capital was for the start of the field, and there are words before the cursor now.
        if shift.state == .off || shift.state == .autoOnce { shift.applyAutoCapitalization(autoCapWouldApply()) }
        if !words.isEmpty { onInkLeft?(words) }
    }

    /// Holds what the app shows against what it was handed. `nil` when there is nothing left to
    /// look for, and the host is compared with the shadow as ever.
    private func lookAtInk(now: TimeInterval) -> YapTypingResult? {
        let before = hostBefore()
        switch ink.look(before: before, hasText: hostHasText(given: before), now: now) {
        case .idle:
            return nil
        case .shown, .unclear:
            guard ink.isLive || ink.isTidying else { return nil }
            return finish([], reevaluatesAutoCap: false, refreshesQuickType: false)
                .retrying(ink.wantsAnotherLook)
        case .departed:
            // The user put the cursor elsewhere. What they saw stays where it is.
            leaveInk(now: now)
            return nil
        case .mangled:
            bridge.unmarkText()
            forgetTextReads()
            return finish([], reevaluatesAutoCap: false, refreshesQuickType: false)
        case .leftovers(let count):
            putRight(deleting: count, typing: "", now: now)
            return finish([.inkDiscarded])
        case .tidied:
            shadowEngine.recordCursorMove()
            return nil
        case .lost(let count, let words):
            guard !hasSelection else { return nil }
            putRight(deleting: count, typing: words, now: now)
            return finish([.inkLanded])
        }
    }

    /// Only for text the app was just seen to show right before the cursor.
    private func putRight(deleting count: Int, typing text: String, now: TimeInterval) {
        for _ in 0..<count { bridge.deleteBackward() }
        if !text.isEmpty { bridge.insertText(text) }
        forgetTextReads()
        projectedContext = nil
        selection = .none
        // What the shadow had was what should have been there.
        shadowEngine.recordCursorMove()
        noteInkEnded()
        noteLocalEdit()
    }

    /// One of the names or addresses offered in a field for an address was tapped. It takes the
    /// place of what was typed of it, with no space after it.
    @discardableResult
    public func handleFieldCompletion(_ completion: YapFieldCompletion, now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        guard !policy.isRestricted, shadowEngine.isEnabled, !completion.text.isEmpty, !hasSelection,
              completion.typed.isEmpty || verify(completion.typed).allowsDestructiveEdit
        else { return finish([.ignored]) }
        replace(deleting: completion.typed.count, inserting: completion.text, now: now)
        learner.placeLost()
        typedRun.forget()
        shadowEngine.invalidateTransientRecords()
        punctuation.noteUnrelatedAction()
        return finish([.suggestionAccepted])
    }

    // MARK: - Superpowers

    /// The most text a selection edit works on. A host may show only part of a longer
    /// selection, and replacing it with the part it showed would lose the rest.
    public static let selectionEditLimit = 5_000

    /// Changes the selected text in place: its case, a pair round it, Markdown, or its links.
    ///
    /// The host leaves nothing selected afterwards. `.cycleCase` can be repeated all the
    /// same, for as long as nothing else is typed and the text is one the keyboard can
    /// check (`YapTextShadow.maxTailGraphemes`). Ignored with nothing selected, in a secure
    /// or restricted field, and where it would change nothing.
    @discardableResult
    public func handleSelectionEdit(_ edit: YapSelectionEdit, now: TimeInterval) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        guard !policy.isRestricted, shadowEngine.isEnabled else { return finish([.ignored]) }

        let result: String
        if hasSelection {
            guard let selected = hostSelectedText(), selected.count <= Self.selectionEditLimit,
                  let edited = YapTextSuperpowersEngine.applying(edit, to: selected, traits: traits)
            else { return finish([.ignored]) }
            result = edited
            insert(result, now: now)
        } else {
            guard edit == .cycleCase, let last = caseCycle, last.generation == editGeneration,
                  verify(last.text).allowsDestructiveEdit,
                  let edited = YapTextSuperpowersEngine.applying(edit, to: last.text)
            else { return finish([.ignored]) }
            result = edited
            replace(deleting: last.text.count, inserting: result, now: now)
        }
        learner.placeLost()
        typedRun.forget()
        shadowEngine.invalidateTransientRecords()
        punctuation.noteUnrelatedAction()
        if edit == .cycleCase { caseCycle = CaseCycle(text: result, generation: editGeneration) }
        return finish([.inserted])
    }

    /// Whether `handleSelectionEdit(.cycleCase)` has something to work on: Shift then
    /// changes the text instead of the next letter. Asks the host for the selection.
    public var canCycleCase: Bool {
        guard !policy.isRestricted, shadowEngine.isEnabled else { return false }
        if let caseCycle, caseCycle.generation == editGeneration { return true }
        let selected = bridge.selectedText ?? ""
        return selected.count <= Self.selectionEditLimit && selected.contains(where: \.isLetter)
    }

    /// A character that does more than go in: it wraps the selection, brings or steps over
    /// a closing bracket, or completes an arrow or an ellipsis. `nil` when it is an
    /// ordinary character after all.
    private func typeWithSuperpowers(
        _ character: Character, in current: YapEffectiveContext, replacesSelection: () -> Bool, now: TimeInterval
    ) -> YapTypingResult? {
        guard !superpowers.isEmpty, !policy.isRestricted, !character.isLetter, !character.isNumber else { return nil }

        func done(_ events: [YapTypingResult.Event]) -> YapTypingResult {
            punctuation.noteUnrelatedAction()
            shift.consumeForInsertedCharacter(isLetter: false)
            return finish(events)
        }

        if superpowers.contains(.wrapsSelection), YapTextSuperpowersEngine.wrapsSelection(character), replacesSelection() {
            guard let selected = hostSelectedText(), selected.count <= Self.selectionEditLimit,
                  let wrapped = YapTextSuperpowersEngine.wrapped(selected, with: character)
            else { return nil }
            insert(wrapped, now: now)
            learner.placeLost()
            typedRun.forget()
            shadowEngine.invalidateTransientRecords()
            return done([.inserted])
        }

        if superpowers.contains(.typographer), currentGlide() == nil,
           let mark = YapTextSuperpowersEngine.typographerEdit(
               forCharacter: character, contextBefore: current.text, traits: traits
           ),
           !corrector.isSuppressed(mark.original), !replacesSelection(),
           verify(String(mark.original.dropLast())).allowsDestructiveEdit {
            replace(deleting: mark.original.count - 1, inserting: mark.replacement, now: now)
            learner.wordBroken()
            shadowEngine.invalidateTransientRecords()
            shadowEngine.lastAutoReplacement = LastAutoReplacement(
                original: mark.original,
                replacement: mark.replacement,
                triggerSuffix: "",
                kind: .textReplacement,
                documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken,
                timestamp: now
            )
            return done([.inserted, .textReplacementExpanded])
        }

        if superpowers.contains(.closesPairs), currentGlide() == nil {
            if let closer = pairClosers.last, closer == character, !replacesSelection(), hostAfter()?.first == closer {
                noteWordFinished(in: current, correction: nil)
                pairClosers.removeLast()
                moveCursor(byCharacters: 1)
                return done([.cursorMoved])
            }
            if ["(", "[", "{", "\""].contains(character), !replacesSelection(),
               let pair = YapTextSuperpowersEngine.autoClosedPair(
                   for: character, contextBefore: current.text, contextAfter: hostAfter() ?? ""
               ) {
                noteWordFinished(in: current, correction: nil)
                insert(pair.text, now: now)
                moveCursor(byCharacters: pair.cursorOffset)
                pairClosers = (pairClosers + [pair.closer]).suffix(8)
                return done([.inserted])
            }
        }
        return nil
    }

    /// Moves the cursor over single-unit characters the keyboard knows are there.
    private func moveCursor(byCharacters offset: Int) {
        bridge.adjustTextPosition(byCharacterOffset: offset)
        forgetTextReads()
        selection = .none
        hostAgreedAtLastLook = false
        trustsShadow = false
        projectedContext = nil
        shadowEngine.recordCursorMove()
        typedRun.forget()
        editGeneration &+= 1
        shift.handleCursorMove()
    }

    /// The trigger before the cursor and what it stands for, when the host shows it there.
    private func verifiedExpansion(in current: YapEffectiveContext) -> YapCorrectionDecision? {
        guard superpowers.contains(.expandsTriggers), policy.allowsPredictions,
              let expansion = triggerExpander.expansion(forTextBeforeCursor: current.text, at: currentDate()),
              // The window may begin in the middle of a word.
              current.startsAtFieldStart || expansion.trigger.count < current.text.count,
              !corrector.isSuppressed(expansion.trigger),
              verify(expansion.trigger).allowsDestructiveEdit
        else { return nil }
        return YapCorrectionDecision(
            original: expansion.trigger, replacement: expansion.text, source: .textReplacement, score: 1, margin: 1
        )
    }

    // MARK: - Learning

    /// Where the thumb landed for the letter just typed. Call it straight after
    /// `handleCharacter`. It counts once the word stands uncorrected.
    public func noteTouch(_ drift: YapThumbDrift, for letter: Character) {
        learner.touched(letter, drift)
    }

    private func syncLearner() {
        let isSensitive = !policy.allowsLearning || isSensitiveContent
        if learner.isSensitiveField != isSensitive { learner.isSensitiveField = isSensitive }
    }

    /// The epoch what is typed now belongs to, and `nil` where no sentence may be learned.
    private func sentenceEpoch() -> Int? {
        guard let sentenceEngine, policy.allowsLearning, !isSensitiveContent,
              personalModel?.allowsLearning(isSensitiveField: false) ?? true
        else { return nil }
        let conditions = sentenceEngine.learningConditions
        return conditions.allowsLearning ? conditions.epoch : nil
    }

    private func noteTyped(_ text: String) {
        guard sentenceEngine != nil else { return }
        typedRun.inserted(text, epoch: sentenceEpoch())
    }

    /// A sentence was finished: what `current` ends with, before the mark that ended it.
    ///
    /// It is learned only if all of it was typed here, where it may be learned, and since that
    /// was last so. Text that was in the field already, or was typed under Privacy Lock, is not.
    ///
    /// - Parameter typed: How much of the end of `current` was typed here.
    private func learnSentence(endingIn current: YapEffectiveContext, with mark: Character, typed: Int) {
        guard let sentenceEngine, typed > 0, let epoch = sentenceEpoch(), epoch == typedRun.epoch else { return }
        // "Dr." and "3." end nothing.
        if mark == "." {
            guard current.text.last?.isNumber != true, !YapAutoCapEvaluator.isNonTerminalPeriod(Substring(current.text + "."))
            else { return }
        }
        let open = YapSentenceText.openSentence(in: current.text)
        guard open.hasBeginning || (current.startsAtFieldStart && current.text.count <= YapSentenceText.contextLimit),
              open.reach <= typed, typedRun.finishes(open.text)
        else { return }
        sentenceEngine.recordSentence(open.text, contextKey: sentenceContextKey, isSensitiveField: false)
    }

    /// The session is over: the last word stands, and what was learned is saved.
    private func endLearning() {
        learner.placeLost()
        personalModel?.flushInBackground()
        sentenceEngine?.flushInBackground()
    }

    /// - Parameter current: The text up to the end of the word, corrected already.
    private func noteWordFinished(in current: YapEffectiveContext, correction: YapCorrectionDecision?) {
        noteFaultLine(in: current, correction: correction)
        guard learner.isListening() else { return }
        learner.wordFinished(
            in: current.text, startsAtFieldStart: current.startsAtFieldStart, correction: correction,
            isCapsLockActive: shift.state == .capsLock, traits: traits
        )
    }

    /// A word that was corrected, nearly was, or was typed haltingly is one to look at again.
    private func noteFaultLine(in current: YapEffectiveContext, correction: YapCorrectionDecision?) {
        guard notesFaultLines, let word = YapKeyboardCorrectorEngine.trailingToken(in: current.text)?.text else { return }
        faultLines.wordFinished(word)
        if let correction {
            guard correction.source != .textReplacement else { return }
            faultLines.note(YapFaultLineCandidate(word: word, reason: .autocorrect, alternates: [correction.original]))
        } else if quickType.slots.contains(where: { $0?.kind == .verbatim && $0?.text == word }) {
            // The bar still says what it made of this very word.
            let others = quickType.slots.compactMap { $0?.kind == .correction ? $0?.text : nil }
            guard !others.isEmpty else { return }
            faultLines.note(YapFaultLineCandidate(word: word, reason: .autocorrect, alternates: others))
        }
    }

    /// The same, where `current` is the text from before `decision` was applied.
    private func noteWordFinished(in current: YapEffectiveContext, applying decision: YapCorrectionDecision) {
        var corrected = current
        corrected.text = current.text.dropLast(decision.original.count) + decision.replacement
        noteWordFinished(in: corrected, correction: decision)
    }

    // MARK: - Shift

    /// Shift was tapped.
    @discardableResult
    public func handleShiftTap(now: TimeInterval) -> YapTypingResult {
        beginPassiveAction()
        // Only a Shift that is being let go asks whether the next letter is a capital
        // anyway: a Shift that is being put on does not look at the text at all.
        let needsAutoCapCheck = shift.state == .manualOnce || shift.state == .capsLock
        shift.handleShiftTap(now: now, autoCapWouldApply: needsAutoCapCheck ? autoCapWouldApply() : false)
        return finish([.shiftChanged], reevaluatesAutoCap: false)
    }

    /// A finger came down on Shift. Letters typed while it stays down are capitals.
    @discardableResult
    public func handleShiftHoldBegan(now: TimeInterval) -> YapTypingResult {
        beginPassiveAction()
        shift.beginHold()
        return finish([.shiftChanged], reevaluatesAutoCap: false)
    }

    /// The finger left Shift. With nothing typed meanwhile, this is a tap.
    @discardableResult
    public func handleShiftHoldEnded(now: TimeInterval) -> YapTypingResult {
        beginPassiveAction()
        let needsAutoCapCheck = shift.state == .manualOnce || shift.state == .capsLock
        shift.endHold(now: now, autoCapWouldApply: needsAutoCapCheck ? autoCapWouldApply() : false)
        return finish([.shiftChanged], reevaluatesAutoCap: false)
    }

    /// The Shift touch was cancelled: the system took it away, or the finger slid off the
    /// keyboard. Shift is no longer held and no tap is counted, so the next letter is typed
    /// as it would have been before the finger came down.
    @discardableResult
    public func handleShiftHoldCancelled(now: TimeInterval) -> YapTypingResult {
        beginPassiveAction()
        shift.cancelHold()
        return finish([.shiftChanged])
    }

    // MARK: - Trackpad

    /// The held Space became the trackpad. No space is inserted, now or when it ends.
    ///
    /// - Parameter slides: The finger slid along Space instead of holding it still. The
    ///   cursor then moves one character for every `YapTrackpadEngine.slidePointsPerCharacter`
    ///   of travel, whatever the speed, so it stays under the finger.
    @discardableResult
    public func handleTrackpadBegan(now: TimeInterval, slides: Bool = false) -> YapTypingResult {
        prepare(now: now)
        backspace.end()
        trackpad.activate(
            now: now, pointsPerCharacter: slides ? YapTrackpadEngine.slidePointsPerCharacter : nil
        )
        readTrackpadContextBefore()
        trackpadAfter = hostAfter()
        return finish([], reevaluatesAutoCap: false, refreshesQuickType: false)
    }

    /// The trackpad finger moved `deltaX` points since the last call.
    @discardableResult
    public func handleTrackpadDelta(deltaX: Double, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard trackpad.phase == .active else { return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false) }

        // The view of the text taken when the trackpad began is walked locally, so a host
        // that reports late cannot skew the offsets. It is read again only at its edges, and
        // while a side is not known at all. A side that stays unknown moves nothing.
        if deltaX < 0, trackpadBefore?.isEmpty ?? true {
            readTrackpadContextBefore()
        }
        if deltaX > 0, trackpadAfter?.isEmpty ?? true {
            trackpadAfter = hostAfter()
        }

        let step = trackpad.accumulate(
            deltaX: deltaX,
            now: now,
            contextBefore: trackpadBefore,
            contextAfter: trackpadAfter,
            contextBeforeIsWindow: trackpadBeforeIsWindow
        )
        guard step.utf16Offset != 0 else {
            return finish([], trackpadStep: step, reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        return moveTrackpadCursor(by: step)
    }

    private func moveTrackpadCursor(by step: YapTrackpadStep) -> YapTypingResult {
        guard step.utf16Offset != 0 else {
            return finish([], trackpadStep: step, reevaluatesAutoCap: false, refreshesQuickType: false)
        }
        bridge.adjustTextPosition(byCharacterOffset: step.utf16Offset)
        forgetTextReads()
        // Moving the cursor leaves nothing selected, and nothing known of what is before it.
        selection = .none
        hostAgreedAtLastLook = false
        settled = nil
        projectedContext = nil
        shadowEngine.recordCursorMove()
        learner.placeLost()
        typedRun.forget()
        pairClosers = []
        editGeneration &+= 1
        shift.handleCursorMove()
        punctuation.reset()
        deferredBackspace = nil
        advanceTrackpadView(by: step.graphemeSteps)
        return finish([.cursorMoved], trackpadStep: step, reevaluatesAutoCap: false, refreshesQuickType: false)
    }

    // MARK: - Hold-Space canvas

    /// The text round the cursor while Space is the trackpad, as far as the app shows it.
    /// Nothing at all of a private field.
    public var holdSpaceSnapshot: YapHoldSpaceSnapshot {
        guard trackpad.phase == .active, policy.allowsShadowBuffer, !isSensitiveContent else { return .hidden }
        return YapHoldSpaceSnapshot(before: trackpadBefore, after: trackpadAfter, beforeIsWindow: trackpadBeforeIsWindow)
    }

    /// The cursor came to the end of what was known: the app may show more from here.
    public func refreshHoldSpaceSnapshot() -> YapHoldSpaceSnapshot {
        guard trackpad.phase == .active else { return .hidden }
        beginAction()
        // An app that has not moved its cursor yet shows the text that was just gone over as if
        // it were still on the other side. That is not more text.
        if trackpadBefore?.isEmpty ?? true {
            readTrackpadContextBefore()
            if let before = trackpadBefore, !before.isEmpty, trackpadAfter?.hasPrefix(before) == true { trackpadBefore = "" }
        }
        if trackpadAfter?.isEmpty ?? true {
            let after = hostAfter()
            trackpadAfter = after.map { !$0.isEmpty && trackpadBefore?.hasSuffix($0) == true ? "" : $0 }
        }
        return holdSpaceSnapshot
    }

    /// Moves the cursor over exactly this many grapheme clusters, or as many as are known.
    /// `trackpadStep` says how many.
    @discardableResult
    public func handleHoldSpaceMove(graphemes: Int, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard trackpad.phase == .active else { return finish([.ignored], reevaluatesAutoCap: false, refreshesQuickType: false) }
        let moved = YapTrackpadEngine.utf16Offset(
            graphemeSteps: graphemes, contextBefore: trackpadBefore, contextAfter: trackpadAfter
        )
        var step = YapTrackpadStep.none
        step.graphemeSteps = moved.graphemeSteps
        step.utf16Offset = moved.utf16Offset
        return moveTrackpadCursor(by: step)
    }

    /// Swaps a word, carries one elsewhere or takes one out, at once and as it was planned.
    ///
    /// Ignored when the text round the cursor is not what the plan was made for. What is taken
    /// out is offered back by the bar's Undo pill, as after a Delete swipe.
    @discardableResult
    public func handleHoldSpaceEdit(_ plan: YapHoldSpaceEditPlan, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard trackpad.phase == .active, policy.allowsShadowBuffer, shadowEngine.isEnabled, !hasSelection,
              hostDocumentID() == shadowEngine.shadow.documentID, plan.applied() != nil,
              YapTextClass.ends(trackpadBefore ?? "", with: plan.before), (trackpadAfter ?? "").hasPrefix(plan.after)
        else { return finish([.ignored]) }
        // Revalidate against the live host proxy before issuing any backspaces: if the host moved
        // the cursor or changed the field externally mid-drag, abort rather than deleting unrelated text.
        let liveBefore = hostBefore() ?? ""
        let liveAfter = hostAfter() ?? ""
        guard YapTextClass.ends(liveBefore, with: plan.before), liveAfter.hasPrefix(plan.after)
        else { return finish([.ignored]) }

        /// The shadow starts on the text at a new place. The app is not asked: it has had no
        /// time to move its cursor, and what it is going to show is known.
        func settleShadow() {
            shadowEngine.recordCursorMove()
            _ = shadowEngine.reconcile(
                proxyBefore: trackpadBefore ?? "", hasText: true, documentID: shadowEngine.shadow.documentID,
                proxyAfter: trackpadAfter, now: now
            )
        }
        settleShadow()
        for step in plan.steps {
            switch step {
            case .move(let count):
                let offset = YapTrackpadEngine.utf16Offset(
                    graphemeSteps: count, contextBefore: trackpadBefore, contextAfter: trackpadAfter
                )
                bridge.adjustTextPosition(byCharacterOffset: offset.utf16Offset)
                advanceTrackpadView(by: offset.graphemeSteps)
                settleShadow()
            case .delete(let count):
                for _ in 0..<count { bridge.deleteBackward() }
                shadowEngine.recordDelete(graphemes: count, now: now)
                trackpadBefore = String((trackpadBefore ?? "").dropLast(count))
            case .insert(let text):
                bridge.insertText(text)
                shadowEngine.recordInsert(text, now: now)
                trackpadBefore = (trackpadBefore ?? "") + text
            }
        }

        forgetTextReads()
        projectedContext = nil
        selection = .none
        hostAgreedAtLastLook = false
        learner.placeLost()
        typedRun.forget()
        pairClosers = []
        deferredBackspace = nil
        punctuation.reset()
        shift.handleCursorMove()
        shadowEngine.invalidateTransientRecords()
        noteLocalEdit()

        switch plan.kind {
        case .swap:
            faultLines.resolve(word: plan.removed)
            return finish([.suggestionAccepted])
        case .move:
            return finish([.inserted])
        case .discard:
            faultLines.resolve(word: plan.removed.trimmingCharacters(in: .whitespaces))
            sweepUndo = SweepUndo(
                text: plan.removed, documentID: shadowEngine.shadow.documentID,
                cursorToken: shadowEngine.shadow.cursorToken, generation: editGeneration
            )
            return finish([.sweepDeleted(graphemes: plan.removed.count)])
        }
    }

    /// What the Delete swipe in hand has out, word by word, the last of them last.
    public var sweptText: [String] { sweep?.taken.words ?? [] }

    /// The trackpad touch ended or was cancelled.
    @discardableResult
    public func handleTrackpadEnded(now: TimeInterval) -> YapTypingResult {
        beginAction()
        trackpad.end()
        trackpadBefore = nil
        trackpadBeforeIsWindow = false
        trackpadAfter = nil
        let outcome = reconcile(now: now)
        return finish([], reconcile: outcome)
    }

    // MARK: - Host and lifecycle

    /// The host called back: `textDidChange`, `selectionDidChange`, or a retry on the next
    /// run loop. Compares the host with the shadow buffer and settles a waiting Backspace.
    @discardableResult
    public func handleHostCallback(now: TimeInterval) -> YapTypingResult {
        beginAction()
        if hostDocumentID() != shadowEngine.shadow.documentID {
            beginSession(now: now, resetCorrector: true)
            return finish([.wiped], reconcile: .rebuiltFromHost)
        }
        if ink.isLive || ink.isTidying || ink.isSettling, let result = lookAtInk(now: now) { return result }
        // Before the journal is reconciled: a rebuild makes the shadow agree with whatever
        // the host shows, and a cursor that moved would no longer be told apart.
        cancelDeferredBackspaceIfTheCursorChanged()
        let outcome = reconcile(now: now)
        reconcilesSinceLocalEdit += 1

        var events: [YapTypingResult.Event] = []
        if let settled = settleDeferredBackspace(now: now) {
            events.append(settled)
        }
        var needsRetry = deferredBackspace != nil
        if case .lagging = outcome, reconcilesSinceLocalEdit <= YapTextShadowEngine.maxMismatchRetries {
            needsRetry = true
        }
        return finish(events, reconcile: outcome, needsReconcileRetry: needsRetry)
    }

    /// The host is about to change the text, the cursor or the field: `textWillChange`. It is
    /// called for the keyboard's own edits as well, so ink only ends here when the field it is
    /// in is another one by now, or has become one it may not be in.
    @discardableResult
    public func handleHostWillChange(traits: YapTextFieldTraits, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard !leavesInkBehind(), ink.isLive || ink.isTidying, traits.policy.isRestricted
        else { return finish([], reevaluatesAutoCap: false, refreshesQuickType: false) }
        return handleTraitsChanged(traits, now: now)
    }

    /// Nothing was typed for `YapTextShadowEngine.idleReconcileInterval`.
    @discardableResult
    public func handleIdle(now: TimeInterval) -> YapTypingResult {
        handleHostCallback(now: now)
    }

    /// The cursor was moved by something other than the trackpad.
    @discardableResult
    public func handleCursorMoved(now: TimeInterval) -> YapTypingResult {
        beginAction()
        leaveInk(now: now)
        hostAgreedAtLastLook = false
        selection = .unknown
        shadowEngine.recordCursorMove()
        learner.placeLost()
        typedRun.forget()
        pairClosers = []
        editGeneration &+= 1
        shift.handleCursorMove()
        punctuation.reset()
        deferredBackspace = nil
        let outcome = reconcile(now: now)
        return finish([.cursorMoved], reconcile: outcome)
    }

    /// The field's traits changed without the document changing.
    ///
    /// Any change is a new generation: a bar computed for the old traits is dropped here, and
    /// one still on its way from the serial queue is refused when it arrives.
    @discardableResult
    public func handleTraitsChanged(_ traits: YapTextFieldTraits, now: TimeInterval) -> YapTypingResult {
        beginAction()
        guard traits != self.traits else { return finish([]) }
        endInk(in: traits.policy)
        if traits.policy.isRestricted { dropLexicons() }
        let wasShadowed = policy.allowsShadowBuffer
        let becameSecure = !self.traits.isSecureTextEntry && traits.isSecureTextEntry
        self.traits = traits
        policy = traits.policy
        syncLearner()
        editGeneration &+= 1
        quickType = policy.allowsPredictions && policy.allowsShadowBuffer ? .empty : .suppressed
        if wasShadowed != policy.allowsShadowBuffer {
            // The field became secure or restricted, or stopped being so: start clean.
            // Whatever was held to be given back (a swiped word, swept words, the Undo
            // pill) goes with the old session, a swipe still under a finger too. Going
            // into a secure field also wipes the words restored and accepted this session.
            beginSession(now: now, resetCorrector: traits.isSecureTextEntry)
            return finish([.wiped])
        }
        if becameSecure {
            corrector.resetSession()
        }
        // Any other change is a new generation: `finish` lets go of the swiped word, the
        // Undo pill and the Delete key's last character, none of which stands any longer.
        return finish([])
    }

    /// The focused field or document changed, or the keyboard appeared.
    @discardableResult
    public func handleDocumentChanged(traits: YapTextFieldTraits, now: TimeInterval) -> YapTypingResult {
        beginAction()
        endInk(in: traits.policy)
        if traits.policy.isRestricted { dropLexicons() }
        // The last field's word was finished in the last field, and is learned as such.
        endLearning()
        self.traits = traits
        policy = traits.policy
        syncLearner()
        beginSession(now: now, resetCorrector: true)
        return finish([.wiped])
    }

    /// The keyboard is going away, or memory is short. Everything typed is forgotten.
    @discardableResult
    public func handleDisappear() -> YapTypingResult {
        beginAction()
        endInk(in: policy)
        hostAgreedAtLastLook = false
        selection = .unknown
        endLearning()
        forgetRememberedText()
        shadowEngine.wipe()
        editGeneration &+= 1
        corrector.resetSession()
        punctuation.reset()
        backspace.end()
        trackpad = YapTrackpadEngine()
        shift.handleFieldChange()
        deferredBackspace = nil
        trackpadBefore = nil
        trackpadBeforeIsWindow = false
        trackpadAfter = nil
        quickType = .empty
        return finish([.wiped], reevaluatesAutoCap: false, refreshesQuickType: false)
    }

    /// Privacy Lock went on: every word this holds to offer or to give back goes, as the
    /// personal model's do. That is a swiped word's alternates, the pills that undo a
    /// correction or a Delete swipe, and the words accepted and restored in this session.
    ///
    /// So do the names of the user's contacts and what Yap has learned.
    ///
    /// It is a new generation, so a bar worked out before the lock is refused when it
    /// arrives. The text field is not touched or asked anything, but for words in it that could
    /// still change: they stay as they are. Typing goes on from where it was.
    public func forgetSuggestions() {
        if ink.isLive || ink.isTidying || ink.isSettling {
            beginAction()
            endInk(in: policy)
        }
        dropLexicons()
        editGeneration &+= 1
        forgetRememberedText()
        shadowEngine.lastAutoReplacement = nil
        corrector.resetSession()
        quickType = policy.allowsPredictions && shadowEngine.isEnabled ? .empty : .suppressed
        quickTypeGeneration = editGeneration
    }

    // MARK: - Internals

    private func beginSession(now: TimeInterval, resetCorrector: Bool, looksAtSelection: Bool = true) {
        endInk(in: policy)
        editGeneration &+= 1
        endLearning()
        syncLearner()
        forgetRememberedText()
        shadowEngine.beginDocument(id: hostDocumentID(), enabled: policy.allowsShadowBuffer)
        punctuation.reset()
        backspace.end()
        trackpad = YapTrackpadEngine()
        shift.handleFieldChange()
        deferredBackspace = nil
        reconcilesSinceLocalEdit = 0
        trackpadBefore = nil
        trackpadBeforeIsWindow = false
        trackpadAfter = nil
        if resetCorrector { corrector.resetSession() }
        reconcile(now: now, looksAtSelection: looksAtSelection)
    }

    /// Runs before every action: a document that changed starts a new session, a Backspace
    /// still waiting is settled, and the host is compared with the journal.
    ///
    /// The selection is not asked about here. The action that follows asks where it could
    /// delete something before the cursor, and an action that only inserts leaves none.
    private func prepare(now: TimeInterval) {
        beginAction()
        leaveInk(now: now)
        if hostDocumentID() != shadowEngine.shadow.documentID {
            beginSession(now: now, resetCorrector: true, looksAtSelection: false)
            return
        }
        flushDeferredBackspace(now: now)
        reconcile(now: now, looksAtSelection: false)
    }

    /// - Parameter looksAtSelection: Ask the host whether text is selected, so the letters
    ///   that follow can be typed without asking. Off the touch path, that is one read
    ///   well spent; before an action it is left to the action.
    @discardableResult
    private func reconcile(now: TimeInterval, looksAtSelection: Bool = true) -> YapShadowReconcileOutcome {
        let before = hostBefore()
        let hasText = hostHasText(given: before)
        let written = typedRun.count > 0 ? shadowEngine.localContext : nil
        let outcome = shadowEngine.reconcile(
            proxyBefore: before,
            hasText: hasText,
            documentID: hostDocumentID(),
            proxyAfter: hostAfter(given: before, hasText: hasText),
            now: now
        )
        if outcome.invalidatedRecords {
            if outcome == .fieldReset, let written {
                // The field is empty all at once: a message was sent, full stop or no.
                learnSentence(endingIn: written, with: "\n", typed: typedRun.count)
            }
            typedRun.forget()
            learner.placeLost()
            editGeneration &+= 1
            shift.handleCursorMove()
            punctuation.reset()
        }
        settled = nil
        projectedContext = nil
        noteHostLook(outcome, looksAtSelection: looksAtSelection)
        return outcome
    }

    /// The host was just looked at: whether it agrees with the shadow, and whether anything
    /// is selected. The letters that follow are typed on this until it is looked at again.
    private func noteHostLook(_ outcome: YapShadowReconcileOutcome, looksAtSelection: Bool) {
        switch outcome {
        case .inSync, .fieldReset, .rebuiltFromHost:
            hostAgreedAtLastLook = shadowEngine.hasBasis
        case .lagging(let retry):
            // Behind by edits of the keyboard's own, and not for long: it is catching up.
            hostAgreedAtLastLook = retry == 0
        case .unobservable, .disabled:
            hostAgreedAtLastLook = false
        }
        if looksAtSelection {
            _ = hasSelection
        } else if let known = reads.selectedText {
            noteSelection(known)
        } else {
            // Not asked: no letter is typed on the shadow's word alone until it is known,
            // by the host's answer or by an edit of the keyboard's own, which leaves none.
            selection = .unknown
        }
    }

    private func context() -> YapEffectiveContext {
        if let settled { return settled }
        let current: YapEffectiveContext
        if trustsShadow && shadowEngine.isEnabled {
            // Text the keyboard has just typed where the host agreed with the shadow, and
            // whatever follows from it in the same turn (the capital after it, Return, the
            // next bar): the shadow is what there is to go on until the host calls back, and
            // asking a host that has had no time to show the edit changes nothing.
            current = shadowEngine.localContext
        } else if let projected = currentProjection() {
            // What the keyboard's own edit left of the text it had just looked at: a
            // delete, or an insert where the host was a step behind the shadow.
            current = projected
        } else {
            current = hostContext()
        }
        settled = current
        return current
    }

    private func hostContext() -> YapEffectiveContext {
        let before = hostBefore()
        let hasText = hostHasText(given: before)
        return shadowEngine.effectiveContextBefore(
            proxyBefore: before,
            hasText: hasText,
            documentID: hostDocumentID(),
            proxyAfter: hostAfter(given: before, hasText: hasText)
        )
    }

    /// The projection, while the edit it was made for is still the last thing that happened.
    private func currentProjection() -> YapEffectiveContext? {
        guard shadowEngine.isEnabled, let projected = projectedContext,
              projected.generation == editGeneration
        else { return nil }
        return projected.context
    }

    /// Works out the text before the cursor after an edit of the keyboard's own, from the
    /// text as the action had it just before. Call it once the edit is recorded.
    ///
    /// Nothing is projected from text the keyboard did not know (an unobservable host, or
    /// one that contradicts the shadow), nor past the start of what it knew: the host is
    /// asked then, as it always was.
    private func project(from basis: YapEffectiveContext?, deleting count: Int, inserting text: String) {
        projectedContext = nil
        // Where the shadow is trusted it is the text, and nothing else is worked out.
        guard shadowEngine.isEnabled, !trustsShadow, let basis, basis.source != .unknown else { return }
        switch basis.relation {
        case .confirmed, .emptyDocument, .truncated, .lagging:
            break
        case .contradictory, .unobservable:
            return
        }
        var projected = basis.text
        var startsAtFieldStart = basis.startsAtFieldStart
        if count > 0 {
            // Deleted to the edge of what was known, or past it: what is before that is not.
            if projected.count <= count, !startsAtFieldStart { return }
            projected = String(projected.dropLast(count))
        }
        projected += text
        if projected.count > Self.projectedContextLimit {
            projected = String(projected.suffix(Self.projectedContextLimit))
            startsAtFieldStart = false
        }
        // As `localContext` is reported: the keyboard's own edits, not yet seen in the host.
        projectedContext = ProjectedContext(
            generation: editGeneration,
            context: YapEffectiveContext(
                text: projected,
                source: .shadow,
                startsAtFieldStart: startsAtFieldStart,
                relation: .lagging
            )
        )
    }

    /// Whether `expected` may be deleted from before the cursor right now: the shadow ends
    /// with it and the host itself reports that it does too.
    private func verify(_ expected: String) -> YapTailVerification {
        let before = hostBefore()
        return shadowEngine.verifyTail(
            expected,
            proxyBefore: before,
            hasText: hostHasText(given: before),
            documentID: hostDocumentID(),
            cursorToken: shadowEngine.shadow.cursorToken
        )
    }

    private func correctorContext(_ current: YapEffectiveContext) -> YapCorrectorContext {
        let limit = 160
        var pendingUndo: LastAutoReplacement?
        if let replacement = shadowEngine.lastAutoReplacement,
           shadowEngine.isCurrent(documentID: replacement.documentID, cursorToken: replacement.cursorToken) {
            pendingUndo = replacement
        }
        // Text that already fits is handed on as it is, not copied.
        let fits = current.text.count <= limit
        return YapCorrectorContext(
            contextBefore: fits ? current.text : String(current.text.suffix(limit)),
            startsAtFieldStart: current.startsAtFieldStart && fits,
            isCapsLockActive: shift.state == .capsLock,
            prefersCurlyApostrophe: policy.allowsSmartQuotes,
            traits: traits,
            policy: policy,
            pendingUndo: pendingUndo,
            selectedText: selectedText
        )
    }

    /// The correction for the word before the cursor, when the host shows that exact word
    /// there. A word the host has not confirmed is left as typed.
    private func verifiedCorrection(in current: YapEffectiveContext) -> YapCorrectionDecision? {
        if let expansion = verifiedExpansion(in: current) { return expansion }
        guard policy.allowsAutocorrection,
              let decision = corrector.autoCorrection(in: correctorContext(current)),
              verify(decision.original).allowsDestructiveEdit
        else { return nil }
        return decision
    }

    /// The text is only looked at where the answer depends on it: a field that
    /// capitalizes words or sentences.
    private func autoCapWouldApply() -> Bool {
        guard policy.allowsAutoCap else { return false }
        switch traits.resolvedAutocapitalization {
        case .none:
            return false
        case .allCharacters:
            return true
        case .words, .sentences:
            let current = context()
            return YapAutoCapEvaluator.shouldCapitalize(
                contextBefore: current.text,
                startsAtFieldStart: current.startsAtFieldStart,
                traits: traits,
                policy: policy
            )
        }
    }

    private func computeQuickType() -> YapQuickTypeBarState {
        if let pinned = pinnedBar() { return pinned }
        guard policy.allowsPredictions, shadowEngine.isEnabled else { return .suppressed }
        return corrector.barState(in: correctorContext(barContext()))
    }

    /// The text the bar is worked out for. A word that was just swiped is finished, though no
    /// space follows it yet: the bar goes straight on to the next one.
    private func barContext() -> YapEffectiveContext {
        var current = context()
        if currentGlide() != nil, Self.needsSpaceBeforeWord(after: current.text) { current.text += " " }
        return current
    }

    /// The bar the typing engine pins by itself, while what it is about still stands: the
    /// other words a swipe that was taken back could have been, or the Undo pill after a
    /// Delete swipe.
    private func pinnedBar() -> YapQuickTypeBarState? {
        if let undo = currentSweepUndo() {
            return YapQuickTypeBarState(primary: YapQuickTypeCandidate(
                text: undo.text, displayText: Self.sweepUndoLabel(for: undo.text), kind: .restoreDeleted
            ))
        }
        if let undone = currentUndoneGlide(), policy.allowsPredictions {
            let others = undone.candidates.prefix(3).map { YapQuickTypeCandidate(text: $0, kind: .glide) }
            // The likeliest is in the middle, where the bar has its best guess.
            return YapQuickTypeBarState(
                verbatim: others.count > 2 ? others[2] : nil,
                primary: others.first,
                secondary: others.count > 1 ? others[1] : nil
            )
        }
        return nil
    }

    /// A bar worked out for the text, unless the typing engine has one of its own up.
    private func merged(_ state: YapQuickTypeBarState) -> YapQuickTypeBarState {
        pinnedBar() ?? state
    }

    /// The swiped word, while it is still the last thing that happened here.
    private func currentGlide() -> GlideRecord? {
        guard let glide, glide.generation == editGeneration,
              shadowEngine.isCurrent(documentID: glide.documentID, cursorToken: glide.cursorToken)
        else { return nil }
        return glide
    }

    /// The swipe Backspace took back, while that is still the last thing that happened here.
    private func currentUndoneGlide() -> UndoneGlide? {
        guard let undoneGlide, undoneGlide.generation == editGeneration,
              shadowEngine.isCurrent(documentID: undoneGlide.documentID, cursorToken: undoneGlide.cursorToken)
        else { return nil }
        return undoneGlide
    }

    /// The Delete swipe in hand, while the cursor is still where it has been working.
    private func currentSweep() -> Sweep? {
        guard let sweep,
              shadowEngine.isCurrent(documentID: sweep.documentID, cursorToken: sweep.cursorToken)
        else { return nil }
        return sweep
    }

    /// What the last Delete swipe took out, until the next edit or cursor move.
    private func currentSweepUndo() -> SweepUndo? {
        guard let sweepUndo, sweepUndo.generation == editGeneration,
              shadowEngine.isCurrent(documentID: sweepUndo.documentID, cursorToken: sweepUndo.cursorToken)
        else { return nil }
        return sweepUndo
    }

    private func refresh() {
        shift.applyAutoCapitalization(autoCapWouldApply())
        if quickTypeMode == .inline {
            quickType = computeQuickType()
        }
    }

    private func finish(
        _ events: [YapTypingResult.Event],
        returnsToLettersLayer: Bool = false,
        nextBackspaceDelay: TimeInterval? = nil,
        backspaceStep: YapBackspaceStep? = nil,
        trackpadStep: YapTrackpadStep? = nil,
        reconcile: YapShadowReconcileOutcome? = nil,
        needsReconcileRetry: Bool = false,
        reevaluatesAutoCap: Bool = true,
        refreshesQuickType: Bool = true
    ) -> YapTypingResult {
        // A Shift the user set by hand is not the text's to change: nothing is worked out.
        if reevaluatesAutoCap, shift.state == .off || shift.state == .autoOnce {
            shift.applyAutoCapitalization(autoCapWouldApply())
        }
        // A record that no longer stands is let go, so nothing typed outlives its use.
        if glide != nil, currentGlide() == nil { glide = nil }
        if undoneGlide != nil, currentUndoneGlide() == nil { undoneGlide = nil }
        if let pickedSentence, pickedSentence.generation != editGeneration { self.pickedSentence = nil }
        if let silentInsertion, silentInsertion.generation != editGeneration { self.silentInsertion = nil }
        if sweepUndo != nil, currentSweepUndo() == nil { sweepUndo = nil }
        if let touchDeleted, touchDeleted.generation != editGeneration { self.touchDeleted = nil }
        if let caseCycle, caseCycle.generation != editGeneration { self.caseCycle = nil }
        // Only the Backspace that made it reads it, and it has by now.
        lastRemoved = nil
        let pinned = pinnedBar()
        var bar: YapQuickTypeBarState?
        if quickTypeMode == .inline {
            if refreshesQuickType || pinned != nil { quickType = computeQuickType() }
            bar = quickType
        } else if let pinned {
            // The engine's own bar is shown at once: it is not worked out on any queue.
            quickType = pinned
        } else if quickTypeGeneration != editGeneration || quickType.isPinned {
            // The stored bar was computed for other text. A tap on it must do nothing.
            quickType = policy.allowsPredictions && shadowEngine.isEnabled ? .empty : .suppressed
        }
        quickTypeGeneration = editGeneration
        return YapTypingResult(
            events: events,
            shiftState: shift.state,
            isUppercaseActive: shift.isUppercaseActive,
            quickType: bar,
            returnsToLettersLayer: returnsToLettersLayer,
            isReturnEnabled: returnEnabled(),
            nextBackspaceDelay: nextBackspaceDelay,
            backspaceStep: backspaceStep,
            trackpadStep: trackpadStep,
            reconcile: reconcile,
            needsReconcileRetry: needsReconcileRetry,
            pinnedQuickType: pinned
        )
    }

    // MARK: Edits

    private func noteLocalEdit() {
        reconcilesSinceLocalEdit = 0
        editGeneration &+= 1
        settled = nil
    }

    private func insert(_ text: String, now: TimeInterval) {
        // The text as the action had it just before, when it looked: what this leaves is
        // worked out from that.
        let basis = settled
        bridge.insertText(text)
        noteOwnEdit(inserted: !text.isEmpty)
        shadowEngine.recordInsert(text, now: now)
        noteTyped(text)
        noteLocalEdit()
        project(from: basis, deleting: 0, inserting: text)
    }

    private func replace(deleting count: Int, inserting text: String, now: TimeInterval) {
        let basis = settled
        for _ in 0..<max(0, count) {
            bridge.deleteBackward()
        }
        if !text.isEmpty {
            bridge.insertText(text)
        }
        noteOwnEdit(inserted: !text.isEmpty)
        shadowEngine.recordReplace(deleting: count, inserting: text, now: now)
        typedRun.deleted(count)
        noteTyped(text)
        noteLocalEdit()
        project(from: basis, deleting: max(0, count), inserting: text)
    }

    /// The keyboard changed the text. What the host said of it before no longer holds, and
    /// nothing is selected any more: an insert replaces a selection and a delete removes it.
    ///
    /// After an insert made while the host agreed with the shadow, the shadow is the text
    /// before the cursor: the rest of the action is decided from it, without asking a host
    /// that has had no time to show the edit yet. After a delete the shadow alone is not
    /// trusted: the text is what the delete left of what was just seen (`project`), and
    /// where that is not known, or for whether the field is now empty, the host is asked.
    private func noteOwnEdit(inserted: Bool) {
        forgetTextReads()
        projectedContext = nil
        selection = .none
        lastKnownSelection = nil
        if inserted, hostAgreedAtLastLook, shadowEngine.isEnabled {
            trustsShadow = true
        } else if !inserted {
            trustsShadow = false
        }
    }

    private func plainDelete(now: TimeInterval) -> YapTypingResult.Event {
        let hadSelection = hasSelection
        let basis = settled
        bridge.deleteBackward()
        noteOwnEdit(inserted: false)
        lastRemoved = nil
        if !hadSelection {
            // Deleting a selection leaves the text before it as it was.
            lastRemoved = shadowEngine.recordDelete(graphemes: 1, now: now)
            learner.deleted(1, removed: lastRemoved)
            typedRun.deleted(1)
        } else {
            learner.placeLost()
        }
        shadowEngine.invalidateTransientRecords()
        noteLocalEdit()
        project(from: basis, deleting: hadSelection ? 0 : 1, inserting: "")
        return .deleted(graphemes: 1)
    }

    private func noteManualSpace(after contextBeforeSpace: String, now: TimeInterval) {
        punctuation.noteManualSpace(
            now: now,
            contextBeforeSpace: contextBeforeSpace,
            documentID: shadowEngine.shadow.documentID,
            cursorToken: shadowEngine.shadow.cursorToken
        )
    }

    /// `word` and a space were just inserted together. The next punctuation mark may take
    /// the space away, once the host shows exactly that word and space before the cursor.
    ///
    /// - Parameter typedByHand: The user pressed Space for it (a correction or a text
    ///   replacement), rather than tapping a suggestion.
    private func markAutoSpace(after word: String, typedByHand: Bool = false) {
        shadowEngine.autoSpace = AutoSpaceMetadata(
            active: true,
            expectedTail: YapTextClass.tail(word + " ", graphemes: YapTextShadow.maxTailGraphemes),
            typedByHand: typedByHand,
            documentID: shadowEngine.shadow.documentID,
            cursorToken: shadowEngine.shadow.cursorToken
        )
    }

    // MARK: Undo

    private enum PendingUndo {
        case glide(GlideRecord)
        case smartDash(SmartDashUndo)
        case autoPeriod(AutoPeriodUndo)
        case replacement(LastAutoReplacement)

        var expectedTail: String {
            switch self {
            case .glide(let record): return record.inserted
            case .smartDash(let undo): return undo.expectedTail
            case .autoPeriod(let undo): return undo.expectedTail
            case .replacement(let undo): return undo.expectedTail
            }
        }
    }

    /// The one thing the next Backspace would take back, if it still belongs to this
    /// document and cursor position.
    private func pendingUndo() -> PendingUndo? {
        guard shadowEngine.isEnabled else { return nil }
        // A swiped word comes out whole, with the space that went in before it.
        if let record = currentGlide() {
            return .glide(record)
        }
        if let undo = shadowEngine.smartDashUndo,
           shadowEngine.isCurrent(documentID: undo.documentID, cursorToken: undo.cursorToken) {
            return .smartDash(undo)
        }
        if let undo = shadowEngine.autoPeriodUndo,
           shadowEngine.isCurrent(documentID: undo.documentID, cursorToken: undo.cursorToken) {
            return .autoPeriod(undo)
        }
        if let undo = shadowEngine.lastAutoReplacement,
           shadowEngine.isCurrent(documentID: undo.documentID, cursorToken: undo.cursorToken) {
            return .replacement(undo)
        }
        return nil
    }

    private func perform(_ undo: PendingUndo, now: TimeInterval) -> YapTypingResult.Event {
        switch undo {
        case .glide(let record):
            // Keep any leading space that was auto-inserted before the swiped word so the
            // user can immediately type or swipe the next word without re-adding a space.
            let count = record.word.count
            let basis = settled
            for _ in 0..<count {
                bridge.deleteBackward()
            }
            noteOwnEdit(inserted: false)
            shadowEngine.recordDelete(graphemes: count, now: now)
            shadowEngine.invalidateTransientRecords()
            typedRun.deleted(count)
            noteLocalEdit()
            project(from: basis, deleting: count, inserting: "")
            glide = nil
            let others = record.candidates.filter { $0 != record.word }
            if !others.isEmpty {
                undoneGlide = UndoneGlide(
                    prefix: "",
                    candidates: others,
                    documentID: record.documentID,
                    cursorToken: record.cursorToken,
                    generation: editGeneration
                )
            }
            learner.swipeUndone()
            lastRemoved = record.word
            return .undidGlide
        case .smartDash(let dash):
            replace(deleting: dash.deleteCount, inserting: dash.restoredText, now: now)
            shadowEngine.invalidateTransientRecords()
            punctuation.noteDashUndo()
            return .undidSmartDash
        case .autoPeriod(let period):
            replace(deleting: period.deleteCount, inserting: period.restoredText, now: now)
            shadowEngine.invalidateTransientRecords()
            return .undidAutoPeriod
        case .replacement(let replacement):
            // The exact tail goes, and the word comes back without the space that followed. Of a
            // long sentence the tail is only the end: it went in as one, and goes as one.
            let sentence = pickedSentence.flatMap { $0.generation == editGeneration ? $0 : nil }
            pickedSentence = nil
            // What was typed comes back exactly as it was, and was never a word to put right.
            if let silent = silentInsertion, silent.generation == editGeneration {
                silentInsertion = nil
                replace(deleting: silent.count, inserting: replacement.original, now: now)
                shadowEngine.invalidateTransientRecords()
                learner.placeLost()
                return .undidReplacement
            }
            let count = sentence?.insertedCount ?? replacement.expectedTail.count
            replace(deleting: count, inserting: replacement.original, now: now)
            if let sentence, personalModel?.isPrivacyLocked != true {
                sentenceEngine?.noteRejected(sentence.text, after: sentence.context)
            }
            shadowEngine.invalidateTransientRecords()
            corrector.suppress(replacement.original)
            learner.replacementUndone(
                original: replacement.original, isOpen: true, wasCorrection: replacement.kind == .correction
            )
            return .undidReplacement
        }
    }

    /// A waiting Backspace belongs to the place it was pressed at. Once text is selected,
    /// the document or the cursor has changed, or the host shows something before the cursor
    /// that the journal cannot place, there is no such place any more: the key press is
    /// dropped and the undo is forfeited, with nothing deleted.
    ///
    /// A selection matters most. The first `deleteBackward` of an undo would remove the
    /// selection, and the rest would eat into the text before it.
    @discardableResult
    private func cancelDeferredBackspaceIfTheCursorChanged() -> Bool {
        guard let deferred = deferredBackspace else { return false }
        let before = hostBefore()
        let isWhereItWasPressed = !hasSelection
            && hostDocumentID() == deferred.documentID
            && shadowEngine.isCurrent(documentID: deferred.documentID, cursorToken: deferred.cursorToken)
            && shadowEngine.hostContextIsExplained(
                proxyBefore: before,
                hasText: hostHasText(given: before),
                documentID: hostDocumentID()
            )
        guard !isWhereItWasPressed else { return false }
        cancelDeferredBackspace()
        return true
    }

    private func cancelDeferredBackspace() {
        deferredBackspace = nil
        shadowEngine.invalidateTransientRecords()
    }

    /// A Backspace is still waiting and another action arrived: settle it now, as an undo if
    /// the host has caught up and as one plain delete if it has not. Nothing is deleted when
    /// the cursor is no longer where the key was pressed.
    private func flushDeferredBackspace(now: TimeInterval) {
        guard deferredBackspace != nil, !cancelDeferredBackspaceIfTheCursorChanged() else { return }
        deferredBackspace = nil
        if let undo = pendingUndo(), verify(undo.expectedTail).allowsDestructiveEdit {
            _ = perform(undo, now: now)
        } else {
            _ = plainDelete(now: now)
        }
    }

    /// After a reconciliation: perform the waiting undo once the host shows the expected
    /// tail, and fall back to one plain delete when it never does. With text selected
    /// neither happens: both would delete the selection.
    private func settleDeferredBackspace(now: TimeInterval) -> YapTypingResult.Event? {
        guard let deferred = deferredBackspace else { return nil }
        guard !hasSelection else {
            cancelDeferredBackspace()
            return nil
        }
        if let undo = pendingUndo() {
            let verification = verify(undo.expectedTail)
            if verification.allowsDestructiveEdit {
                deferredBackspace = nil
                return perform(undo, now: now)
            }
            if verification != .mismatch, deferred.attempts + 1 < YapTextShadowEngine.maxMismatchRetries {
                deferredBackspace?.attempts += 1
                return nil
            }
        }
        deferredBackspace = nil
        return plainDelete(now: now)
    }

    /// Reads the text before the cursor that the trackpad may measure a step against: only
    /// what the host itself reports there. `nil` when the host shows nothing, or something
    /// the shadow has not seen it confirm. The widths of text the host does not show are
    /// never guessed.
    ///
    /// A host that shows a window shorter than the shadow tail has confirmed that window and
    /// no more. The rest of the tail is the shadow's own belief, and an insert the host
    /// dropped without saying so sits in it unnoticed: "ab👍" with a dropped "x" and then "c"
    /// is "ab👍xc" to the shadow and "ab👍c" to the host. Two steps left measured against the
    /// shadow are two UTF-16 units, which in the host end inside the emoji. So the walk stops
    /// where the window does, and reads the host again from there.
    private func readTrackpadContextBefore() {
        let current = context()
        switch current.relation {
        case .confirmed, .emptyDocument:
            trackpadBefore = current.text
            trackpadBeforeIsWindow = false
        case .truncated:
            trackpadBefore = hostBefore()
            trackpadBeforeIsWindow = true
        case .lagging, .contradictory, .unobservable:
            trackpadBefore = nil
            trackpadBeforeIsWindow = false
        }
    }

    /// Moves the local view of the text along with the cursor. A step is only ever taken
    /// across text that was known, so what was crossed is known to sit on the other side now,
    /// even where the rest of that side is not.
    private func advanceTrackpadView(by graphemeSteps: Int) {
        if graphemeSteps > 0, let after = trackpadAfter {
            let moved = after.prefix(graphemeSteps)
            // With nothing known before the cursor, what was just crossed is all that is.
            if trackpadBefore == nil { trackpadBeforeIsWindow = true }
            trackpadBefore = (trackpadBefore ?? "") + moved
            trackpadAfter = String(after.dropFirst(moved.count))
        } else if graphemeSteps < 0, let before = trackpadBefore {
            let moved = before.suffix(-graphemeSteps)
            trackpadAfter = String(moved) + (trackpadAfter ?? "")
            trackpadBefore = String(before.dropLast(moved.count))
        }
    }
}
