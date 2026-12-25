import Combine
import UIKit
import YapCore

/// Carries out what the Customization Studio lets the user set, for one typing session: the
/// profile of the field, the keys and gestures that do something besides typing, how a
/// dictation lands, and what the bar's modules show.
///
/// The engines in YapCore decide; this holds their state while the keyboard is up, hands them
/// the text and does what they say through the session. On a keyboard nobody has changed it
/// is asked nothing while a key is typed, and keeps nothing.
@MainActor
public final class YapKeyboardStudio: ObservableObject {
    /// What the bar shows in the suggestions' place, because the user asked for it.
    public enum Panel: Equatable, Sendable {
        case snippets
        case catchUp
        /// What to remember for fields like this one.
        case fieldProfile
    }

    @Published public private(set) var profile: YapResolvedFieldProfile?
    @Published public var panel: Panel?
    @Published public private(set) var proof = YapProofStrip()
    /// What of Silent & Fast Typing put words on the strip, or in what was last thrown off it. They
    /// may only stay for as long as each of these may be done.
    private var proofSources: Set<YapSilentFeature> = []
    @Published public private(set) var mathResult: String?
    /// The text copied last that Yap keeps. Only read while its module is on the bar.
    @Published public private(set) var clipboardPeek: String?
    /// The selected text, while a bar of the user's own has something to offer for it.
    @Published public private(set) var selection: String?
    /// Whether the user tapped the collapsed Edit Options button to reveal selection formatting
    /// pills (Bold, Case, Cut, Copy, etc.) instead of the default word-replacement suggestions.
    @Published public var isShowingSelectionTools = false
    @Published public private(set) var canUndo = false
    @Published public private(set) var canRedo = false
    /// The user is typing fast and the bar has stepped back.
    @Published public private(set) var isBarSlim = false
    /// Turned on the keyboard's own dial, for as long as it is up. `nil` is what is set.
    @Published public private(set) var dialedTone: YapToneDialSetting?
    @Published public private(set) var control = YapTerminalControl()

    weak var session: YapKeyboardTypingSession?
    let store: YapSharedStore?
    private let memory: YapKeyboardMemory?
    private let queue = DispatchQueue(label: "app.yap.keyboard.studio", qos: .utility)

    // What the host lends it.
    /// Puts the keyboard away.
    public var onDismiss: (() -> Void)?
    /// A dictation that waited on the bar goes in, by the way every dictation does.
    public var onInsertDictation: ((String) -> Void)?
    /// What the field is at this moment. An app may change it and say so late.
    public var fieldSensitivity: (() -> YapFieldSensitivity)?
    /// Takes the keyboard's last insertion back, where no tape is kept.
    public var onUndo: (() -> Void)?
    /// The blend slider was moved on the keyboard itself.
    public var onBlendChange: ((Double) -> Void)?
    /// The learning indicator was hidden from the bar: the host saves that with the user's
    /// settings, and the change comes back with them.
    public var onHideLearningIndicator: (() -> Void)?
    /// Catch-Up was opened on the bar: the host reads the transcript now.
    public var onCatchUpOpen: (() -> Void)?
    public var snippets: () -> [YapSnippet] = { [] }
    /// The deck shows what Ctrl is doing.
    var onControlChange: (() -> Void)?
    /// How worn the keys are, or how faded, is known now.
    var onWearChange: (() -> Void)?

    // What was read from the shared store.
    public private(set) var showsNumberRow = false
    private(set) var savedEmail: String?
    /// Haptic Strength.
    private(set) var hapticProfile = YapKeyboardHapticProfile.defaultProfile
    private var book = YapFieldProfileBook()
    private var shortcut: YapKeyboardProfilePayload?
    private(set) var surroundings = YapKeyboardSurroundings()
    private(set) var wear = YapKeycapWear()

    private let tapeBridge: YapTapingBridge
    private var tape = YapTapeJournalEngine()
    private var sentences = YapSentenceTape()
    private var breathing = YapBreathingBar()
    private var breathWork: DispatchWorkItem?
    private var heldVoiceKeys: Set<YapVoiceModifierKey> = []
    private var reloads = 0

    init(store: YapSharedStore?, bridge: YapTapingBridge) {
        self.store = store
        tapeBridge = bridge
        memory = store.map { YapKeyboardMemory(store: $0) }
        // Read here and not with the rest: with a row of numbers the keyboard is taller, and
        // that has to be known before its first frame.
        if let store { adopt(store.loadKeyboardPowerPackPreferences()) }
        bridge.onChange = { [weak self] deleted, inserted in
            MainActor.assumeIsolated { self?.tape.noteTyping(deleted: deleted, inserted: inserted) }
        }
    }

    private var customization: YapKeyboardCustomization { session?.settings.customization ?? .default }
    private var hasFullAccess: Bool { session?.drawers.hasStorage ?? false }
    private var isRestricted: Bool { session?.policy.isRestricted ?? true }
    private var isPrivacyLocked: Bool { session?.isPrivacyLocked ?? true }

    // MARK: - What Is Saved

