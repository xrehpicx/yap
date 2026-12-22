import Combine
import UIKit
import YapCore

/// What the focused field asked of the keyboard: everything the deck is laid out and
/// styled from, and the traits the typing engine decides from.
public struct YapKeyboardFieldContext: Equatable, Sendable {
    public var keyboardType: YapKeyboardType
    public var returnKeyType: YapReturnKeyType
    /// The field's `keyboardAppearance`. `.dark` and `.light` override the app's scheme.
    public var appearance: YapKeyboardAppearanceMode
    public var traits: YapTextFieldTraits
    /// Whether the field itself said what `traits` holds of whatever could make it a private
    /// one: secure entry, the keyboard and the content type. When it left one of them out,
    /// or was never asked, the value in `traits` is a plain field's and proves nothing.
    public private(set) var hasTraits = false
    /// `needsInputModeSwitchKey`: the deck carries a Globe key of its own.
    public var showsGlobe: Bool
    /// The bottom row carries a Mic key too. It does not: the microphone is on the bar over
    /// the keys, in every field, and Space has the room.
    public var showsMic: Bool

    public init(
        keyboardType: YapKeyboardType = .default,
        returnKeyType: YapReturnKeyType = .default,
        appearance: YapKeyboardAppearanceMode = .default,
        traits: YapTextFieldTraits = YapTextFieldTraits(),
        showsGlobe: Bool = false,
        showsMic: Bool = false,
        hasTraits: Bool = false
    ) {
        self.keyboardType = keyboardType
        self.returnKeyType = returnKeyType
        self.appearance = appearance
        self.traits = traits
        self.showsGlobe = showsGlobe
        self.showsMic = showsMic
        self.hasTraits = hasTraits
    }

    /// Whether the drawers have a place here. Not on a keypad, where only digits are asked
    /// for, and not in a field for a password, a one-time code or a card.
    public var allowsDrawers: Bool { YapKeyboardDrawer.isOffered(in: traits) }

    /// Reads a field's traits. Works for a `UITextDocumentProxy` and for any text view.
    ///
    /// Every trait is optional on the protocol: one the host leaves out gets the value a
    /// plain text field would have, and `hasTraits` says whether that hides a private one.
    @MainActor
    public init(inputTraits: any UITextInputTraits, needsInputModeSwitchKey: Bool, showsMic: Bool = false) {
        let keyboardRawValue = (inputTraits.keyboardType ?? .default).rawValue
        let contentType = inputTraits.textContentType.flatMap { $0 }?.rawValue
        self.init(
            keyboardType: YapKeyboardType(uiKeyboardTypeRawValue: keyboardRawValue),
            returnKeyType: YapReturnKeyType(
                uiReturnKeyTypeRawValue: (inputTraits.returnKeyType ?? .default).rawValue
            ),
            appearance: YapKeyboardAppearanceMode(
                uiKeyboardAppearanceRawValue: (inputTraits.keyboardAppearance ?? .default).rawValue
            ),
            traits: YapTextFieldTraits(
                keyboardKind: YapKeyboardKind(uiKeyboardTypeRawValue: keyboardRawValue),
                autocapitalizationKind: inputTraits.autocapitalizationType.map {
                    YapAutocapitalizationKind(uiAutocapitalizationTypeRawValue: $0.rawValue)
                },
                autocorrectionEnabled: inputTraits.autocorrectionType != .no,
                spellCheckingEnabled: inputTraits.spellCheckingType != .no,
                smartQuotesEnabled: inputTraits.smartQuotesType != .no,
                smartDashesEnabled: inputTraits.smartDashesType != .no,
                smartInsertDeleteEnabled: inputTraits.smartInsertDeleteType != .no,
                isSecureTextEntry: inputTraits.isSecureTextEntry ?? false,
                isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType(contentType),
                enablesReturnKeyAutomatically: inputTraits.enablesReturnKeyAutomatically ?? false
            ),
            showsGlobe: needsInputModeSwitchKey,
            showsMic: showsMic
        )
        // The outer optional of the content type: a field that has none still answers.
        hasTraits = inputTraits.isSecureTextEntry != nil
            && inputTraits.keyboardType != nil
            && inputTraits.textContentType != nil
    }
}

