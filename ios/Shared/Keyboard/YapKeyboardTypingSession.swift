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
    /// The field's `textContentType`, for telling kinds of field apart.
    public var contentType: String?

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

    /// Whether a dictation may go in here. Only where this is `.ordinary`.
    public var sensitivity: YapFieldSensitivity {
        YapFieldSensitivity(traits: traits, contentType: contentType, saysAll: hasTraits)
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
        // Read each optional proxy trait once: `textDidChange` runs on every keystroke and
        // each property access on `UITextDocumentProxy` crosses IPC to the host process.
        let rawKeyboardType = inputTraits.keyboardType
        let rawContentType = inputTraits.textContentType
        let rawSecure = inputTraits.isSecureTextEntry
        let keyboardRawValue = (rawKeyboardType ?? .default).rawValue
        let contentType = rawContentType.flatMap { $0 }?.rawValue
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
                isSecureTextEntry: rawSecure ?? false,
                isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType(contentType),
                enablesReturnKeyAutomatically: inputTraits.enablesReturnKeyAutomatically ?? false
            ),
            showsGlobe: needsInputModeSwitchKey,
            showsMic: showsMic
        )
        self.contentType = contentType
        // The outer optional of the content type: a field that has none still answers.
        hasTraits = rawSecure != nil
            && rawKeyboardType != nil
            && rawContentType != nil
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
    /// The selected text currently reported by the host (cleared in restricted fields and under Privacy Lock).
    @Published public private(set) var selectedText: String?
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
            syncFollowUps()
            // Nor is a sentence finished where none is typed.
            if isDeckActive { loadSentences() }
            refreshSentences()
        }
    }
    /// The bar offers whole sentences in place of words. A swipe along it goes from one to the
    /// other. It goes off by itself wherever no sentence may be offered.
    @Published public var isSentenceMode = false {
        didSet {
            guard isSentenceMode != oldValue else { return }
            refreshSentences(always: true)
        }
    }
    /// What may go in at the cursor, likeliest first. Empty but in `isSentenceMode`.
    @Published public private(set) var sentenceCandidates: [YapSentenceCandidate] = []
    /// Which of them the bar shows.
    @Published public var sentenceIndex = 0
    /// Height of the accessory bar the deck is laid out under.
    @Published public private(set) var barHeight: CGFloat = YapCore.YapKeyboardMetrics.portraitAccessoryBarHeight
    /// What the bar keeps clear of at its two ends: the sensor housing and the rounded
    /// corners of an iPhone on its side, as the keys do. Nothing in portrait.
    @Published public private(set) var barInsets: UIEdgeInsets = .zero
    /// Width of the keyboard, from the deck's own bounds.
    @Published public private(set) var surfaceWidth: CGFloat = 0
    /// The letter keys are folded into Reed's one row. Only `YapReedController` changes it.
    @Published public private(set) var isReed = false
    /// Exact is on: nothing typed here is guessed at. Said to those who use Reed.
    @Published public private(set) var showsExactLamp = false
    /// Reed's Loupe is spread over the whole of the bar.
    @Published public private(set) var isLoupeOpen = false
    /// Which part of the bar is the microphone's, in the keyboard's points: a pull that starts
    /// there is a finger holding it to talk.
    public var barMicFrame: CGRect = .null
    /// Which part of it is the emoji key: a finger held there rolls out the favourites.
    public var barEmojiFrame: CGRect = .null
    /// A finger is held on it, or has only just lifted: that was no tap.
    public var isEmojiKeyHeld = false
    /// How loud the voice is, 0 to 1. Not published: only the keys' own lights go by it.
    public var voiceLevel: Double = 0 {
        didSet { if voiceLevel != oldValue { onVoiceLevelChange?() } }
    }
    /// The SwiftUI bar has something to say while Reed is up, whose own bar makes way.
    public var yieldsReedBar = false {
        didSet { if yieldsReedBar != oldValue { onReedBarYield?(yieldsReedBar) } }
    }
    /// The system is dark, for a field that asks for neither. The deck sees it first.
    var systemIsDark = false

    /// What the voice key is doing, for the Mic keycap on the letter deck. Not published:
    /// the bar is handed the phase by its host, and only the deck needs telling here.
    public var voicePhase: YapKeyboardVoicePhase = .needsWake {
        didSet {
            guard voicePhase != oldValue else { return }
            if voicePhase == .connecting { studio.dictationBegan() }
            // What is said goes into the text, and so do the keys again.
            if voicePhase.isCapturing { endTypingElsewhere() }
            syncSoundConditions()
            onVoicePhaseChange?()
        }
    }
    /// What the keyboard goes by in this field: what the user chose, and what the field's
    /// profile changes of it.
    @Published public var settings: YapKeyboardRuntimeSettings {
        didSet {
            guard settings != oldValue else { return }
            if !isAdaptingToField { chosenSettings = settings }
            applySettings()
        }
    }
    /// What the user chose, whatever the field.
    private var chosenSettings: YapKeyboardRuntimeSettings
    private var isAdaptingToField = false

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
    /// Between the typing engine and the field: where the keys type when an emoji is looked for.
    private let searchBridge: YapEmojiSearchBridge
    private var searchEnd: AnyCancellable?
    /// The same for a line that is written for a note.
    private let noteBridge: YapNoteBridge
    private var jottingEnd: AnyCancellable?
    /// "Continue from Mac" in the bar.
    public let macDraft: YapContinueFromMacModel
    /// What was copied, or was sent here from Yap. It has one place on the bar with the draft
    /// from the Mac: `incomingChip`.
    public let incoming: YapIncomingChipModel
    /// What the words are suited to in this field. Nothing on the keyboard shows it.
    public private(set) var fieldPlan: YapFieldLexiconPlan
    /// The names and addresses the bar offers in a field for an address, by slot.
    private var fieldCompletions: [YapFieldCompletion?] = []
    private var systemLexicon: [YapSupplementaryLexiconEntry] = []
    private var learnedCorrections: [YapLearnedCorrection] = []
    private var addressLexicon: YapAddressLexicon?
    private var meetingTermsLoadedAt: TimeInterval = -.infinity
    private var meetingTermLoads = 0
    private static let meetingTermsInterval: TimeInterval = 20
    /// Reed, the one-row keyboard.
    public let reed: YapReedController
    /// What the Customization Studio lets the user set.
    public let studio: YapKeyboardStudio
    /// Silent & Fast Typing.
    public let silent: YapSilentTypingCoordinator
    /// What to say next, right after a message was sent.
    public let followUps: YapFollowUpModel
    /// Tells it what the keys, and everything else that types by way of them, put in the field.
    let followUpBridge: YapFollowUpBridge
    private let checker: YapUITextCheckerAdapter
    let language: String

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

    /// The user typed on while words that could still change were in the field. They stayed.
    public var onInkLeft: ((String) -> Void)?
    /// The cursor went to another field while such words were in the last one.
    public var onInkLeftBehind: (() -> Void)?

    /// The deck's hooks: a result to mirror, and a field or setting that changed the layout.
    var onResult: ((YapTypingResult, TimeInterval) -> Void)?
    var onFieldChange: ((_ documentChanged: Bool) -> Void)?
    var onHitboxContextChange: (() -> Void)?
    var onVoicePhaseChange: (() -> Void)?
    var onVoiceLevelChange: (() -> Void)?
    var onReedBarYield: ((Bool) -> Void)?
    /// A word was swiped: where its letters are, for the trail to show.
    var onGlideRead: (([YapGlideLetterAnchor]) -> Void)?

    // MARK: QuickType plumbing

    private let quickTypeQueue = DispatchQueue(label: "app.yap.keyboard.quicktype", qos: .userInteractive)
    private let newestGeneration = YapGenerationBox()
    private var requestedGeneration: UInt64?
    private var displayedGeneration: UInt64?
    private var wordState = YapHitboxWordState.unknown
    private var predictedNextLetters: YapNextLetterDistribution?
    /// The glide decoder, with the user's own names and terms beside the language's
    /// words. Made the first time a finger glides, and again when the vocabulary changes.
    private var glideDecoder: YapGlideDecoder?
    /// What the user has typed since the keyboard came up: the words they use, which
    /// follow which, and which swipes they put right. It tips close calls between swiped
    /// words, and a word typed twice can be swiped. In memory only: it has no file, and
    /// `end()` empties it with everything else that was typed.
    let recentWriting = YapPersonalKeyboardModel(
        storageURL: nil,
        limits: YapPersonalKeyboardModel.Limits(
            unigrams: 1_000, bigrams: 2_000, trigrams: 500, swipeCorrections: 64, refusals: 64, emoji: 16
        )
    )
    /// What finishes sentences: the ones written here before, Ambient's and Yap's own. Unlike
    /// `recentWriting` it is kept, with `keepsakes`, and `end()` saves it. Nothing is read as it
    /// is made: `loadSentences` does that, off the main thread, when the keyboard comes up.
    let sentenceEngine: YapSentencePredictionEngine
    private let sentenceStore: YapSharedStore?
    private let sentenceQueue = DispatchQueue(label: "app.yap.keyboard.sentences.load", qos: .userInitiated)
    /// Goes up with each load, so that the answer of an older one is dropped.
    private var sentenceLoads = 0
    /// Monotonic uptime of the last sentence/Ambient store read, so rapid field switches do not
    /// repeatedly decode multi-megabyte JSON files inside the keyboard extension's memory ceiling.
    private var lastSentenceLoadAt: TimeInterval = -.infinity
    private static let sentenceReloadMinimumInterval: TimeInterval = 30
    /// What `sentenceCandidates` was worked out for.
    private var sentencePlace: SentencePlace?

    private struct SentencePlace: Equatable {
        var generation: UInt64
        var shift: YapShiftState
    }

    /// Privacy Lock: nothing typed is noted, not even for as long as the keyboard is up, and
    /// what was noted before it went on is forgotten.
    ///
    /// It also closes a clipboard or sticker drawer, and takes the text from the Mac off the
    /// bar.
    ///
    /// It counts as on as long as nobody knows: see `awaitPrivacyLock()`.
    public var isPrivacyLocked: Bool {
        get { recentWriting.isPrivacyLocked }
        set {
            let wasAwaited = awaitsPrivacyLock
            awaitsPrivacyLock = false
            // These have their own idea of whether it is on, and take it again at no cost.
            drawers.setPrivacyLocked(newValue)
            macDraft.setPrivacyLocked(newValue)
            incoming.setPrivacyLocked(newValue)
            followUps.setPrivacyLocked(newValue)
            guard recentWriting.isPrivacyLocked != newValue || wasAwaited else { return }
            if newValue {
                // Before anything is forgotten: the mark comes off the words in the field.
                leaveInk()
                dropLexicons()
            }
            recentWriting.isPrivacyLocked = newValue
            coordinator.isPrivacyLocked = newValue
            // One that was only waited for has let go of none of its sentences.
            let hasSentences = wasAwaited && !sentenceEngine.isPrivacyLocked
            sentenceEngine.isPrivacyLocked = newValue
            syncFaultLines()
            // On, the bar is back to words at once. Off, what was saved is read again.
            refreshSentences(always: true)
            if !newValue, isDeckActive || !wasAwaited { loadSentences(force: !hasSentences) }
            if newValue {
                studio.forgetPrivateContent()
                reed.forgetWhatWasSaid()
            }
            silent.gateMayHaveChanged()
            resolveFieldProfile()
            if wasAwaited, !newValue {
                // `begin` could not read these yet.
                reed.loadTouchModel()
                if settings.customization.commandBar.isOn(.clipboardPeek) { studio.reload() }
            }
            if newValue {
                // The bar may be showing words that were just forgotten, a swipe's
                // alternates among them. It is emptied now, not when the next one is ready.
                coordinator.forgetSuggestions()
                newestGeneration.invalidate()
                displayedGeneration = nil
                if selectedText != nil { selectedText = nil }
                if quickType != coordinator.quickType { quickType = coordinator.quickType }
                if wordState != .unknown || predictedNextLetters != nil {
                    wordState = .unknown
                    predictedNextLetters = nil
                }
                onHitboxContextChange?()
            } else {
                onHitboxContextChange?()
            }
            // A bar that was never asked for needs no other in its place, and the text
            // field is not to be asked yet.
            guard requestedGeneration != nil else { return }
            requestedGeneration = nil
            refreshQuickType()
        }
    }

    /// Nobody has read yet whether Privacy Lock is on.
    private var awaitsPrivacyLock = false

    /// The keyboard goes away, or is back and has not read the settings yet. Until `isPrivacyLocked`
    /// is set, Privacy Lock counts as on: nothing is looked for on the clipboard, from Yap or from
    /// the Mac, and nothing is learned or offered of what was.
    ///
    /// It may well be off, so nothing is lost for it, as it is once the lock is known to be on: what
    /// Yap left for the keyboard stays there, and what `end()` has just handed over is still saved.
    /// The drawers are not told: they read the lock themselves each time.
    public func awaitPrivacyLock() {
        awaitsPrivacyLock = true
        macDraft.setPrivacyLocked(true)
        incoming.setPrivacyLocked(true, isKnown: false)
        followUps.setPrivacyLocked(true, isKnown: false)
        guard !recentWriting.isPrivacyLocked else { return }
        leaveInk()
        dropLexicons()
        recentWriting.isPrivacyLocked = true
        coordinator.isPrivacyLocked = true
        if wordState != .unknown || predictedNextLetters != nil {
            wordState = .unknown
            predictedNextLetters = nil
        }
        onHitboxContextChange?()
        silent.gateMayHaveChanged()
        syncFaultLines()
        refreshSentences(always: true)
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
    ///   - incoming: what was copied or sent from Yap. Left out, there is never anything.
    ///   - keepsakes: where Reed's touch model, the keys' wear, the sentences and what is
    ///     remembered of kinds of field are kept. Left out, they last as long as the session.
    ///   - followUpWorker: runs what follow-ups do on the disk. An extension with `keepsakes` needs
    ///     one that iOS lets finish.
    ///   - sandboxStore: for the keyboard drawn in Yap, which keeps none of those: where Silent &
    ///     Fast Typing finds out about Privacy Lock, and has the Pocket and the user's stubs from.
    public init(
        bridge: any YapTextInputBridge,
        settings: YapKeyboardRuntimeSettings = .default,
        field: YapKeyboardFieldContext = YapKeyboardFieldContext(),
        language: String = "en_US",
        deferInitialSessionSync: Bool = false,
        drawers: YapKeyboardDrawerModel? = nil,
        macDraft: YapContinueFromMacModel? = nil,
        incoming: YapIncomingChipModel? = nil,
        keepsakes: YapSharedStore? = nil,
        followUpWorker: YapFollowUpModel.Worker? = nil,
        sandboxStore: YapSharedStore? = nil
    ) {
        self.drawers = drawers ?? YapKeyboardDrawerModel(store: nil)
        self.macDraft = macDraft ?? YapContinueFromMacModel(store: nil)
        self.incoming = incoming ?? YapIncomingChipModel(store: nil)
        let checker = YapUITextCheckerAdapter()
        // Voice-only never spell checks: the system's checker is not even made for it.
        checker.isEnabled = settings.defaultToABC
        // Between the typing engine and the field, for the Studio's tape.
        let followUps = YapFollowUpModel(
            // The one drawn in Yap learns for as long as it is there, and keeps nothing.
            store: keepsakes?.makeFollowUpStore() ?? YapFollowUpStore(storageURL: nil) {
                sandboxStore?.isPrivacyLockConfirmedOff() == true
            },
            worker: followUpWorker, clock: Self.now
        )
        self.followUps = followUps
        let followUpBridge = YapFollowUpBridge(bridge, model: followUps)
        self.followUpBridge = followUpBridge
        let taped = YapTapingBridge(followUpBridge)
        let searchBridge = YapEmojiSearchBridge(taped)
        self.searchBridge = searchBridge
        let noteBridge = YapNoteBridge(searchBridge)
        self.noteBridge = noteBridge
        self.bridge = noteBridge
        self.reed = YapReedController(store: keepsakes)
        self.studio = YapKeyboardStudio(store: keepsakes, bridge: taped)
        self.silent = YapSilentTypingCoordinator(store: keepsakes ?? sandboxStore, isSandbox: sandboxStore != nil)
        self.checker = checker
        self.language = language
        self.sentenceStore = keepsakes
        self.sentenceEngine = keepsakes?.makeUnloadedSentencePredictionEngine(
            useAmbientContextForPredictions: settings.useAmbientContextForPredictions
        ) ?? YapSentencePredictionEngine(
            storageURL: nil, useAmbientContextForPredictions: settings.useAmbientContextForPredictions
        )
        self.settings = settings
        self.chosenSettings = settings
        self.field = field
        self.isDeckActive = settings.defaultToABC
        self.feedback = YapKeyboardFeedbackController(settings: settings)
        let plan = YapFieldLexiconPlan(
            traits: field.traits, returnKeyType: field.returnKeyType, contentType: field.contentType
        )
        self.fieldPlan = plan
        let traits = plan.applied(to: Self.effectiveTraits(field.traits, settings: settings))
        self.coordinator = YapTypingSessionCoordinator(
            bridge: noteBridge,
            spellChecker: checker,
            traits: traits,
            language: language,
            now: Self.now()
        )
        self.policy = coordinator.policy
        self.lastDocumentID = deferInitialSessionSync ? nil : bridge.documentIdentifier
        coordinator.quickTypeMode = .deferred
        coordinator.personalModel = recentWriting
        // It is handed `recentWriting` too, for sentences put together from the user's own words.
        coordinator.sentenceEngine = sentenceEngine
        coordinator.isDoubleSpacePeriodEnabled = settings.doubleSpacePeriod
        syncFaultLines()
        coordinator.onInkLeft = { [weak self] words in
            guard let self else { return }
            self.studio.noteDictation(words)
            self.onInkLeft?(words)
        }
        coordinator.onInkLeftBehind = { [weak self] in self?.onInkLeftBehind?() }
        followUps.lookAgain = { [weak self] in
            guard let self else { return }
            // Of the field itself, whatever the keys type into just now.
            self.followUps.looked(self.followUpBridge.look)
        }
        followUps.shape = { [weak self] chip in
            // The user's own is as they wrote it.
            chip.source.isPersonal ? chip.text : self?.coordinator.shapedOpening(chip.text) ?? chip.text
        }
        reed.session = self
        studio.session = self
        syncLetterKeys(nil)
        reed.settingsDidChange(settings)
        studio.settingsDidChange()
        silent.session = self
        searchBridge.onChange = { [weak self] query in self?.drawers.search(for: query) }
        // However it ends: a drawer opens, the keyboard goes, or the letters do.
        searchEnd = self.drawers.$searchQuery.filter { $0 == nil }
            .sink { [weak self] _ in self?.emojiSearchEnded() }
        noteBridge.onChange = { [weak self] before, after in self?.drawers.notes.type(before: before, after: after) }
        noteBridge.onReturn = { [weak self] in self?.drawers.notes.nextLine() }
        // The same: the card is back, the keyboard goes, or Privacy Lock comes on.
        jottingEnd = self.drawers.notes.$draft.filter { $0 == nil }
            .sink { [weak self] _ in self?.jottingEnded() }
        self.drawers.setField(field.sensitivity)
        // One thing in the keys' place at a time.
        self.drawers.$open.filter { $0 != nil }.sink { [weak self] _ in self?.silent.show(nil) }.store(in: &stickerPurges)
        // However it closes, and at once when Privacy Lock goes on or storage is revoked. Keep
        // thumbnails while either Stickers or Emoji (which displays recent stickers and the inline
        // Stickers tab) is open and unlocked; cancel in-flight loads when switching between them.
        Publishers.CombineLatest3(self.drawers.$open, self.drawers.$isPrivacyLocked, self.drawers.$hasStorage)
            .map { open, locked, hasStorage in !locked && hasStorage && (open == .stickers || open == .emoji) }
            .removeDuplicates()
            .filter { !$0 }
            .sink { [stickerThumbnails] _ in stickerThumbnails.purge() }
            .store(in: &stickerPurges)
        self.drawers.$open
            .removeDuplicates()
            .dropFirst()
            .sink { [stickerThumbnails] _ in stickerThumbnails.cancelPending() }
            .store(in: &stickerPurges)
        self.drawers.$isPrivacyLocked.filter { $0 }
            .sink { [stickerThumbnails] _ in stickerThumbnails.purge() }
            .store(in: &stickerPurges)
    }

    /// The clock every call here uses: the one `UITouch.timestamp` is on, seconds since boot
    /// less the time asleep. A deadline is worked out from a touch and waited for on this, so
    /// the two may never be on different clocks.
    public nonisolated static func now() -> TimeInterval {
        CACurrentMediaTime()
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
        let isCurrentGeneration = displayedGeneration == coordinator.editGeneration && !isPrivacyLocked
        let activeWordState: YapHitboxWordState = isCurrentGeneration ? wordState : .unknown
        let activeNextLetters: YapNextLetterDistribution? = isCurrentGeneration ? predictedNextLetters : nil
        return YapAdaptiveHitboxContext(
            keyboardType: field.keyboardType,
            isSecure: traits.isSecureTextEntry,
            isStrictASCII: traits.keyboardKind.isStrictASCII,
            autocorrectionEnabled: traits.autocorrectionEnabled,
            previousCharacter: coordinator.lastKnownCharacterBeforeCursor,
            wordPrefix: coordinator.lastKnownWordPrefixBeforeCursor,
            nextLetters: activeNextLetters,
            wordState: activeWordState,
            thumbDrift: isPrivacyLocked ? .neutral : (coordinator.personalModel?.thumbDrift ?? .neutral)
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
    func character(
        _ base: String,
        isShiftChord: Bool,
        touchDrift: YapThumbDrift? = nil,
        now: TimeInterval
    ) -> YapTypingResult {
        if !isTypingElsewhere { studio.openNote() }
        let result = coordinator.handleCharacter(base, now: now, isShiftChord: isShiftChord)
        if !isPrivacyLocked, let touchDrift, base.count == 1, let letter = base.first, letter.isLetter {
            coordinator.noteTouch(touchDrift, for: letter)
        }
        return finish(result, now: now)
    }

    @discardableResult
    func space(now: TimeInterval) -> YapTypingResult {
        // A search does not begin with one.
        if drawers.searchQuery?.isEmpty == true {
            return finish(coordinator.handleHostCallback(now: now), now: now, isLocalEdit: false)
        }
        return finish(coordinator.handleSpace(now: now), now: now)
    }

    @discardableResult
    func returnKey(now: TimeInterval) -> YapTypingResult {
        if isSearchingEmoji {
            // The best of what was found, and straight back to typing.
            if let best = drawers.searchQuery?.isEmpty == false ? drawers.searchResults.first : nil {
                typeEmoji(best)
                endEmojiSearch()
            }
            return finish(coordinator.handleHostCallback(now: now), now: now, isLocalEdit: false)
        }
        if isJotting { return returnInJotting(now: now) }
        // In a list of notes Return begins the next one.
        if studio.returnInNotes() { return finish(coordinator.handleHostCallback(now: now), now: now, isLocalEdit: false) }
        return finish(coordinator.handleReturn(now: now), now: now)
    }

    /// Changes the selected text in place.
    @discardableResult
    func editSelection(_ edit: YapSelectionEdit) -> YapTypingResult {
        let now = Self.now()
        return finish(coordinator.handleSelectionEdit(edit, now: now), now: now)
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

    // MARK: Reed

    /// A word was tapped out on Reed.
    @discardableResult
    func reedWord(_ candidates: [String], now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleReed(candidates: candidates, now: now), now: now)
    }

    @discardableResult
    func reedPeriod(now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleReedPeriod(now: now), now: now)
    }

    /// A flick up on Reed: Shift, pressed and let go.
    @discardableResult
    func shiftTap(now: TimeInterval) -> YapTypingResult {
        var result = coordinator.handleShiftTap(now: now)
        if !settings.enableCapsLock, result.shiftState == .capsLock {
            result = coordinator.handleShiftTap(now: now - 10)
        }
        return finish(result, now: now)
    }

    /// What Reed says of itself, for the bar.
    func reedDidChange(isReed: Bool, showsExactLamp: Bool, isLoupeOpen: Bool) {
        if self.isLoupeOpen != isLoupeOpen { self.isLoupeOpen = isLoupeOpen }
        if self.isReed != isReed {
            self.isReed = isReed
            syncFollowUps()
            // Reed has a bar of its own, with no sentences on it.
            refreshSentences()
        }
        if self.showsExactLamp != showsExactLamp { self.showsExactLamp = showsExactLamp }
    }

    /// - Parameter slides: the finger slid along Space, rather than holding it still.
    @discardableResult
    func trackpadBegan(now: TimeInterval, slides: Bool = false) -> YapTypingResult {
        finish(coordinator.handleTrackpadBegan(now: now, slides: slides), now: now)
    }

    // MARK: Hold-Space canvas

    /// Whether what is in this field may be drawn anywhere but in the field: never a password, a
    /// code, a card or a telephone number.
    var hidesFieldText: Bool {
        !coordinator.policy.allowsShadowBuffer || coordinator.isSensitiveContent
    }

    /// The text round the cursor, for the Lens. `.hidden` in a private field.
    var holdSpaceSnapshot: YapHoldSpaceSnapshot { coordinator.holdSpaceSnapshot }

    func refreshHoldSpaceSnapshot() -> YapHoldSpaceSnapshot { coordinator.refreshHoldSpaceSnapshot() }

    @discardableResult
    func holdSpaceMoved(graphemes: Int, now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleHoldSpaceMove(graphemes: graphemes, now: now), now: now)
    }

    @discardableResult
    func holdSpaceEdit(_ plan: YapHoldSpaceEditPlan, now: TimeInterval) -> YapTypingResult {
        finish(coordinator.handleHoldSpaceEdit(plan, now: now), now: now)
    }

    // MARK: Silent & Fast Typing

    /// What a lane wrote goes in. `.ignored` when the text is not what it was written for.
    @discardableResult
    func silentEdit(_ edit: YapSilentEdit) -> YapTypingResult {
        leaveInk()
        let now = Self.now()
        return finish(coordinator.handleSilentEdit(edit, now: now), now: now)
    }

    /// Autocorrect leaves this word alone, because it is short for something.
    public func isProtectedToken(_ word: String) -> Bool {
        coordinator.tokenGuard?.protects(word) ?? false
    }

    /// The deck looks again at which gestures are whose.
    func silentLanesDidChange() { onFieldChange?(false) }

    /// Doubtful words are only remembered for the Lens, and never under Privacy Lock.
    private func syncFaultLines() {
        let tracks = settings.holdSpaceLens && settings.spacebarTrackpad && !isPrivacyLocked
        if coordinator.tracksFaultLines != tracks { coordinator.tracksFaultLines = tracks }
    }

    // MARK: Emoji

    /// The letter keys look for an emoji, and type nothing into the text.
    public var isSearchingEmoji: Bool { searchBridge.isSearching }

    /// Whether there are letter keys to look for one with.
    public var canSearchEmoji: Bool { isDeckActive && !isReed && field.allowsDrawers }

    /// From the emoji drawer back to the letters, which type into the search from here on.
    public func beginEmojiSearch() {
        guard canSearchEmoji, !isSearchingEmoji, drawers.open == .emoji else { return }
        leaveInk()
        isSentenceMode = false
        searchBridge.begin()
        // A document of its own, in which nothing is learned, predicted or remembered.
        let now = Self.now()
        finish(coordinator.handleDocumentChanged(traits: YapEmojiSearchBridge.traits, now: now), now: now, isLocalEdit: false)
        drawers.beginSearch()
        silent.gateMayHaveChanged()
    }

    /// The keys type into the text again.
    public func endEmojiSearch() {
        if isSearchingEmoji { drawers.close() }
    }

    private func emojiSearchEnded() {
        guard isSearchingEmoji else { return }
        searchBridge.end()
        let now = Self.now()
        let result = coordinator.handleDocumentChanged(traits: traitsInField(field.traits), now: now)
        handBackLexicons()
        silent.gateMayHaveChanged()
        onFieldChange?(false)
        finish(result, now: now, isLocalEdit: false)
    }

    /// The typing engine let go of the names for the search, as in any field where nothing is
    /// learned.
    private func handBackLexicons() {
        guard mayHoldLexicons, holdsLexicons else { return }
        coordinator.updateSupplementaryLexicon(systemLexicon)
        coordinator.updateLearnedCorrections(learnedCorrections)
        glideDecoder = nil
        requestedGeneration = nil
    }

    // MARK: Writing in a Note

    /// The letter keys write a line for a note, and nothing into the text.
    public var isJotting: Bool { noteBridge.isWriting }

    /// Whether there are letter keys to write one with.
    public var canJot: Bool { isDeckActive && !isReed && drawers.offersNotes }

    /// The letters type somewhere other than the field: an emoji is looked for, or a line goes in
    /// a note. Nothing the keyboard does for the text in the field is done for that.
    public var isTypingElsewhere: Bool { isSearchingEmoji || isJotting }

    /// They type into the text again. What was written for a note is in it.
    public func endTypingElsewhere() {
        endEmojiSearch()
        if isJotting { drawers.close() }
    }

    /// From the note card back to the letters, which write in the note from here on.
    public func beginJotting() {
        guard canJot, !isTypingElsewhere, drawers.open == .notes else { return }
        leaveInk()
        drawers.beginJotting()
        guard drawers.notes.draft != nil else { return }
        isSentenceMode = false
        noteBridge.begin()
        // A document of its own. The last field's words are learned as such, and then there is
        // nobody to learn: what is written in a note is in the note and nowhere else.
        let now = Self.now()
        let result = coordinator.handleDocumentChanged(traits: traitsInField(field.traits), now: now)
        coordinator.personalModel = nil
        coordinator.sentenceEngine = nil
        silent.gateMayHaveChanged()
        onFieldChange?(false)
        finish(result, now: now, isLocalEdit: false)
    }

    /// The line is written down, and the note is there again.
    public func endJotting() {
        if isJotting { drawers.endJotting() }
    }

    private func jottingEnded() {
        guard isJotting else { return }
        noteBridge.end()
        let now = Self.now()
        let result = coordinator.handleDocumentChanged(traits: traitsInField(field.traits), now: now)
        learnAgain()
        silent.gateMayHaveChanged()
        onFieldChange?(false)
        finish(result, now: now, isLocalEdit: false)
    }

    /// Only once the typing engine has let go of what was written in the note.
    private func learnAgain() {
        coordinator.personalModel = recentWriting
        coordinator.sentenceEngine = sentenceEngine
    }

    /// Return writes the line down and begins the next one. With nothing on it, that was all.
    private func returnInJotting(now: TimeInterval) -> YapTypingResult {
        guard drawers.notes.draft?.isBlank == false else {
            endJotting()
            return finish(coordinator.handleHostCallback(now: now), now: now, isLocalEdit: false)
        }
        // By way of the typing engine: the last word is put right as in any other text.
        finish(coordinator.handleReturn(now: now), now: now)
        return finish(
            coordinator.handleDocumentChanged(traits: traitsInField(field.traits), now: now), now: now, isLocalEdit: false
        )
    }

    /// An emoji off the ribbon, or one that was found: into the text, whatever the keys type into.
    func typeEmoji(_ emoji: YapEmoji) {
        guard field.allowsDrawers else { return }
        let text = drawers.text(for: emoji)
        studio.insert(text)
        drawers.picked(text)
    }

    /// The key for the drawers was tapped: opens the one used last, or puts the letters back.
    public func toggleDrawer() {
        drawers.toggle()
        // The one used last may have been put away in the Studio since.
        let tabs = drawers.tabs(settings.customization.commandBar.drawerTabs)
        if let open = drawers.open, !tabs.contains(open), let first = tabs.first { drawers.show(first) }
    }

    // MARK: Delete swipe

    /// - Parameter isRelative: the steps are the finger's travel, as the letter deck has them.
    @discardableResult
    func backspaceSweepBegan(now: TimeInterval, isRelative: Bool = false) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepBegan(now: now, isRelative: isRelative), now: now)
    }

    @discardableResult
    func backspaceSweepDelete(now: TimeInterval, unit: YapDeleteScrubEngine.Unit = .word) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepDelete(now: now, unit: unit), now: now)
    }

    @discardableResult
    func backspaceSweepRestore(now: TimeInterval, unit: YapDeleteScrubEngine.Unit = .word) -> YapTypingResult {
        finish(coordinator.handleBackspaceSweepRestore(now: now, unit: unit), now: now)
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
        settings.glideTyping && coordinator.policy.allowsPredictions && !silent.capturesKeys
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
            path: points, geometry: geometry, previousWord: coordinator.previousWordHint,
            limit: YapTypingSessionCoordinator.maximumGlideCandidates
        )
        guard !candidates.isEmpty else { return false }
        if settings.customization.craft.glideTrailNodes, let read = candidates.first { onGlideRead?(read.anchors) }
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
        let warmPrefixIndex = settings.adaptiveHitboxes && coordinator.policy.allowsAdaptiveLanguageScoring
        scheduleGlideWarmUp {
            if YapGlideLexicon.warmEnglish(ifNotPurgedSince: epoch), warmPrefixIndex {
                YapReedLexiconIndex.warmEnglish(ifNotPurgedSince: epoch)
            }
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
        if showsFieldCompletions {
            guard fieldCompletions.indices.contains(slot), let completion = fieldCompletions[slot] else { return }
            feedback.barTap()
            let now = Self.now()
            finish(coordinator.handleFieldCompletion(completion, now: now), now: now)
            return
        }
        guard quickType.slots.indices.contains(slot), quickType.slots[slot] == coordinator.quickType.slots[slot]
        else { return }
        let wasSelection = quickType.slots[slot]?.kind == .selectionReplacement
        feedback.barTap()
        let now = Self.now()
        finish(coordinator.handleSuggestionTap(slot: slot, now: now), now: now)
        if wasSelection { studio.hostDidChange() }
    }

    // MARK: Live Ink

    /// Whether words that may still change can be in the field. Not where the user has a
    /// dictation wait on the bar, or choose among the words there.
    public var allowsInk: Bool {
        let fusion = settings.customization.fusion
        return bridge.supportsMarkedText && fusion.landing != .proofStrip && !fusion.speakToPick
    }

    /// There are such words in the field.
    public var isInkLive: Bool { coordinator.ink.isLive }
    /// The app made a mess of them, and it is not tidied up yet. Nothing may go in before that.
    public var isInkUntidy: Bool { coordinator.ink.isTidying }

    /// The words heard so far go in at the cursor, or take the place of the last ones.
    ///
    /// - Returns: whether they are in the field. Where they are not, they go in when they are
    ///   final, as they always did.
    @discardableResult
    public func stageInk(_ text: String) -> Bool {
        guard allowsInk || isInkLive else { return false }
        let now = Self.now()
        finish(coordinator.handleInkStaged(text, now: now), now: now, isLocalEdit: false)
        return isInkLive
    }

    /// The final words, in the place of the ones that are there.
    @discardableResult
    public func landInk(_ text: String) -> Bool {
        guard isInkLive else { return false }
        let now = Self.now()
        finish(coordinator.handleInkLanded(text, now: now), now: now, isLocalEdit: false)
        checkInk(in: YapLiveInkEngine.settleInterval + 0.02)
        return true
    }

    /// The mark comes off and the words stay: something else is about to happen to the text.
    public func leaveInk() {
        guard coordinator.ink.isLive || coordinator.ink.isTidying || coordinator.ink.isSettling else { return }
        let now = Self.now()
        finish(coordinator.handleInkLeft(now: now), now: now, isLocalEdit: false)
    }

    /// The words go, and the field is as it was.
    public func discardInk() {
        guard isInkLive else { return }
        let now = Self.now()
        finish(coordinator.handleInkDiscarded(now: now), now: now, isLocalEdit: false)
    }

    /// Looks at what the app shows right now, before something is decided from it.
    public func checkInk() {
        for _ in 0..<2 {
            let now = Self.now()
            finish(coordinator.checkInk(now: now), now: now, isLocalEdit: false)
            guard coordinator.ink.wantsAnotherLook else { return }
        }
    }

    /// Shows the text right before the cursor rewritten, in its place. `landRewrite` takes it,
    /// typing on does too, and `discardInk` puts the text back.
    ///
    /// - Returns: `false` where the app cannot show it: the caller then has to ask on the bar.
    @discardableResult
    public func stageRewrite(_ text: String, replacing original: String) -> Bool {
        guard bridge.supportsMarkedText else { return false }
        let now = Self.now()
        finish(coordinator.handleRewriteStaged(text, replacing: original, now: now), now: now, isLocalEdit: false)
        return isInkLive && coordinator.ink.original == original
    }

    @discardableResult
    public func landRewrite() -> Bool { landInk(coordinator.ink.text) }

    private var inkCheckScheduled = false

    private func checkInk(in delay: TimeInterval) {
        guard !inkCheckScheduled else { return }
        inkCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.inkCheckScheduled = false
            guard self.coordinator.ink.isTidying || self.coordinator.ink.isSettling else { return }
            self.checkInk()
        }
    }

    // MARK: The Chip From Elsewhere

    /// The one chip there is: of the Mac's draft, Yap's own and the clipboard the newest.
    public var incomingChip: YapIncomingChip? {
        YapIncomingChip.newest([macDraft.chip.map(YapIncomingChip.init(mac:)), incoming.chip])
    }

    /// The chip was tapped. What it stands for is handed to `insert`, once and as it is to be
    /// typed, and whatever was waiting behind it is let go of.
    public func useIncomingChip(_ chip: YapIncomingChip, insert: @escaping (String) -> Void) {
        if case .mac(let draft) = chip.source {
            guard let text = macDraft.insert(draft) else { return }
            feedback.barTap()
            incoming.dismiss()
            // As a dictation goes in: ready for the next word.
            insert(text + " ")
            return
        }
        incoming.take(chip) { [weak self] text in
            guard let self, let text else { return }
            if chip.isFromPicture { self.feedback.say(.fromPicture) } else { self.feedback.barTap() }
            insert(text)
        }
        macDraft.passOver()
        incoming.dismiss()
    }

    /// Its ✕.
    public func dismissIncomingChip(_ chip: YapIncomingChip) {
        feedback.tap()
        if case .mac(let draft) = chip.source { macDraft.dismiss(draft) } else { macDraft.passOver() }
        incoming.dismiss()
    }

    // MARK: Words for the Field

    /// The bar offers names and addresses.
    public var showsFieldCompletions: Bool { !fieldCompletions.isEmpty }

    private func traitsInField(_ traits: YapTextFieldTraits) -> YapTextFieldTraits {
        // The keys are not in the field while they look for an emoji.
        if isSearchingEmoji { return YapEmojiSearchBridge.traits }
        if isJotting { return Self.effectiveTraits(YapNoteBridge.traits, settings: settings) }
        return fieldPlan.applied(to: Self.effectiveTraits(traits, settings: settings))
    }

    private func syncFieldPlan(_ profile: YapResolvedFieldProfile) {
        let rows = profile.profile.extraRows ?? []
        let plan = YapFieldLexiconPlan(
            traits: field.traits, returnKeyType: field.returnKeyType, contentType: field.contentType,
            usesCodeKeys: rows.contains(.programmer) || rows.contains(.terminal),
            isTakingMeetingNotes: profile.isTakingMeetingNotes
        )
        guard plan != fieldPlan else { return }
        let hadMeetingTerms = fieldPlan.usesMeetingTerms
        fieldPlan = plan
        if plan.usesMeetingTerms { loadMeetingTerms() } else if hadMeetingTerms { setMeetingTerms([]) }
    }

    /// The people in the meeting that is being recorded and what was said in it, for the notes
    /// on it. Read off the main thread, and again now and then while it goes on.
    public func refreshMeetingTerms() {
        guard fieldPlan.usesMeetingTerms, Self.now() - meetingTermsLoadedAt >= Self.meetingTermsInterval else { return }
        loadMeetingTerms()
    }

    private func loadMeetingTerms() {
        guard isDeckActive, let sentenceStore, !isPrivacyLocked else { return }
        meetingTermsLoadedAt = Self.now()
        meetingTermLoads += 1
        let load = meetingTermLoads
        sentenceQueue.async { [weak self] in
            let terms = YapMeetingVocabulary.load(from: sentenceStore)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.meetingTermLoads == load, self.fieldPlan.usesMeetingTerms, !self.isPrivacyLocked
                    else { return }
                    self.setMeetingTerms(terms)
                }
            }
        }
    }

    private func setMeetingTerms(_ terms: [String]) {
        guard coordinator.corrector.fieldTerms != terms else { return }
        coordinator.updateFieldTerms(terms)
        glideDecoder = nil
        requestedGeneration = nil
        refreshQuickType()
    }

    /// The names and addresses for what is typed so far. Empty in every field but one for an
    /// address, and under Privacy Lock.
    private func completionsForField() -> [YapFieldCompletion] {
        guard isDeckActive, !isReed, fieldPlan.completesAddresses, settings.predictiveBar, !isPrivacyLocked,
              !coordinator.policy.isRestricted else { return [] }
        let lexicon = addressLexicon ?? YapAddressLexicon(
            lexicon: systemLexicon, savedEmail: studio.savedEmail,
            learnedTerms: learnedCorrections.filter(\.isUsable).map(\.intended)
        )
        addressLexicon = lexicon
        return lexicon.completions(forTextBeforeCursor: coordinator.typingContext.text)
    }

    // MARK: Sentences

    /// Whether whole sentences may be offered here: on the letter keys, with the predictive bar
    /// on, where words are predicted at all, and never under Privacy Lock.
    public var allowsSentenceMode: Bool {
        isDeckActive && !isReed && settings.predictiveBar && !isPrivacyLocked && coordinator.policy.allowsPredictions
    }

    /// From words to sentences on the bar, and back.
    public func toggleSentenceMode() {
        isSentenceMode.toggle()
    }

    /// Shows the next of the sentences, and after the last the first again.
    public func cycleSentenceCandidate() {
        guard sentenceCandidates.count > 1 else { return }
        sentenceIndex = (sentenceIndex + 1) % sentenceCandidates.count
    }

    /// The sentence the bar shows.
    public var currentSentence: YapSentenceCandidate? {
        sentenceCandidates.indices.contains(sentenceIndex) ? sentenceCandidates[sentenceIndex] : nil
    }

    /// The sentence on the bar was tapped: it goes in, and the bar has what may follow it.
    /// Backspace straight after takes it back out.
    public func acceptCurrentSentence(now: TimeInterval = YapKeyboardTypingSession.now()) {
        // One worked out for older text belongs somewhere else.
        guard isSentenceMode, let candidate = currentSentence, sentencePlace?.generation == coordinator.editGeneration
        else { return }
        finish(coordinator.handleSentenceSuggestionTap(candidate, now: now), now: now)
    }

    /// Works out the sentences for the text as it is now, or goes back to words where none may
    /// be offered. Nothing is worked out while the bar is on words, nor twice for one place.
    private func refreshSentences(always: Bool = false) {
        guard isSentenceMode, allowsSentenceMode else {
            sentencePlace = nil
            if !sentenceCandidates.isEmpty { sentenceCandidates = [] }
            if sentenceIndex != 0 { sentenceIndex = 0 }
            if isSentenceMode { isSentenceMode = false }
            return
        }
        let place = SentencePlace(generation: coordinator.editGeneration, shift: coordinator.shiftState)
        guard always || place != sentencePlace else { return }
        sentencePlace = place
        let found = coordinator.sentencePredictions(limit: 3)
        guard found.map(\.text) != sentenceCandidates.map(\.text) else { return }
        // The first of the new ones, and never a moment with a place past their end.
        sentenceIndex = 0
        sentenceCandidates = found
    }

    /// Reads the sentences learned before and what Ambient has, off the main thread.
    private func loadSentences(force: Bool = false) {
        guard let sentenceStore, !isPrivacyLocked else { return }
        let now = Self.now()
        if !force, now - lastSentenceLoadAt < Self.sentenceReloadMinimumInterval { return }
        lastSentenceLoadAt = now
        sentenceLoads += 1
        let load = sentenceLoads, engine = sentenceEngine
        sentenceQueue.async { [weak self] in
            let isUnlocked = engine.load(from: sentenceStore)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.sentenceLoads == load else { return }
                    // Where there is no telling whether the lock is on, nothing is kept.
                    if !isUnlocked { engine.isPrivacyLocked = true }
                    self.refreshSentences(always: true)
                }
            }
        }
    }

    /// Forgets the sentences for good, on disk as well. It may have to wait for another process
    /// that has the file, so it is not done on the main thread.
    private func forgetSentences() {
        let engine = sentenceEngine
        sentenceQueue.async { [weak self] in
            // One that could not be written is tried again each time the engine reads or saves.
            _ = engine.resetAllLearnedData()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.refreshSentences(always: true) }
            }
        }
    }

    // MARK: Follow-Ups

    /// Whether messages are watched for in this field, and whether there is a place for chips.
    private func syncFollowUps() {
        followUps.returnSends = field.returnKeyType == .send
        followUps.showsChips = !isReed
        followUps.isOpen = isDeckActive && settings.suggestsFollowUps && settings.predictiveBar && !coordinator.isSensitiveContent
            && !fieldPlan.completesAddresses && YapFollowUpModel.mayFollow(
                traits: field.traits, returnKeyType: field.returnKeyType, contentType: field.contentType,
                saysAll: field.hasTraits
            )
    }

    /// A chip was tapped: it goes in, and Backspace straight after takes all of it back out.
    /// Sending it is the user's to do.
    public func followUpTapped(slot: Int) {
        // The field may have become another one without a word.
        followUps.lookAgain?()
        guard !isTypingElsewhere, let chip = followUps.take(slot: slot) else { return }
        feedback.barTap()
        let candidate = YapSentenceCandidate(
            text: chip.text, source: chip.source.isPersonal ? .personal : .starter, score: chip.score
        )
        let now = Self.now()
        let result = finish(coordinator.handleSentenceSuggestionTap(candidate, now: now), now: now)
        if result.contains(.suggestionAccepted) { followUps.pickWentIn() }
    }

    // MARK: Host

    /// The keyboard appeared, or the focused field changed. Starts a clean session.
    public func begin(field: YapKeyboardFieldContext) {
        // An earlier look at the store may have found no telling whether it was locked.
        if !awaitsPrivacyLock {
            sentenceEngine.isPrivacyLocked = isPrivacyLocked
            followUps.setPrivacyLocked(isPrivacyLocked)
        }
        if isDeckActive { loadSentences() }
        update(field: field, forceNewDocument: true)
        macDraft.refresh()
        incoming.refresh()
        if fieldPlan.usesMeetingTerms { loadMeetingTerms() }
        reed.keyboardWillAppear()
        studio.reload()
        silent.reload()
        followUps.load()
        feedback.prepare()
    }

    /// `textWillChange`. The text is not looked at yet, only whether words that may still change
    /// are in a field they may no longer be in.
    public func hostWillChange(field: YapKeyboardFieldContext) {
        guard coordinator.ink.isLive || coordinator.ink.isTidying else { return }
        let now = Self.now()
        finish(coordinator.handleHostWillChange(traits: traitsInField(field.traits), now: now), now: now, isLocalEdit: false)
    }

    /// `textDidChange` or `selectionDidChange`. A different document starts a clean
    /// session; otherwise the host is compared with what the keyboard typed.
    public func hostDidChange(field: YapKeyboardFieldContext, documentID: String?? = nil) {
        update(field: field, forceNewDocument: false, knownDocumentID: documentID)
        studio.hostDidChange()
    }

    /// A dictation went in at the cursor.
    public func noteDictation(_ text: String) {
        studio.noteDictation(text)
        reed.noteDictation(text)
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

    /// The keyboard is going away. Everything typed is forgotten, but for the sentences that
    /// were learned, which are saved.
    public func end() {
        // The words that are in the field stay there.
        leaveInk()
        endTypingElsewhere()
        newestGeneration.invalidate()
        requestedGeneration = nil
        displayedGeneration = nil
        wordState = .unknown
        predictedNextLetters = nil
        reed.end()
        studio.end()
        silent.forget()
        followUps.end()
        feedback.rest()
        releaseGlide()
        isSentenceMode = false
        // The coordinator has `recentWriting` and `sentenceEngine` save what is new in them.
        let result = coordinator.handleDisappear()
        _ = recentWriting.resetAllLearnedData()
        checker.forget()
        drawers.close()
        macDraft.end()
        incoming.end()
        meetingTermLoads += 1
        coordinator.updateFieldTerms([])
        fieldCompletions = []
        if selectedText != nil { selectedText = nil }
        if !quickType.isEmpty || quickType.isSuppressed { quickType = .empty }
        onResult?(result, Self.now())
    }

    /// Memory is short: forget what was typed, and let the spell checker, the glide
    /// decoder and its word list go, and the stickers' pictures. The list is parsed again by
    /// the next glide.
    public func handleMemoryWarning() {
        end()
        reed.releaseMemory()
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
        var update = YapKeyboardPreferenceUpdate.resolve(from: previous, to: preferences)
        chosenSettings = update.settings
        let before = studio.profile
        update.settings = settingsInField()
        if settings != update.settings {
            isAdaptingToField = true
            settings = update.settings
            isAdaptingToField = false
        } else if let before, before != studio.profile {
            onFieldChange?(false)
        }
        if let showsLetters = update.switchesToABC, isDeckActive != showsLetters {
            isDeckActive = showsLetters
        }
        if update.forgetsLearning {
            forgetLearning()
        }
        honorReset(generation: preferences.dictionaryResetGeneration)
    }

    /// "Reset Keyboard Dictionary" may have been used while no keyboard was up. What this one
    /// keeps in files goes then, the first time it hears of it.
    public func honorReset(generation: Int) {
        guard studio.missedReset(generation: generation) else { return }
        reed.forgetLearning()
        studio.forgetLearning()
        drawers.forgetFavourites()
        forgetSentences()
        followUps.forgetLearned()
    }

    /// "Reset Keyboard Dictionary": everything the typing engine picked up while this
    /// keyboard was open goes, and it starts on the field as if it had just appeared.
    public func forgetLearning() {
        end()
        reed.forgetLearning()
        studio.forgetLearning()
        drawers.forgetFavourites()
        forgetSentences()
        followUps.forgetLearned()
        update(field: field, forceNewDocument: true)
        macDraft.refresh()
        incoming.refresh()
        // The keyboard is still up: `end` let the word list go, and it is wanted again.
        syncGlideMemory()
    }

    /// Names of people and what Yap has learned are held neither in a restricted field nor under
    /// Privacy Lock.
    public var mayHoldLexicons: Bool {
        // The search has none, and the field it is for may.
        !isPrivacyLocked && !(isSearchingEmoji ? field.traits.policy : coordinator.policy).isRestricted
    }
    /// There are any.
    public var holdsLexicons: Bool { !systemLexicon.isEmpty || !learnedCorrections.isEmpty }

    /// Lets go of them at once. The host hands them over again when they may be held.
    public func dropLexicons() {
        coordinator.dropLexicons()
        guard holdsLexicons || addressLexicon != nil else { return }
        systemLexicon = []
        learnedCorrections = []
        addressLexicon = nil
        // Its words are theirs too.
        glideDecoder = nil
    }

    public func updateSupplementaryLexicon(_ entries: [YapSupplementaryLexiconEntry]) {
        guard mayHoldLexicons else { return }
        systemLexicon = entries
        addressLexicon = nil
        coordinator.updateSupplementaryLexicon(entries)
        glideDecoder = nil
        requestedGeneration = nil
        refreshQuickType()
    }

    public func updateLearnedCorrections(_ corrections: [YapLearnedCorrection]) {
        guard mayHoldLexicons else { return }
        learnedCorrections = corrections
        addressLexicon = nil
        coordinator.updateLearnedCorrections(corrections)
        glideDecoder = nil
        requestedGeneration = nil
        refreshQuickType()
    }

    // MARK: The Studio

    /// The field, what is remembered of its kind, or what Yap is doing besides, changed.
    func resolveFieldProfile() {
        let before = studio.profile
        let settings = settingsInField()
        guard self.settings != settings else {
            // The safelight came on, or the microphone's shutter closed: no setting says so.
            if let before, before != studio.profile { onFieldChange?(false) }
            // Nor that notes are being taken, or that the field is one for code.
            let traits = traitsInField(field.traits)
            if traits != coordinator.traits {
                let now = Self.now()
                finish(coordinator.handleTraitsChanged(traits, now: now), now: now, isLocalEdit: false)
            }
            return
        }
        isAdaptingToField = true
        self.settings = settings
        isAdaptingToField = false
    }

    private func settingsInField() -> YapKeyboardRuntimeSettings {
        let profile = studio.resolveProfile(
            for: field, config: chosenSettings.customization.fields, documentIdentifier: lastDocumentID,
            systemIsDark: systemIsDark
        )
        // A field the user asked Yap not to learn from teaches the swipes nothing either.
        let learns = profile.learning != .paused
        if recentWriting.isLearningEnabled != learns { recentWriting.isLearningEnabled = learns }
        followUps.isLearningEnabled = learns
        if sentenceEngine.isLearningEnabled != learns {
            sentenceEngine.isLearningEnabled = learns
            if learns, isDeckActive, sentenceEngine.useAmbientContextForPredictions {
                loadSentences(force: true)
            } else {
                refreshSentences(always: true)
            }
        }
        syncFieldPlan(profile)
        return profile.applied(to: chosenSettings)
    }

    /// What the Studio reads by itself has arrived.
    func studioDidReload(movesKeys: Bool) {
        let before = settings
        addressLexicon = nil
        resolveFieldProfile()
        syncSoundConditions()
        feedback.hapticProfile = studio.hapticProfile
        // A change of settings has told the deck already.
        if movesKeys, settings == before { onFieldChange?(false) }
        if movesKeys { onLayoutOptionsChange?() }
    }

    /// The keyboard is another height than it was.
    public var onLayoutOptionsChange: (() -> Void)?

    private func syncSoundConditions() {
        feedback.conditions = YapKeySoundGate.Conditions(
            isRecordingMeeting: studio.surroundings.isMeetingRecording,
            isAmbientListening: studio.surroundings.isAmbientListening, isDictating: voicePhase.isCapturing
        )
    }

    /// Autocorrect and the bar measure a slip by where the letters are on this deck. Before it
    /// has been laid out they go by the layout alone, and on the usual one by what they always
    /// have.
    func syncLetterKeys(_ snapshot: YapKeyLayoutSnapshot?) {
        let layout = studio.layoutOptions
        let isUsual = layout.alphaLayout == .qwerty && !layout.splitsDeck && layout.thumbArc == nil
        let keys = isUsual ? .qwerty : snapshot.flatMap(YapLetterKeyMap.init(snapshot:)) ?? layout.alphaLayout.letterKeys
        if coordinator.letterKeys != keys { coordinator.letterKeys = keys }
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
        reed.settingsDidChange(settings)
        studio.settingsDidChange()
        silent.gateMayHaveChanged()
        syncFollowUps()
        coordinator.isDoubleSpacePeriodEnabled = settings.doubleSpacePeriod
        syncFaultLines()
        let now = Self.now()
        let result = coordinator.handleTraitsChanged(
            traitsInField(field.traits), now: now
        )
        onFieldChange?(false)
        requestedGeneration = nil
        finish(result, now: now, isLocalEdit: false)
        // Slide to Type may have been switched off, or on.
        syncGlideMemory()
        if sentenceEngine.useAmbientContextForPredictions != settings.useAmbientContextForPredictions {
            sentenceEngine.useAmbientContextForPredictions = settings.useAmbientContextForPredictions
            if settings.useAmbientContextForPredictions, isDeckActive { loadSentences(force: true) }
        }
        refreshSentences(always: true)
    }

    private func update(
        field newField: YapKeyboardFieldContext,
        forceNewDocument: Bool,
        knownDocumentID: String?? = nil
    ) {
        let now = Self.now()
        let wasSearching = isSearchingEmoji
        let wasJotting = isJotting
        if wasJotting {
            // The app's own changes to its field are no business of a note's.
            if !forceNewDocument, newField == field, noteBridge.fieldIdentifier == lastDocumentID { return }
            // First of all: what the field is by now is not read as if it were the last one.
            noteBridge.end()
        }
        // The line is written down, and where notes may not be, it waits.
        drawers.setField(newField.sensitivity)
        if wasJotting { drawers.close() }
        if wasSearching {
            // The app's answer to an emoji that went in is no reason to stop looking for the next.
            if !forceNewDocument, newField == field, searchBridge.fieldIdentifier == lastDocumentID { return }
            searchBridge.end()
            drawers.close()
        }
        let documentID = knownDocumentID ?? bridge.documentIdentifier
        let documentChanged = forceNewDocument || wasSearching || wasJotting || documentID != lastDocumentID
        lastDocumentID = documentID
        let fieldChanged = newField != field
        if fieldChanged { field = newField }
        if !newField.allowsDrawers { drawers.close() }
        if fieldChanged || documentChanged {
            studio.fieldDidChange()
            resolveFieldProfile()
        }
        // A field that did not say what it is may be a password's: nothing is offered there.
        macDraft.setField(newField.hasTraits ? newField.traits : nil)
        if documentChanged { incoming.fieldDidChange() }
        incoming.setField(newField.hasTraits ? newField.traits : nil, contentType: newField.contentType)

        let traits = traitsInField(newField.traits)
        if traits.policy.isRestricted { dropLexicons() }
        if documentChanged { followUps.forget() }
        syncFollowUps()
        if traits.isSecureTextEntry {
            newestGeneration.invalidate()
            checker.forget()
        }
        let result: YapTypingResult
        if documentChanged {
            result = coordinator.handleDocumentChanged(traits: traits, now: now)
            if wasSearching { handBackLexicons() }
            if wasJotting { learnAgain() }
        } else {
            if traits != coordinator.traits {
                coordinator.handleTraitsChanged(traits, now: now)
            }
            result = coordinator.handleHostCallback(now: now)
        }
        if followUps.isOpen { followUps.looked(coordinator.hostLook) }
        if documentChanged { silent.forget() }
        if fieldChanged || documentChanged {
            silent.gateMayHaveChanged()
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
        let nextSelection = isPrivacyLocked ? nil : coordinator.selectedText
        if selectedText != nextSelection {
            selectedText = nextSelection
            if studio.isShowingSelectionTools { studio.isShowingSelectionTools = false }
        }
        refreshQuickType()
        refreshSentences()
        studio.textDidChange(result, isLocalEdit: isLocalEdit, now: now)
        silent.textDidChange(result, isLocalEdit: isLocalEdit)
        if result.contains(.undidReplacement) { followUps.pickWasUndone() }
        if isLocalEdit, !isTypingElsewhere, result.events.contains(where: Self.changesText) {
            macDraft.passOver()
            incoming.stepBack()
            onLocalEdit?()
        }
        onResult?(result, now)
        if result.needsReconcileRetry {
            scheduleReconcileRetry()
        }
        if coordinator.ink.isTidying { checkInk(in: 0.12) }
        return result
    }

    private static func changesText(_ event: YapTypingResult.Event) -> Bool {
        switch event {
        case .inserted, .autocorrected, .textReplacementExpanded, .suggestionAccepted, .curlyQuote,
             .smartDash, .doubleSpacePeriod, .autoSpaceEaten, .deleted, .undidReplacement,
             .undidAutoPeriod, .undidSmartDash, .glideInserted, .glideReplaced, .undidGlide,
             .sweepDeleted, .sweepRestored, .sweepUndone:
            return true
        case .deferredBackspace, .backspaceStopped, .cursorMoved, .shiftChanged, .wiped, .ignored,
             .inkStaged, .inkLanded, .inkDiscarded:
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
        let completions = completionsForField()
        if !completions.isEmpty {
            let generation = coordinator.editGeneration
            // The likeliest is in the middle, where the bar has its best guess.
            fieldCompletions = [completions.count > 2 ? completions[2] : nil, completions[0], completions.count > 1 ? completions[1] : nil]
            newestGeneration.set(generation)
            requestedGeneration = generation
            displayedGeneration = generation
            let slots = fieldCompletions.map { $0.map { YapQuickTypeCandidate(text: $0.text, kind: .completion) } }
            let state = YapQuickTypeBarState(verbatim: slots[0], primary: slots[1], secondary: slots[2])
            if quickType != state { quickType = state }
            return
        }
        if !fieldCompletions.isEmpty {
            fieldCompletions = []
            requestedGeneration = nil
        }
        if isDeckActive, let pinned = coordinator.pinnedQuickType {
            let generation = coordinator.editGeneration
            newestGeneration.set(generation)
            requestedGeneration = generation
            displayedGeneration = generation
            if quickType != pinned { quickType = pinned }
            if wordState != .unknown || predictedNextLetters != nil {
                wordState = .unknown
                predictedNextLetters = nil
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
            if wordState != .unknown || predictedNextLetters != nil {
                wordState = .unknown
                predictedNextLetters = nil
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
        let computeNextLetters = settings.adaptiveHitboxes && request.policy.allowsAdaptiveLanguageScoring
        quickTypeQueue.async { [weak self] in
            guard newest.isCurrent(generation) else { return }
            let state = job.corrector.barState(in: job.request)
            var word = YapHitboxWordState.unknown
            if let token = YapKeyboardCorrectorEngine.trailingToken(in: job.request.contextBefore) {
                word = job.corrector.isKnownWord(token.text) ? .completeValidWord : .incompletePrefix
            }
            let nextLetters = computeNextLetters
                ? job.corrector.nextLetterDistribution(in: job.request, barState: state)
                : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.publish(state, wordState: word, nextLetters: nextLetters, generation: generation)
                }
            }
        }
    }

    private func publish(
        _ state: YapQuickTypeBarState,
        wordState word: YapHitboxWordState,
        nextLetters: YapNextLetterDistribution?,
        generation: UInt64
    ) {
        guard coordinator.publishQuickType(state, forGeneration: generation) else { return }
        displayedGeneration = generation
        // What the coordinator kept: its own bar, if it has pinned one meanwhile.
        let state = coordinator.quickType
        if quickType != state { quickType = state }
        let safeNextLetters = isPrivacyLocked ? nil : nextLetters
        let changed = wordState != word || predictedNextLetters != safeNextLetters
        wordState = word
        predictedNextLetters = safeNextLetters
        if changed || word != .unknown || safeNextLetters != nil {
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