    private func adopt(_ powerPack: YapKeyboardPowerPackPreferences) {
        showsNumberRow = powerPack.ergonomics.showsNumberRow
        savedEmail = powerPack.savedEmail
    }

    /// Reads what the keyboard goes by beside its preferences, off the main thread: when it
    /// appears, and when Yap says that something was saved.
    public func reload() {
        guard let store else { return }
        reloads += 1
        let asked = reloads
        let customization = customization
        let peeks = customization.commandBar.isOn(.clipboardPeek) && !isPrivacyLocked
        let wantsSurroundings = YapKeyboardSurroundings.matters(to: customization)
        let wantsWear = tracksWear
        queue.async { [weak self] in
            let powerPack = store.loadKeyboardPowerPackPreferences()
            let hapticProfile = store.loadHapticStrength()
            let book = store.loadFieldProfiles()
            let shortcut = store.loadKeyboardProfile()
            let surroundings = wantsSurroundings ? YapKeyboardSurroundings.read(from: store) : YapKeyboardSurroundings()
            let wear = wantsWear ? store.loadKeycapWear() : nil
            let copied = peeks ? YapClipboardHistoryStore(store: store).items().first?.preview : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.reloads == asked else { return }
                    let hadNumberRow = self.showsNumberRow
                    self.adopt(powerPack)
                    self.hapticProfile = hapticProfile
                    self.book = book
                    self.shortcut = shortcut
                    self.surroundings = surroundings
                    if let wear {
                        self.wear = wear
                        self.wear.patina.isEnabled = customization.craft.patinaEnabled
                        self.onWearChange?()
                    }
                    let peek = self.isPrivacyLocked ? nil : copied
                    if self.clipboardPeek != peek { self.clipboardPeek = peek }
                    self.session?.studioDidReload(movesKeys: hadNumberRow != self.showsNumberRow)
                }
            }
        }
    }

    /// What Yap is doing besides, looked at every couple of seconds by the host. Nothing is
    /// read where nothing here goes by it.
    public func refreshSurroundings() {
        guard let store, YapKeyboardSurroundings.matters(to: customization) else { return }
        queue.async { [weak self] in
            let read = YapKeyboardSurroundings.read(from: store)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.surroundings != read else { return }
                    self.surroundings = read
                    self.session?.studioDidReload(movesKeys: false)
                }
            }
        }
    }

    /// Where the keys are: the Studio's layout with the number row, which is saved apart from
    /// it. The weights of keys that are missed are the ones the user set in the Studio.
    public var layoutOptions: YapKeyLayoutOptions {
        var options = customization.layoutOptions()
        if showsNumberRow { options.extraRows.insert(.pinned(YapKeyboardNumberRow.digits), at: 0) }
        return options
    }

    // MARK: - The Field

    /// What this field changes about the settings the user chose.
    func resolveProfile(
        for field: YapKeyboardFieldContext, config: YapFieldProfileConfig, documentIdentifier: String?, systemIsDark: Bool
    ) -> YapResolvedFieldProfile {
        let resolved = YapFieldProfileEngine.resolve(
            field: engineField(field, documentIdentifier: documentIdentifier), config: config, book: book, shortcut: shortcut,
            conditions: YapFieldProfileEngine.Conditions(
                isPrivacyLocked: isPrivacyLocked, isMeetingRecording: surroundings.isMeetingRecording,
                isDark: field.appearance.isDark(fallbackIsDark: systemIsDark)
            )
        )
        if profile != resolved { profile = resolved }
        return resolved
    }

    private func engineField(_ field: YapKeyboardFieldContext, documentIdentifier: String?) -> YapFieldProfileEngine.Field {
        YapFieldProfileEngine.Field(
            fingerprint: YapFieldFingerprint(
                keyboardType: field.keyboardType, returnKeyType: field.returnKeyType, textContentType: field.contentType,
                autocapitalization: field.traits.autocapitalizationKind, documentIdentifier: documentIdentifier
            ),
            keyboardType: field.keyboardType, returnKeyType: field.returnKeyType,
            isSensitive: field.traits.policy.isRestricted, isSecure: field.traits.isSecureTextEntry
        )
    }

    /// The profiles there are to choose from for fields like this one.
    public static let fieldChoices: [YapKeyboardProfilePreset] = [.standard, .relaxedChat, .search, .code, .terminal, .meetingNotes]

    /// What is remembered for fields like this one. `nil` for one of the user's own making.
    public var rememberedChoice: YapKeyboardProfilePreset? {
        guard let session else { return .standard }
        var remembered = book.profile(for: engineField(session.field, documentIdentifier: nil).fingerprint)
        remembered.pausesLearning = nil
        remembered.tone = remembered.tone == dialedTone ? nil : remembered.tone
        return Self.fieldChoices.first {
            var profile = $0.profile
            if remembered.tone == nil { profile.tone = nil }
            return profile == remembered
        }
    }

    /// "Remember for fields like this". It goes by what kind of field it is and never by what
    /// is in it, and nothing is ever remembered of a password's.
    ///
    /// - Returns: whether it can be here at all.
    @discardableResult
    public func remember(_ choice: YapKeyboardProfilePreset) -> Bool {
        let tone = dialedTone
        return changeBook { profile in
            let pausesLearning = profile.pausesLearning
            profile = choice.profile
            // Where the dial was turned here, that is part of how the field is wanted.
            if let tone { profile.tone = tone }
            profile.pausesLearning = pausesLearning
        }
    }

    /// Yap stops learning from fields like this one, or starts again.
    @discardableResult
    public func toggleLearning() -> Bool {
        changeBook { $0.pausesLearning = $0.pausesLearning == true ? nil : true }
    }

    /// Whether Yap learns here, in words, and which fields that goes for.
    public var learningHeading: String {
        guard let session else { return "Learning Off" }
        if session.isPrivacyLocked { return "Learning Off · Privacy Lock is on" }
        let kind: String
        switch YapFieldStyleBucket(returnKeyType: session.field.returnKeyType, keyboardType: session.field.keyboardType) {
        case .chatSend: kind = "Chat"
        case .searchGo: kind = "Search"
        case .composeReturn: kind = "Writing"
        }
        switch profile?.learning ?? .off {
        case .active: return "Learning On · \(kind)"
        case .paused: return "Learning Paused · \(kind)"
        case .off: return "Learning Off · Private field"
        }
    }

    /// Takes the learning indicator off the bar, as its switch in Keyboard Studio does.
    public func hideLearningIndicator() {
        panel = nil
        guard let onHideLearningIndicator else {
            session?.settings.customization.fields.showsLearningLamp = false
            return
        }
        onHideLearningIndicator()
    }

    private func changeBook(_ change: @escaping @Sendable (inout YapFieldProfile) -> Void) -> Bool {
        guard let session, !isRestricted, !isPrivacyLocked else { return false }
        let fingerprint = engineField(session.field, documentIdentifier: nil).fingerprint
        guard book.remember(.fieldsLikeThis, for: fingerprint, isSensitiveField: false, change) else { return false }
        session.resolveFieldProfile()
        guard let store, hasFullAccess else { return true }
        // Read and written in one step: another keyboard, or the Studio, may have changed it.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving a field's profile") { expired in
            guard !expired else { return }
            _ = try? store.updateFieldProfiles {
                $0.remember(.fieldsLikeThis, for: fingerprint, isSensitiveField: false, change)
            }
        }
        return true
    }

    var isLearning: Bool { profile?.learning != .paused && profile?.learning != .off }

    // MARK: - After Every Edit

    /// Whether there is anything here that goes by the text as it is typed.
    private var watchesText: Bool {
        let bar = customization.commandBar
        return bar.breathes || bar.isOn(.mathResult) || keepsTape
    }

    /// The tape is only kept where something winds it.
    private var keepsTape: Bool {
        let customization = customization
        let gestures = customization.gestures
        return customization.commandBar.isOn(.tapeUndo)
            || customization.layout.leftOfSpace == .undo || customization.layout.rightOfSpace == .undo
            || YapKeyboardGesture.allCases.contains { gestures[$0] == .undo || gestures[$0] == .redo }
    }

    func settingsDidChange() {
        tapeBridge.isTaping = keepsTape
        if !keepsTape { tape.reset() }
        syncTape()
        if !customization.commandBar.breathes { slim(false) }
        if tracksWear { wear.patina.isEnabled = customization.craft.patinaEnabled }
    }

    /// The typing engine is done with one key.
    func textDidChange(_ result: YapTypingResult, isLocalEdit: Bool, now: TimeInterval) {
        tapeBridge.settle()
        // What is typed to find an emoji, or for a note, is not text in the field.
        guard watchesText, let session, !session.isTypingElsewhere else { return }
        if customization.commandBar.isOn(.mathResult) {
            let result = YapInlineMathEngine.result(forTextBeforeCursor: session.coordinator.typingContext.text)
            if mathResult != result { mathResult = result }
        }
        guard isLocalEdit else { return syncTape() }
        if customization.commandBar.breathes, result.contains(.inserted) { breathe(at: now) }
        guard keepsTape else { return }
        let text = session.coordinator.typingContext.text
        if result.contains(.glideInserted) {
            tape.record(.swipeBurst, in: tapeField())
        } else if let last = text.last, last.isWhitespace,
                  YapTapeJournalEngine.endsSentence(typing: String(last), after: String(text.dropLast())) {
            tape.record(.sentence, in: tapeField())
        }
        publishTape()
    }

    private func tapeField(live: Bool = false) -> YapTapeField {
        let documentID = live
            ? session?.bridge.documentIdentifier
            : (session?.coordinator.shadowEngine.shadow.documentID ?? session?.bridge.documentIdentifier)
        let hasSelection = live
            ? session?.bridge.selectedText?.isEmpty == false
            : session?.coordinator.selectedText?.isEmpty == false
        return YapTapeField(
            documentIdentifier: documentID, isSensitive: isRestricted || isPrivacyLocked,
            contextBeforeInput: session?.coordinator.typingContext.text,
            hasSelection: hasSelection
        )
    }

    private func syncTape() {
        guard keepsTape, session != nil else { return publishTape() }
        tape.sync(tapeField())
        publishTape()
    }

    private func publishTape() {
        let undo = keepsTape && tape.canUndo, redo = keepsTape && tape.canRedo
        if canUndo != undo { canUndo = undo }
        if canRedo != redo { canRedo = redo }
    }

    private func breathe(at now: TimeInterval) {
        breathing.keyTyped(at: now)
        let isSlim = breathing.height(full: 1, at: now + YapBreathingBar.transition) < 1
        slim(isSlim)
        guard isSlim else { return }
        breathWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.slim(false) }
        }
        breathWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + YapBreathingBar.pause, execute: work)
    }

    private func slim(_ isSlim: Bool) {
        if isBarSlim != isSlim { isBarSlim = isSlim }
    }

    /// The host moved the cursor, or changed the text.
    func hostDidChange() {
        guard session?.isTypingElsewhere != true else { return }
        let bar = customization.commandBar
        // Asked of the app only for a bar the user arranged, and never when restricted or Privacy Locked.
        let selected = bar != .default && !isRestricted && !isPrivacyLocked ? session?.bridge.selectedText : nil
        let now = selected?.isEmpty == false ? selected : nil
        if selection != now {
            selection = now
            if isShowingSelectionTools { isShowingSelectionTools = false }
        }
    }

    func fieldDidChange() {
        if panel != nil { panel = nil }
        if isShowingSelectionTools { isShowingSelectionTools = false }
        // A dictation that waits belongs to the field it was asked for in.
        clearProof()
        sentences.reset()
        if control.state != .off {
            control = YapTerminalControl()
            onControlChange?()
        }
    }

    /// Privacy Lock went on: nothing that was copied, said or taken out of the text is held.
    func forgetPrivateContent() {
        if clipboardPeek != nil { clipboardPeek = nil }
        if selection != nil { selection = nil }
        if isShowingSelectionTools { isShowingSelectionTools = false }
        if panel == .catchUp || panel == .fieldProfile { panel = nil }
        unsavedPresses = [:]
        unsavedHits = []
        unsettledLetter = nil
        deletedLetter = nil
        clearProof()
        sentences.reset()
        tape.reset()
        publishTape()
    }

    func end() {
        fieldDidChange()
        breathWork?.cancel()
        breathing.reset()
        slim(false)
        heldVoiceKeys = []
        if mathResult != nil { mathResult = nil }
        if clipboardPeek != nil { clipboardPeek = nil }
        if selection != nil { selection = nil }
        if isShowingSelectionTools { isShowingSelectionTools = false }
        if dialedTone != nil { dialedTone = nil }
        tape.reset()
        publishTape()
        saveWear()
    }

    // MARK: - Editing

    /// Takes text out before the cursor and puts other text in, as one step.
    private func edit(deleting count: Int = 0, inserting text: String, as kind: YapTapeCheckpointKind? = nil) {
        guard let session, count > 0 || !text.isEmpty else { return }
        session.leaveInk()
        for _ in 0..<count { tapeBridge.deleteBackward() }
        if !text.isEmpty {
            // What was copied is not what the user writes: it teaches nothing.
            session.followUpBridge.isUsersOwn = kind != .paste
            tapeBridge.insertText(text)
            session.followUpBridge.isUsersOwn = true
        }
        tapeBridge.settle()
        session.onLocalEdit?()
        session.noteExternalEdit()
        if let kind, keepsTape {
            tape.record(kind, in: tapeField())
            publishTape()
        }
    }

    public func insert(_ text: String) { edit(inserting: text) }

    /// A dictation is in the text.
    func noteDictation(_ text: String) {
        guard keepsTape else { return }
        tape.record(.dictation, inserted: text, in: tapeField())
        publishTape()
    }

    public func undo() { wind(back: true) }
    public func redo() { wind(back: false) }

    private func wind(back: Bool) {
        guard keepsTape else {
            if back { onUndo?() }
            return
        }
        // Destructive undo/redo must verify the live host selection and document ID so a
        // large or just-changed selection can never be deleted by stale cached state.
        let field = tapeField(live: true)
        guard case .edit(let step) = back ? tape.undo(in: field) : tape.redo(in: field) else {
            // The app changed the text since. Nothing may be touched then.
            session?.feedback.refused()
            publishTape()
            return
        }
        // The tape knows of its own edit.
        tapeBridge.isTaping = false
        edit(deleting: step.deleteBackwardCount, inserting: step.insertText)
        tapeBridge.isTaping = true
        publishTape()
    }

    func deleteSentence() {
        guard let session, let wipe = sentences.wipe(
            contextBefore: session.coordinator.typingContext.text, documentIdentifier: session.bridge.documentIdentifier
        ) else { return }
        edit(deleting: wipe.deleteCount, inserting: "")
        session.feedback.sweepDeleted()
    }

    func restoreSentence() {
        guard let session, let text = sentences.restore(
            contextBefore: session.coordinator.typingContext.text, documentIdentifier: session.bridge.documentIdentifier
        ) else { return }
        edit(inserting: text)
        session.feedback.sweepRestored()
    }

    /// What a gesture may do here and now.
    func gestureContext() -> YapGestureContext {
        YapGestureContext(
            hasFullAccess: hasFullAccess, isSensitiveField: isRestricted,
            canUndo: keepsTape ? tape.canUndo : onUndo != nil, canRedo: tape.canRedo,
            hasSelection: session?.bridge.selectedText?.isEmpty == false, canRestoreSentence: sentences.canRestore
        )
    }

    func perform(_ action: YapGestureAction) {
        guard let session else { return }
        // It is for the text in the field, and has to be worked out from that.
        if action != .none { session.endTypingElsewhere() }
        switch action {
        case .none: break
        case .undo: undo()
        case .redo: redo()
        case .paste: paste()
        case .cycleCase: session.editSelection(.cycleCase)
        case .mic: session.micTapped()
        case .drawer: session.drawers.toggle()
        case .dismiss: onDismiss?()
        case .deleteSentence: deleteSentence()
        case .restoreSentence: restoreSentence()
        case .insertNewline:
            edit(inserting: YapReturnSlide.newline(
                returnKeyType: session.field.returnKeyType, keyboardType: session.field.keyboardType
            ))
        case .expand, .gist, .burst, .replyPad, .pocket: session.silent.perform(action)
        }
    }

    /// Asked for by the user, with a gesture or a tap: iOS may ask them once more.
    func paste() {
        guard hasFullAccess, let text = UIPasteboard.general.string, !text.isEmpty else { return }
        edit(inserting: text, as: .paste)
    }

    /// The Clipboard Peek module was tapped: the whole of the text it shows the start of.
    public func insertPeek() {
        guard let store, hasFullAccess, !isPrivacyLocked, store.isPrivacyLockConfirmedOff() else { return }
        guard let item = YapClipboardHistoryStore(store: store).items().first else { return }
        edit(inserting: item.text, as: .paste)
    }

    public func insertMathResult() {
        guard let mathResult else { return }
        edit(inserting: mathResult)
    }

    public func perform(_ pill: YapSelectionPill) {
        guard let session else { return }
        switch pill {
        case .cut, .copy:
            guard hasFullAccess, let selected = session.bridge.selectedText, !selected.isEmpty else { return }
            // The user pressed Copy: it goes wherever a copy goes.
            UIPasteboard.general.string = selected
            session.incoming.noteOwnCopy()
            if pill == .cut { edit(deleting: 1, inserting: "") }
        case .speakEdit:
            // What is said takes the selection's place.
            session.micTapped()
        default:
            if let edit = pill.edit { session.editSelection(edit) }
        }
        if isShowingSelectionTools { isShowingSelectionTools = false }
        hostDidChange()
    }

    // MARK: - Keys That Do Something

    /// A terminal is told of a key, where any other field has the cursor moved for it. A field
    /// that is plain ASCII with nothing put right in it is taken for one, and so is one with
    /// the Terminal profile.
    private var isTerminal: Bool {
        if profile?.profile.extraRows?.contains(.terminal) == true { return true }
        guard let traits = session?.field.traits else { return false }
        return traits.keyboardKind == .asciiCapable && !traits.autocorrectionEnabled && !traits.spellCheckingEnabled
    }

    /// - Parameter binding: `true` for the ones that repeat while they are held.
    static func repeats(_ action: YapKeyAction) -> Bool {
        switch action {
        case .arrowLeft, .arrowRight, .arrowUp, .arrowDown: return true
        default: return false
        }
    }

    func perform(_ action: YapKeyAction) {
        guard let session else { return }
        session.endTypingElsewhere()
        if isTerminal, let sequence = action.terminalSequence { return edit(inserting: sequence) }
        switch action {
        case .escape: onDismiss?()
        case .tab: edit(inserting: "\t")
        case .control:
            control.tap()
            onControlChange?()
        case .arrowLeft, .arrowRight, .arrowUp, .arrowDown: moveCursor(action)
        case .emoji: session.drawers.show(.emoji)
        case .undo: undo()
        case .snippet: toggle(.snippets)
        case .timestamp: insertTimestamp()
        // The wheel round it types: `insert(_:)`.
        case .radialPunctuation: break
        }
    }

    /// `text` as it goes in with Ctrl on. `nil` leaves it to the typing engine.
    func underControl(_ text: String) -> Bool {
        guard control.state != .off else { return false }
        let typed = control.apply(to: text)
        onControlChange?()
        if isTerminal {
            edit(inserting: typed)
            return true
        }
        // Outside a terminal the letters mean what ⌘ and a letter do.
        switch text.lowercased() {
        case "c": perform(.copy)
        case "x": perform(.cut)
        case "v": paste()
        case "z": undo()
        case "y": redo()
        default: return false
        }
        return true
    }

    public func moveCursor(_ action: YapKeyAction) {
        guard let session else { return }
        let before = session.bridge.documentContextBeforeInput ?? "", after = session.bridge.documentContextAfterInput ?? ""
        let offset: Int
        switch action {
        // One whole character, however many units an emoji takes.
        case .arrowLeft: offset = -(before.last.map { String($0).utf16.count } ?? 1)
        case .arrowRight: offset = after.first.map { String($0).utf16.count } ?? 1
        case .arrowUp: offset = Self.lineOffset(up: true, before: before, after: after)
        case .arrowDown: offset = Self.lineOffset(up: false, before: before, after: after)
        default: return
        }
        guard offset != 0 else { return }
        session.leaveInk()
        session.bridge.adjustTextPosition(byCharacterOffset: offset)
        session.noteExternalEdit()
    }

    /// How far it is to the same place on the line over this one, or under it, in UTF-16
    /// units. To the end of the text on the first line and the last.
    static func lineOffset(up: Bool, before: String, after: String) -> Int {
        let column = before.split(separator: "\n", omittingEmptySubsequences: false).last.map { $0.utf16.count } ?? 0
        if up {
            let lines = before.split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count > 1 else { return -before.utf16.count }
            let length = lines[lines.count - 2].utf16.count
            return -(column + 1 + max(length - column, 0))
        }
        let lines = after.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1 else { return after.utf16.count }
        return lines[0].utf16.count + 1 + min(column, lines[1].utf16.count)
    }

    public func toggle(_ panel: Panel) {
        self.panel = self.panel == panel ? nil : panel
        if self.panel == .catchUp { onCatchUpOpen?() }
    }

    // MARK: - Meeting Notes

    private func insertTimestamp() {
        guard let session else { return }
        if surroundings.isMeetingRecording, let start = surroundings.meetingStartedAt {
            let note = YapMeetingNotesFormatter.timestampEdit(
                elapsed: Date().timeIntervalSince(start), contextBefore: session.coordinator.typingContext.text
            )
            edit(deleting: note.deleteCount, inserting: note.insert)
        } else if let text = leaderText(for: .timestamp) {
            edit(inserting: text)
        }
    }

    /// Return in a list of notes. `false` leaves it to the typing engine.
    func returnInNotes() -> Bool {
        guard profile?.isTakingMeetingNotes == true, let session,
              let note = YapMeetingNotesFormatter.returnEdit(contextBefore: session.coordinator.typingContext.text)
        else { return false }
        edit(deleting: note.deleteCount, inserting: note.insert)
        return true
    }

    /// The first thing typed on an empty line of notes starts a list.
    func openNote() {
        guard profile?.isTakingMeetingNotes == true, let session,
              let bullet = YapMeetingNotesFormatter.openingBullet(contextBefore: session.coordinator.typingContext.text)
        else { return }
        edit(inserting: bullet)
    }

    // MARK: - Space-Leader

    private func leaderText(for binding: YapLeaderBinding) -> String? {
        YapSpaceLeaderChordEngine.text(
            for: binding, config: customization.spaceLeader, savedEmail: savedEmail, snippets: snippets()
        )
    }

    func insert(_ binding: YapLeaderBinding) {
        guard let text = leaderText(for: binding) else {
            // Bound to something there is nothing of: no address was written yet.
            session?.feedback.refused()
            return
        }
        session?.endTypingElsewhere()
        edit(inserting: text)
    }

    /// The snippets, those of this kind of field first.
    public var shelvedSnippets: [YapSnippet] {
        guard let session else { return [] }
        let place = YapSnippetPlace(keyboardType: session.field.keyboardType, returnKeyType: session.field.returnKeyType)
        return customization.commandBar.shelves.snippets(for: place, from: snippets())
    }

    // MARK: - A Dictation Arrives

    public enum Arrival: Equatable, Sendable {
        /// Put this in.
        case insert(String)
        /// It chose a word, or it waits on the bar. Nothing goes in now.
        case taken
    }

    /// A key that changes what is said was held long enough while the microphone was live.
    func voiceKeyHeld(_ key: YapVoiceModifierKey) {
        if customization.fusion.modifiers.isEnabled { heldVoiceKeys.insert(key) }
    }

    public func dictationBegan() { heldVoiceKeys = [] }

    public var tone: YapToneDialSetting? { dialedTone ?? customization.fusion.tone }

    public func dial(_ tone: YapToneDialSetting) {
        if dialedTone != tone { dialedTone = tone }
    }

    public func receive(_ text: String) -> Arrival {
        // Before it picks a word on the strip, or lands behind what is there.
        recheckProof()
        let fusion = customization.fusion
        if fusion.speakToPick, pick(text) { return .taken }
        var text = fusion.modifiers.apply(heldVoiceKeys, to: text)
        heldVoiceKeys = []
        // A web address, code and the name of an account go in as they were said, unless the dial
        // was turned right here.
        let isRewritten = session?.fieldPlan.allowsDictationRewrite ?? true
        if let tone, isRewritten || dialedTone != nil { text = Self.toned(text, tone) }
        guard fusion.landing == .proofStrip else { return .insert(text) }
        land(text)
        return .taken
    }

    /// Whether what was said is one of the words on the bar, and if so takes it.
    private func pick(_ heard: String) -> Bool {
        guard let session else { return false }
        if case .replacing(let word) = proof.state {
            let offered = replacements(for: word)
            guard let pick = YapSpeakToPick.pick(heard: heard, candidates: offered) else { return false }
            proof.replace(with: offered[pick.index])
            return true
        }
        if session.reed.isShown, session.reed.isComposing {
            guard let pick = YapSpeakToPick.pick(heard: heard, candidates: session.reed.candidates) else { return false }
            session.reed.choose(pick.index)
            return true
        }
        let slots = session.quickType.slots.enumerated().compactMap { slot, candidate in candidate.map { (slot, $0) } }
        guard let pick = YapSpeakToPick.pick(heard: heard, candidates: slots.map(\.1.text)) else { return false }
        // A swiped word that is in the text already is as good as picked.
        if !(slots[pick.index].1.kind == .glide && slots[pick.index].1.willAutoApply) {
            session.suggestionTapped(slot: slots[pick.index].0)
        }
        return true
    }

    /// How a dictation is tidied by the dial. The keyboard has rules and no language model, so
    /// Polished is as far as rules go.
    static func toned(_ text: String, _ tone: YapToneDialSetting) -> String {
        switch tone {
        case .verbatim: return text
        case .clean: return YapMacFormatter.format(text)
        case .polished:
            let clean = YapMacFormatter.format(text)
            guard let last = clean.last, last.isLetter || last.isNumber,
                  clean.split(whereSeparator: \.isWhitespace).count > 3 else { return clean }
            return clean + "."
        case .bullets:
            let clean = YapMacFormatter.format(text)
            var lines: [String] = []
            clean.enumerateSubstrings(in: clean.startIndex..., options: .bySentences) { sentence, _, _, _ in
                let line = (sentence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { lines.append(YapMeetingNotesFormatter.bullet + line) }
            }
            return lines.isEmpty ? clean : lines.joined(separator: "\n")
        }
    }

    // MARK: - The Proof Strip

    public func tapProofWord(_ id: Int) {
        if mayUseProof() { proof.tapWord(id) }
    }

    public func replaceProofWord(with text: String) {
        if mayUseProof() { proof.replace(with: text) }
    }

    public func restoreProof() {
        if mayUseProof() { proof.restoreDiscarded() }
    }

    public func flickProof(dx: CGFloat, dy: CGFloat) {
        if mayUseProof() { finish(proof.flick(dx: dx, dy: dy)) }
    }

    public func insertProof() {
        if mayUseProof() { finish(proof.insert()) }
    }

    public func discardProof() { finish(proof.discard()) }

    /// Words that were heard, and not typed: they wait here whatever the landing is.
    func hold(_ text: String, from source: YapSilentFeature) { land(text, from: source) }

    private func land(_ text: String, from source: YapSilentFeature? = nil) {
        // Nothing waits in front of it, and what was thrown away is let go of.
        if proof.state == .empty { proofSources = [] }
        if let source { proofSources.insert(source) }
        proof.land(text)
    }

    /// Asks again whether what the suite put on the strip may still be there: the lock may have gone
    /// on, or the field become a password's, without a word to the keyboard.
    private func recheckProof() {
        guard !proofSources.isEmpty else { return }
        guard let session, fieldSensitivity?() ?? .ordinary == .ordinary else { return clearProof() }
        session.silent.gateMayHaveChanged()
    }

    /// `false` when what was on the strip had to go just now.
    private func mayUseProof() -> Bool {
        guard !proofSources.isEmpty else { return true }
        recheckProof()
        guard proofSources.isEmpty else { return true }
        session?.feedback.refused()
        return false
    }

    /// The suite may do less than it could. A strip with words of something that is closed goes as a
    /// whole, with a dictation that landed behind them. A dictation alone is none of the suite's.
    func dropProof(unless isAllowed: (YapSilentFeature) -> Bool) {
        if !proofSources.allSatisfy(isAllowed) { clearProof() }
    }

    private func clearProof() {
        proofSources = []
        if proof != YapProofStrip() { proof.reset() }
    }

    private func finish(_ outcome: YapProofStrip.Outcome) {
        // It is in the text now, and none of it is left here.
        if proof == YapProofStrip() { proofSources = [] }
        switch outcome {
        case .none: break
        case .insert(let text): onInsertDictation?(text)
        case .discard: session?.feedback.sweepDeleted()
        }
    }

    /// What else a word on the strip may have been, and the same word with its other case.
    public func replacements(for word: Int) -> [String] {
        guard proof.words.indices.contains(word) else { return [] }
        let text = proof.words[word].text.trimmingCharacters(in: .punctuationCharacters)
        guard let first = text.first else { return [] }
        let recased = (first.isUppercase ? first.lowercased() : first.uppercased()) + text.dropFirst()
        var offered = session?.reed.alternates(for: text) ?? []
        if recased != text { offered.append(recased) }
        return offered
    }

    // MARK: - Wear

    /// Presses and misses are counted where something is drawn from them, and where the Studio
    /// has a use for them: not on a keyboard nobody has changed.
    private var tracksWear: Bool { store != nil && !customization.isStudioUntouched }

    private var unsavedPresses: [String: Int] = [:]
    private var unsavedHits: [(letter: String, missed: Bool)] = []
    /// The letter typed last, until it is known to have been the one that was meant.
    private var unsettledLetter: String?
    private var deletedLetter: String?

    /// A key was typed. Counts only: which came after which is not kept.
    func noteKey(_ key: YapKeySpec) {
        guard tracksWear, !isRestricted, !isPrivacyLocked else { return }
        let name = YapKeycapCraftLayers.wearName(of: key)
        if customization.craft.patinaEnabled {
            wear.patina.recordPress(name, isSensitiveField: false)
            unsavedPresses[name, default: 0] += 1
        }
        guard isLearning else { return }
        switch key.role {
        case .delete:
            deletedLetter = unsettledLetter
            unsettledLetter = nil
        case .character where key.isLetter:
            if let deletedLetter {
                // It was put right at once: this is the letter that was meant.
                note(name, missed: deletedLetter != name)
                self.deletedLetter = nil
            } else {
                if let unsettledLetter { note(unsettledLetter, missed: false) }
                unsettledLetter = name
            }
        default:
            if let unsettledLetter { note(unsettledLetter, missed: false) }
            unsettledLetter = nil
            deletedLetter = nil
        }
    }

    private func note(_ letter: String, missed: Bool) {
        wear.accuracy.record(letter, missed: missed, isSensitiveField: false)
        if unsavedHits.count < 4_000 { unsavedHits.append((letter, missed)) }
    }

    func shine(for name: String) -> Double { wear.patina.shine(for: name) }

    /// How much of each letter's legend is left, on a keyboard that goes blank as it is learned.
    var legendOpacities: [String: Double] {
        guard customization.craft.legendStyle == .graduatedBlank else { return [:] }
        return YapGraduatedBlankCalculator.opacities(history: wear.accuracy, layout: customization.layout.alphaLayout)
    }

    private func saveWear() {
        unsettledLetter = nil
        deletedLetter = nil
        guard !isPrivacyLocked else {
            unsavedPresses = [:]
            unsavedHits = []
            return
        }
        guard let store, hasFullAccess, !unsavedPresses.isEmpty || !unsavedHits.isEmpty else { return }
        let presses = unsavedPresses, hits = unsavedHits, countsPresses = customization.craft.patinaEnabled
        unsavedPresses = [:]
        unsavedHits = []
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving key wear") { expired in
            guard !expired else { return }
            _ = try? store.updateKeycapWear { wear in
                if countsPresses { wear.patina.isEnabled = true }
                for (key, count) in presses { wear.patina.recordPress(key, times: count, isSensitiveField: false) }
                for hit in hits { wear.accuracy.record(hit.letter, missed: hit.missed, isSensitiveField: false) }
            }
        }
    }

    /// "Reset Keyboard Dictionary": new keycaps, and nothing known of which are missed.
    func forgetLearning() {
        unsavedPresses = [:]
        unsavedHits = []
        wear.reset()
        onWearChange?()
        guard let store else { return }
        queue.async { try? store.resetKeycapWear() }
    }

    /// Whether the dictionary was reset while no keyboard was up to hear of it. What is kept in
    /// files has to go then too. Says so once.
    func missedReset(generation: Int) -> Bool {
        guard let memory, generation > memory.resetGeneration else { return false }
        memory.resetGeneration = generation
        return true
    }
}