/// One keyboard's typing: the text bridge, Track A2's coordinator, and the QuickType bar.
///
/// Shared by the UIKit key deck, which calls it once per key, and the SwiftUI bar, which
/// reads the three slots and reports taps on them. Everything runs on the main thread in
/// touch-down order; the only work that leaves it is the QuickType bar, computed on a
/// serial queue and dropped when the text has moved on by the time it comes back.
///
/// Nothing typed is stored or logged here. The coordinator's shadow buffer is memory-only
/// and is wiped when the keyboard goes away.
@MainActor
public final class YapKeyboardTypingSession: ObservableObject {
    // MARK: Published to the bar

    @Published public private(set) var quickType = YapQuickTypeBarState.empty
    @Published public private(set) var policy: YapKeyboardPrivacyPolicy
    @Published public private(set) var field: YapKeyboardFieldContext
    /// The letter keys are showing: Native Keyboard, not the voice-only one. Follows
    /// Settings → Keyboard; nothing on the keyboard itself changes it.
    @Published public var isDeckActive: Bool {
        didSet {
            guard isDeckActive != oldValue else { return }
            syncSpellChecker()
            syncGlideMemory()
            drawers.close()
            // The bar is only worked out while the letter keys are up.
            requestedGeneration = nil
            refreshQuickType()
        }
    }
    /// Height of the accessory bar the deck is laid out under.
    @Published public private(set) var barHeight: CGFloat = YapCore.YapKeyboardMetrics.portraitAccessoryBarHeight
    /// What the bar keeps clear of at its two ends: the sensor housing and the rounded
    /// corners of an iPhone on its side, as the keys do. Nothing in portrait.
    @Published public private(set) var barInsets: UIEdgeInsets = .zero
    /// Width of the keyboard, from the deck's own bounds.
    @Published public private(set) var surfaceWidth: CGFloat = 0
    /// What the voice key is doing, for the Mic keycap on the letter deck. Not published:
    /// the bar is handed the phase by its host, and only the deck needs telling here.
    public var voicePhase: YapKeyboardVoicePhase = .needsWake {
        didSet {
            guard voicePhase != oldValue else { return }
            onVoicePhaseChange?()
        }
    }
    @Published public var settings: YapKeyboardRuntimeSettings {
        didSet {
            guard settings != oldValue else { return }
            applySettings()
        }
    }

    // MARK: Collaborators

    public let feedback: YapKeyboardFeedbackController
    public let bridge: any YapTextInputBridge
    public let coordinator: YapTypingSessionCoordinator
    /// Emoji, kaomoji, the clipboard and stickers, over the keys.
    public let drawers: YapKeyboardDrawerModel
    /// The pictures of the sticker drawer. Here and not in its view, so that they can be let
    /// go of from outside it.
    let stickerThumbnails = YapStickerThumbnails()
    private var stickerPurges: Set<AnyCancellable> = []
    /// "Continue from Mac" in the bar.
    public let macDraft: YapContinueFromMacModel
    private let checker: YapUITextCheckerAdapter
    private let language: String

    /// The Mic key on the letter deck was tapped. The letters stay where they are.
    public var onMicTap: (() -> Void)?
    /// The Mic key has been held: push-to-talk begins, inline.
    public var onMicHoldBegan: (() -> Void)?
    /// The finger holding the Mic key lifted: finish and insert.
    public var onMicHoldEnded: (() -> Void)?
    /// The finger holding the Mic key was taken away without lifting.
    public var onMicHoldCancelled: (() -> Void)?
    /// A key changed the text. The host hides anything that belonged to the old text.
    public var onLocalEdit: (() -> Void)?

    /// The deck's hooks: a result to mirror, and a field or setting that changed the layout.
    var onResult: ((YapTypingResult, TimeInterval) -> Void)?
    var onFieldChange: ((_ documentChanged: Bool) -> Void)?
    var onHitboxContextChange: (() -> Void)?
    var onVoicePhaseChange: (() -> Void)?

    // MARK: QuickType plumbing

    private let quickTypeQueue = DispatchQueue(label: "app.yap.keyboard.quicktype", qos: .userInteractive)
    private let newestGeneration = YapGenerationBox()
    private var requestedGeneration: UInt64?
    private var displayedGeneration: UInt64?
    private var wordState = YapHitboxWordState.unknown
    /// The glide decoder, with the user's own names and terms beside the language's
    /// words. Made the first time a finger glides, and again when the vocabulary changes.
    private var glideDecoder: YapGlideDecoder?
    /// What the user has typed since the keyboard came up: the words they use, which
    /// follow which, and which swipes they put right. It tips close calls between swiped
    /// words, and a word typed twice can be swiped. In memory only: it has no file, and
    /// `end()` empties it with everything else that was typed.
    private let recentWriting = YapPersonalKeyboardModel(
        storageURL: nil,
        limits: YapPersonalKeyboardModel.Limits(
            unigrams: 1_000, bigrams: 2_000, trigrams: 500, swipeCorrections: 64, refusals: 64, emoji: 16
        )
    )
    /// Privacy Lock: nothing typed is noted, not even for as long as the keyboard is up, and
    /// what was noted before it went on is forgotten.
    ///
    /// It also closes a clipboard or sticker drawer, and takes the text from the Mac off the
    /// bar.
    public var isPrivacyLocked: Bool {
        get { recentWriting.isPrivacyLocked }
        set {
            // These two have their own idea of whether it is on, and take it again at no cost.
            drawers.setPrivacyLocked(newValue)
            macDraft.setPrivacyLocked(newValue)
            guard recentWriting.isPrivacyLocked != newValue else { return }
            recentWriting.isPrivacyLocked = newValue
            if newValue {
                // The bar may be showing words that were just forgotten, a swipe's
                // alternates among them. It is emptied now, not when the next one is ready.
                coordinator.forgetSuggestions()
                newestGeneration.invalidate()
                displayedGeneration = nil
                if quickType != coordinator.quickType { quickType = coordinator.quickType }
                if wordState != .unknown {
                    wordState = .unknown
                    onHitboxContextChange?()
                }
            }
            // A bar that was never asked for needs no other in its place, and the text
            // field is not to be asked yet.
            guard requestedGeneration != nil else { return }
            requestedGeneration = nil
            refreshQuickType()
        }
    }
    private var lastDocumentID: String?
    private var retryScheduled = false
    /// What the deck last measured, waiting for the turn of the run loop it is published on.
    private var pendingSurface: (barHeight: CGFloat, width: CGFloat)?
    private var surfacePublishScheduled = false
    private var pendingInsets: UIEdgeInsets?

    /// - Parameter deferInitialSessionSync: `true` in the keyboard extension, which builds
    ///   the session in `viewDidLoad`, before the app in front has finished connecting.
    ///   Nothing is asked of the text field then; the first `begin(field:)` starts on it.
    /// - Parameters:
    ///   - drawers: what the drawers show. Left out, they keep nothing and read nothing.
    ///   - macDraft: what the Mac has to continue. Left out, there is never anything.
    public init(
        bridge: any YapTextInputBridge,
        settings: YapKeyboardRuntimeSettings = .default,
        field: YapKeyboardFieldContext = YapKeyboardFieldContext(),
        language: String = "en_US",
        deferInitialSessionSync: Bool = false,
        drawers: YapKeyboardDrawerModel? = nil,
        macDraft: YapContinueFromMacModel? = nil
    ) {
        self.drawers = drawers ?? YapKeyboardDrawerModel(store: nil)
        self.macDraft = macDraft ?? YapContinueFromMacModel(store: nil)
        let checker = YapUITextCheckerAdapter()
        // Voice-only never spell checks: the system's checker is not even made for it.
        checker.isEnabled = settings.defaultToABC
        self.bridge = bridge
        self.checker = checker
        self.language = language
        self.settings = settings
        self.field = field
        self.isDeckActive = settings.defaultToABC
        self.feedback = YapKeyboardFeedbackController(settings: settings)
        let traits = Self.effectiveTraits(field.traits, settings: settings)
        self.coordinator = YapTypingSessionCoordinator(
            bridge: bridge,
            spellChecker: checker,
            traits: traits,
            language: language,
            now: Self.now()
        )
        self.policy = coordinator.policy
        self.lastDocumentID = deferInitialSessionSync ? nil : bridge.documentIdentifier
        coordinator.quickTypeMode = .deferred
        coordinator.personalModel = recentWriting
        coordinator.isDoubleSpacePeriodEnabled = settings.doubleSpacePeriod
        // However it closes, and at once when Privacy Lock goes on.
        self.drawers.$open.removeDuplicates().filter { $0 != .stickers }
            .sink { [stickerThumbnails] _ in stickerThumbnails.purge() }
            .store(in: &stickerPurges)
        self.drawers.$isPrivacyLocked.filter { $0 }
            .sink { [stickerThumbnails] _ in stickerThumbnails.purge() }
            .store(in: &stickerPurges)
    }