// MARK: - The Text Field, With a Tape on It

/// Passes everything on to the text field, and while a tape is kept says exactly what went in
/// and what came out. With none it adds one test to a key press.
final class YapTapingBridge: YapTextInputBridge {
    private let field: any YapTextInputBridge
    var isTaping = false
    var onChange: ((_ deleted: String, _ inserted: String) -> Void)?
    /// The text before the cursor through a run of deletes: the app shows each a moment late.
    private var mirror: String?

    init(_ field: any YapTextInputBridge) {
        self.field = field
    }

    /// The run is over. What the app shows is asked for again.
    func settle() { mirror = nil }

    var documentContextBeforeInput: String? { field.documentContextBeforeInput }
    var documentContextAfterInput: String? { field.documentContextAfterInput }
    var selectedText: String? { field.selectedText }
    var hasText: Bool { field.hasText }
    var documentIdentifier: String? { field.documentIdentifier }

    func insertText(_ text: String) {
        guard isTaping else { return field.insertText(text) }
        let replaced = field.selectedText ?? ""
        field.insertText(text)
        mirror? += text
        onChange?(replaced, text)
    }

    func deleteBackward() {
        guard isTaping else { return field.deleteBackward() }
        var removed = mirror == nil ? field.selectedText ?? "" : ""
        if removed.isEmpty {
            if mirror == nil { mirror = field.documentContextBeforeInput ?? "" }
            removed = mirror?.popLast().map(String.init) ?? ""
        }
        field.deleteBackward()
        onChange?(removed, "")
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        field.adjustTextPosition(byCharacterOffset: offset)
    }

    // Not on the tape while it may still change: what stays of it is a dictation, and noted
    // as one.
    var supportsMarkedText: Bool { field.supportsMarkedText }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        field.setMarkedText(markedText, selectedRange: selectedRange)
    }
    func unmarkText() { field.unmarkText() }
}