    /// The clock every call here uses: seconds since boot, the same one `UITouch.timestamp`
    /// is on.
    public static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    // MARK: State the deck reads

    public var shiftState: YapShiftState { coordinator.shiftState }
    public var isReturnEnabled: Bool { coordinator.isReturnEnabled }

    /// What the hitbox engine may lean on for the next touch-down.
    public var hitboxContext: YapAdaptiveHitboxContext {
        let traits = coordinator.traits
        guard settings.adaptiveHitboxes, coordinator.policy.allowsAdaptiveLanguageScoring else {
            var context = YapAdaptiveHitboxContext.geometricOnly
            context.keyboardType = field.keyboardType
            return context
        }
        return YapAdaptiveHitboxContext(
            keyboardType: field.keyboardType,
            isSecure: traits.isSecureTextEntry,
            isStrictASCII: traits.keyboardKind.isStrictASCII,
            autocorrectionEnabled: traits.autocorrectionEnabled,
            previousCharacter: coordinator.lastKnownCharacterBeforeCursor,
            wordState: wordState
        )
    }

    /// The deck measured itself, inside its own `layoutSubviews`.
    ///
    /// Nothing is published from in there. SwiftUI answers a `@Published` change by
    /// invalidating the bar's layout, and doing that from within the layout pass that
    /// measured it re-enters UIKit's layout: an exception in a host app, and the end of the
    /// process in a keyboard extension. So the measurement is kept, and published on the
    /// next turn of the run loop, once, and only when it differs from what is shown.
    func surfaceDidLayout(barHeight: CGFloat, width: CGFloat) {
        guard self.barHeight != barHeight || surfaceWidth != width else {
            pendingSurface = nil
            return
        }
        pendingSurface = (barHeight, width)
        guard !surfacePublishScheduled else { return }
        surfacePublishScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.surfacePublishScheduled = false
            guard let measured = self.pendingSurface else { return }
            self.pendingSurface = nil
            if self.barHeight != measured.barHeight { self.barHeight = measured.barHeight }
            if self.surfaceWidth != measured.width { self.surfaceWidth = measured.width }
        }
    }

    /// The same for the room the bar keeps at its ends: published on the next turn too.
    func surfaceInsetsDidChange(left: CGFloat, right: CGFloat) {
        let insets = UIEdgeInsets(top: 0, left: left, bottom: 0, right: right)
        pendingInsets = insets
        guard barInsets != insets else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let insets = self.pendingInsets, self.barInsets != insets else { return }
            self.barInsets = insets
        }
    }

    // MARK: Keys

    @discardableResult
    func character(_ base: String, isShiftChord: Bool, now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleCharacter(base, now: now, isShiftChord: isShiftChord), now: now)
    }

    @discardableResult
    func space(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleSpace(now: now), now: now)
    }

    @discardableResult
    func returnKey(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleReturn(now: now), now: now)
    }

    @discardableResult
    func backspaceDown(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceDown(now: now), now: now)
    }

    @discardableResult
    func backspaceRepeat(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceRepeat(now: now), now: now)
    }

    @discardableResult
    func backspaceUp(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceUp(now: now), now: now)
    }

    @discardableResult
    func shiftHoldBegan(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleShiftHoldBegan(now: now), now: now)
    }

    @discardableResult
    func shiftHoldEnded(now: TimeInterval) -> YapTypingResult {
        var result = coordinator.handleShiftHoldEnded(now: now)
        if !settings.enableCapsLock, result.shiftState == .capsLock {
            // With Caps Lock switched off a double tap is two single taps: on, then off.
            // The tap is dated well before now so a third quick tap starts again from one.
            result = coordinator.handleShiftTap(now: now - 10)
        }
        return finish(result, now: now)
    }

    @discardableResult
    func shiftHoldCancelled(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleShiftHoldCancelled(now: now), now: now)
    }

    /// - Parameter slides: the finger slid along Space, rather than holding it still.
    @discardableResult
    func trackpadBegan(now: TimeInterval, slides: Bool = false) -> YapTypingResult {
        finish(coordinator.handleTrackpadBegan(now: now, slides: slides), now: now)
    }

    // MARK: Delete swipe

    @discardableResult
    func backspaceSweepBegan(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepBegan(now: now), now: now)
    }

    @discardableResult
    func backspaceSweepDelete(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepDelete(now: now), now: now)
    }

    @discardableResult
    func backspaceSweepRestore(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepRestore(now: now), now: now)
    }

    @discardableResult
    func backspaceSweepEnded(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepEnded(now: now), now: now)
    }

    // MARK: Glide

    /// Whether a finger sliding from letter to letter types a word here: the user has it
    /// on, and the field is one where words are predicted at all. Never in a secure field,
    /// a web address, an email address or a keypad.
    var allowsGlide: Bool {
        settings.glideTyping && coordinator.policy.allowsPredictions
    }

    /// A finger slid from letter to letter and lifted. Reads its path as a word and types
    /// the likeliest; the bar offers the others. Returns `false` when the path reads as no
    /// word, and nothing was typed.
    @discardableResult
    func glide(points: [CGPoint], snapshot: YapKeyLayoutSnapshot, now: TimeInterval) -> Bool {
        guard allowsGlide, isDeckActive, let geometry = YapGlideKeyboardGeometry(snapshot: snapshot)
        else { return false }
        var decoder = decoder()
        // Words typed a moment ago that no list has: read afresh, there are never many.
        let own = recentWriting.frequentWords(limit: Self.maximumRecentWords)
            .filter { word in !decoder.lexicons.contains { $0.contains(word) } }
        if !own.isEmpty { decoder.lexicons.append(YapGlideLexicon(userWords: own)) }
        let candidates = decoder.decode(
            path: points, geometry: geometry, previousWord: coordinator.previousWordHint
        )
        guard !candidates.isEmpty else { return false }
        let result = finish(coordinator.handleGlide(candidates: candidates.map(\.word), now: now), now: now)
        return result.contains(.glideInserted)
    }

    /// The most words of the user's own that a swipe is read against beside the lists.
    private static let maximumRecentWords = 200

    /// Parses the word list ahead of the first glide, off the main thread: a few
    /// milliseconds, each time the keyboard comes up where words can be glided. Not
    /// carried out if the list was let go in the meantime.
    func warmGlide() {
        guard allowsGlide, isDeckActive else { return }
        let epoch = YapGlideLexicon.cacheEpoch
        scheduleGlideWarmUp {
            YapGlideLexicon.warmEnglish(ifNotPurgedSince: epoch)
        }
    }

    /// Where a warm-up is sent to be carried out: off the main thread. The tests put
    /// their own here, to hold one back until after whatever overtakes it.
    var scheduleGlideWarmUp: (@escaping @Sendable () -> Void) -> Void = { warmUp in
        DispatchQueue.global(qos: .userInitiated).async(execute: warmUp)
    }

    /// A finger has started to glide. With no decoder in hand (the first glide, or the
    /// first since the word list was let go) the list is read now, off the main thread.
    func glideBegan() {
        if glideDecoder == nil { warmGlide() }
    }

    /// Lets the glide decoder go: the user's own names and terms it was made with, and
    /// the parsed word list behind it. Both are made again by the next glide.
    func releaseGlide() {
        glideDecoder = nil
        YapGlideLexicon.purgeCache()
    }

    /// Whether a decoder is being kept. For the tests.
    var holdsGlideDecoder: Bool { glideDecoder != nil }

    /// The word list is only kept where a word can be glided. In a secure or restricted
    /// field, with Slide to Type off, or on the voice-only keyboard, it is let go, and it
    /// is read again when that changes back.
    ///
    /// It is let go there whether or not there is anything in hand. A warm-up asked for a
    /// moment ago may not have run yet, with nothing to show for it so far, and it is the
    /// purge that stops it: one skipped because there was nothing to free would leave
    /// that warm-up to read the list in a password field.
    private func syncGlideMemory() {
        if allowsGlide, isDeckActive {
            if glideDecoder == nil, !YapGlideLexicon.isEnglishCached { warmGlide() }
        } else {
            releaseGlide()
        }
    }

    private func decoder() -> YapGlideDecoder {
        if let glideDecoder { return glideDecoder }
        var lexicons = [YapGlideLexicon.english]
        // Contact names and the terms Yap has learned, written the way the user writes them.
        let own = YapGlideLexicon(userWords: coordinator.corrector.vocabularyTerms)
        if own.count > 0 { lexicons.append(own) }
        let decoder = YapGlideDecoder(lexicons: lexicons, personalization: recentWriting)
        glideDecoder = decoder
        return decoder
    }

    @discardableResult
    func trackpadMoved(deltaX: CGFloat, now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleTrackpadDelta(deltaX: Double(deltaX), now: now), now: now)
    }

    @discardableResult
    func trackpadEnded(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleTrackpadEnded(now: now), now: now)
    }

    /// The Mic key was tapped. The letters stay up: dictation is inline.
    func micTapped() {
        onMicTap?()
    }

    /// The Mic key has been held long enough: push-to-talk, with the letters still up.
    func micHoldBegan() {
        feedback.holdBegan()
        onMicHoldBegan?()
    }

    func micHoldEnded() {
        onMicHoldEnded?()
    }

    func micHoldCancelled() {
        onMicHoldCancelled?()
    }

    // MARK: Bar

    /// A QuickType slot was tapped. A bar that was computed for older text is ignored: its
    /// candidate belongs to a word that is no longer the one under the cursor.
    public func suggestionTapped(slot: Int) {
        guard displayedGeneration == coordinator.editGeneration else { return }
        // What is on the bar is what the tap is for, whoever put it there.
        guard quickType.slots.indices.contains(slot), quickType.slots[slot] == coordinator.quickType.slots[slot]
        else { return }
        feedback.barTap()
        let now = Self.now()
        finish(coordinator.handleSuggestionTap(slot: slot, now: now), now: now)
    }

    // MARK: Host

    /// The keyboard appeared, or the focused field changed. Starts a clean session.
    public func begin(field: YapKeyboardFieldContext) {
        update(field: field, forceNewDocument: true)
        macDraft.refresh()
        feedback.prepare()
    }

    /// `textDidChange` or `selectionDidChange`. A different document starts a clean
    /// session; otherwise the host is compared with what the keyboard typed.
    public func hostDidChange(field: YapKeyboardFieldContext) {
        update(field: field, forceNewDocument: false)
    }

    /// Text went in, or the cursor moved, by a path that is not one of the keys: a
    /// dictation, a snippet, the voice deck's Delete. Nothing remembered about the last
    /// key still holds.
    public func noteExternalEdit() {
        let now = Self.now()
        finish(coordinator.handleCursorMoved(now: now), now: now, isLocalEdit: false)
    }

    /// Nothing was typed for a while: one more look at what the host shows.
    func idle(now: TimeInterval) {
        finish(coordinator.handleIdle(now: now), now: now, isLocalEdit: false)
    }

    /// The keyboard is going away. Everything typed is forgotten.
    public func end() {
        newestGeneration.invalidate()
        requestedGeneration = nil
        displayedGeneration = nil
        wordState = .unknown
        releaseGlide()
        let result = coordinator.handleDisappear()
        recentWriting.resetAllLearnedData()
        checker.forget()
        drawers.close()
        macDraft.end()
        if !quickType.isEmpty || quickType.isSuppressed { quickType = .empty }
        onResult?(result, Self.now())
    }

    /// Memory is short: forget what was typed, and let the spell checker, the glide
    /// decoder and its word list go, and the stickers' pictures. The list is parsed again by
    /// the next glide.
    public func handleMemoryWarning() {
        end()
        stickerThumbnails.purge()
        checker.releaseChecker()
    }

    /// Initializes the system spell checker on the background QuickType serial queue so
    /// the first Space or punctuation press never stalls the main thread on cold init.
    /// Does nothing when the voice-only keyboard is active.
    public func prewarmSpellChecker() {
        guard isDeckActive,
              !coordinator.traits.isSecureTextEntry,
              settings.checkSpelling || settings.autoCorrection || settings.predictiveBar else {
            return
        }
        let checker = self.checker
        let language = self.language
        quickTypeQueue.async {
            checker.prewarm(language: language)
        }
    }

    /// The user's keyboard preferences, as they are now. Called when the keyboard appears,
    /// when Yap says they changed, and by the sandbox as each switch is flipped.
    ///
    /// The settings take effect at once: the next key press clicks, corrects and offers
    /// alternates as they say. A changed "Default Deck" brings that deck up, and "Reset
    /// Keyboard Dictionary" has the keyboard forget what it learned while it was open.
    ///
    /// - Parameter previous: what was applied last; `nil` when this session was built from
    ///   `preferences` a moment ago.
    public func apply(_ preferences: YapKeyboardPreferences, replacing previous: YapKeyboardPreferences?) {
        let update = YapKeyboardPreferenceUpdate.resolve(from: previous, to: preferences)
        if settings != update.settings {
            settings = update.settings
        }
        if let showsLetters = update.switchesToABC, isDeckActive != showsLetters {
            isDeckActive = showsLetters
        }
        if update.forgetsLearning {
            forgetLearning()
        }
    }

    /// "Reset Keyboard Dictionary": everything the typing engine picked up while this
    /// keyboard was open goes, and it starts on the field as if it had just appeared.
    public func forgetLearning() {
        end()
        update(field: field, forceNewDocument: true)
        macDraft.refresh()
        // The keyboard is still up: `end` let the word list go, and it is wanted again.
        syncGlideMemory()
    }

    public func updateSupplementaryLexicon(_ entries: [YapSupplementaryLexiconEntry]) {
        coordinator.updateSupplementaryLexicon(entries)
        glideDecoder = nil
        requestedGeneration = nil
        refreshQuickType()
    }

    public func updateLearnedCorrections(_ corrections: [YapLearnedCorrection]) {
        coordinator.updateLearnedCorrections(corrections)
        glideDecoder = nil
        requestedGeneration = nil
        refreshQuickType()
    }

    // MARK: Internals

    /// The field's traits with the user's settings laid over them. A setting only ever
    /// switches a behavior off.
    static func effectiveTraits(
        _ traits: YapTextFieldTraits,
        settings: YapKeyboardRuntimeSettings
    ) -> YapTextFieldTraits {
        var traits = traits
        if !settings.autoCorrection { traits.autocorrectionEnabled = false }
        if !settings.checkSpelling { traits.spellCheckingEnabled = false }
        if !settings.smartPunctuation {
            traits.smartQuotesEnabled = false
            traits.smartDashesEnabled = false
        }
        if !settings.autoCapitalization { traits.autocapitalizationKind = YapAutocapitalizationKind.none }
        return traits
    }

    /// The system spell checker is only for the letter keys. Voice-only never asks it
    /// anything, and lets go of one that was made while the letters were up.
    private func syncSpellChecker() {
        checker.isEnabled = isDeckActive
        if !isDeckActive {
            checker.releaseChecker()
        }
    }

    /// The system spell checker is loaded. Only ever true while the letter keys are up.
    public var hasLoadedSpellChecker: Bool {
        checker.hasLoadedChecker
    }

    private func applySettings() {
        feedback.settings = settings
        coordinator.isDoubleSpacePeriodEnabled = settings.doubleSpacePeriod
        let now = Self.now()
        let result = coordinator.handleTraitsChanged(
            Self.effectiveTraits(field.traits, settings: settings), now: now
        )
        onFieldChange?(false)
        requestedGeneration = nil
        finish(result, now: now, isLocalEdit: false)
        // Slide to Type may have been switched off, or on.
        syncGlideMemory()
    }

    private func update(field newField: YapKeyboardFieldContext, forceNewDocument: Bool) {
        let now = Self.now()
        let documentID = bridge.documentIdentifier
        let documentChanged = forceNewDocument || documentID != lastDocumentID
        lastDocumentID = documentID
        let fieldChanged = newField != field
        if fieldChanged { field = newField }
        if !newField.allowsDrawers { drawers.close() }
        // A field that did not say what it is may be a password's: nothing is offered there.
        macDraft.setField(newField.hasTraits ? newField.traits : nil)

        let traits = Self.effectiveTraits(newField.traits, settings: settings)
        if traits.isSecureTextEntry {
            newestGeneration.invalidate()
            checker.forget()
        }
        let result: YapTypingResult
        if documentChanged {
            result = coordinator.handleDocumentChanged(traits: traits, now: now)
        } else {
            if traits != coordinator.traits {
                coordinator.handleTraitsChanged(traits, now: now)
            }
            result = coordinator.handleHostCallback(now: now)
        }
        if fieldChanged || documentChanged {
            onFieldChange?(documentChanged)
        }
        finish(result, now: now, isLocalEdit: false)
    }

    /// Runs after every call into the coordinator: mirrors what changed, asks for a new
    /// bar, and tells the deck.
    @discardableResult
    private func finish(_ result: YapTypingResult, now: TimeInterval, isLocalEdit: Bool = true) -> YapTypingResult {
        if policy != coordinator.policy {
            policy = coordinator.policy
            // A field that became secure or restricted keeps no word list; one that
            // stopped being so reads it again.
            syncGlideMemory()
        }
        refreshQuickType()
        if isLocalEdit, result.events.contains(where: Self.changesText) {
            macDraft.passOver()
            onLocalEdit?()
        }
        onResult?(result, now)
        if result.needsReconcileRetry {
            scheduleReconcileRetry()
        }
        return result
    }

    private static func changesText(_ event: YapTypingResult.Event) -> Bool {
        switch event {
        case .inserted, .autocorrected, .textReplacementExpanded, .suggestionAccepted, .curlyQuote,
             .smartDash, .doubleSpacePeriod, .autoSpaceEaten, .deleted, .undidReplacement,
             .undidAutoPeriod, .undidSmartDash, .glideInserted, .glideReplaced, .undidGlide,
             .sweepDeleted, .sweepRestored, .sweepUndone:
            return true
        case .deferredBackspace, .backspaceStopped, .cursorMoved, .shiftChanged, .wiped, .ignored:
            return false
        }
    }

    /// The host is a callback behind: look again on the next turn of the run loop.
    private func scheduleReconcileRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            let now = Self.now()
            self.finish(self.coordinator.handleHostCallback(now: now), now: now, isLocalEdit: false)
        }
    }

    /// Asks the serial queue for the bar that goes with the text as it is now.
    ///
    /// The corrector is a value whose vocabulary is one shared, unchanging object: the
    /// queue's copy is a few words, however many names and terms it knows, and only the
    /// spell checker behind it is shared. A request for text that has since changed is
    /// skipped before it starts, and a result for it is refused when it comes back.
    ///
    /// A bar the typing engine pinned itself (a swiped word's alternates, the Undo pill
    /// after a Delete swipe) is shown at once and nothing is worked out in its place: it
    /// is there with the predictive bar switched off, too.
    private func refreshQuickType() {
        if isDeckActive, let pinned = coordinator.pinnedQuickType {
            let generation = coordinator.editGeneration
            newestGeneration.set(generation)
            requestedGeneration = generation
            displayedGeneration = generation
            if quickType != pinned { quickType = pinned }
            if wordState != .unknown {
                wordState = .unknown
                onHitboxContextChange?()
            }
            return
        }
        guard settings.predictiveBar, isDeckActive, let request = coordinator.quickTypeRequest else {
            newestGeneration.invalidate()
            requestedGeneration = nil
            displayedGeneration = nil
            let idle: YapQuickTypeBarState = coordinator.policy.allowsPredictions ? .empty : .suppressed
            if quickType != idle { quickType = idle }
            if wordState != .unknown {
                wordState = .unknown
                onHitboxContextChange?()
            }
            return
        }
        let generation = coordinator.editGeneration
        guard generation != requestedGeneration else { return }
        requestedGeneration = generation
        newestGeneration.set(generation)

        let job = YapQuickTypeJob(corrector: coordinator.corrector, request: request)
        let newest = newestGeneration
        quickTypeQueue.async { [weak self] in
            guard newest.isCurrent(generation) else { return }
            let state = job.corrector.barState(in: job.request)
            var word = YapHitboxWordState.unknown
            if let token = YapKeyboardCorrectorEngine.trailingToken(in: job.request.contextBefore) {
                word = job.corrector.isKnownWord(token.text) ? .completeValidWord : .incompletePrefix
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.publish(state, wordState: word, generation: generation)
                }
            }
        }
    }

    private func publish(_ state: YapQuickTypeBarState, wordState word: YapHitboxWordState, generation: UInt64) {
        guard coordinator.publishQuickType(state, forGeneration: generation) else { return }
        displayedGeneration = generation
        // What the coordinator kept: its own bar, if it has pinned one meanwhile.
        let state = coordinator.quickType
        if quickType != state { quickType = state }
        if wordState != word {
            wordState = word
            onHitboxContextChange?()
        }
    }
}

/// One bar to work out, handed to the QuickType queue.
///
/// Safe to send across: the corrector is a value whose tables are one immutable object
/// shared by reference, so making a job copies nothing, and the other reference inside,
/// the spell checker, lets a single caller in at a time.
private struct YapQuickTypeJob: @unchecked Sendable {
    let corrector: YapKeyboardCorrectorEngine
    let request: YapCorrectorContext
}

/// The newest text generation a QuickType bar has been asked for, readable from the queue
/// that computes it.
private final class YapGenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64?

    func set(_ generation: UInt64) {
        lock.lock()
        value = generation
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        value = nil
        lock.unlock()
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value == generation
    }
}
