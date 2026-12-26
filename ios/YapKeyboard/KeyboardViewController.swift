import Combine
import UIKit
import SwiftUI
import UniformTypeIdentifiers
import YapCore

/// State for the keyboard extension. Talks to the host app only through the App Group
/// store and Darwin notifications, and never waits on it without a deadline.
@MainActor
final class KeyboardExtensionViewModel: ObservableObject {
    @Published var phase: YapKeyboardVoicePhase = .needsWake {
        didSet { idlePhaseGeneration &+= 1 }
    }
    @Published var liveText: String = ""
    @Published var audioLevel: Double = 0
    @Published var note: String?
    /// The dictation inserted last, for Copy and Insert Again.
    @Published var lastResult: String?
    /// A dictation was just inserted and the bar offers what can be done with it.
    @Published var showsResultActions: Bool = false
    /// A finished dictation that is waiting for Insert or Discard, because the cursor may
    /// no longer be where it was asked for.
    @Published private(set) var pendingText: String?
    /// The dictation that was cancelled a moment ago, for as long as Undo can bring it back.
    @Published private(set) var cancelledTake: YapCancelledTake?
    /// What the bar says of a Scratchpad draft. Never while there is a cancelled dictation there.
    @Published private(set) var draftBar: YapDraftBar?
    /// Where the words of the dictation being taken go.
    @Published private(set) var destination = YapDictationBar.Destination.field
    /// How many hands-free dictations there were before this one.
    @Published private(set) var takesSoFar = 0
    @Published var settings: YapSettings {
        didSet {
            settingsGeneration &+= 1
            sendTracker.isPrivacyLocked = settings.privacyLockEnabled
            if settings.privacyLockEnabled {
                cadence.isBlocked = true
                dropWhatWaits()
                dropAftermath()
            }
            onPrivacyLockChanged?(settings.privacyLockEnabled)
        }
    }
    /// Settings → Keyboard as this keyboard goes by it: what Yap last saved, with the profile a
    /// Shortcut or a Focus has set laid over it. Read from the shared store when the keyboard
    /// is built, when it appears, as the field changes, and the moment Yap says a switch was
    /// flipped (`keyboardPreferencesChanged`).
    @Published private(set) var keyboardPreferences: YapKeyboardPreferences
    /// The same as the user saved it, which no profile ever changes.
    private(set) var savedKeyboardPreferences = YapKeyboardPreferences.default
    /// The profile that is laid over it now.
    private(set) var profileOverride: YapKeyboardProfileOverride?
    private var overrideExpiry: Task<Void, Never>?
    /// The transcript Catch-Up sums up. Empty until the Catch-Up drawer is opened: up to
    /// 500 turns are not decoded for a keyboard that is only being dictated into.
    @Published private(set) var turns: [YapTranscriptTurn] = []
    @Published var hasFullAccess: Bool = false
    @Published var needsInputModeSwitchKey: Bool = true
    @Published var canUndo: Bool = false
    /// The dictation in the field went in by itself: Undo leads the bar.
    @Published private(set) var offersUndoFirst: Bool = false
    @Published var isCompact: Bool = false

    /// Inserts text at the cursor and returns whether the keyboard is on screen to receive it.
    var insertText: ((String) -> Bool)?
    /// Which document the cursor is in right now, and the text in front of it.
    var currentAnchor: (() -> YapDocumentAnchor)?
    /// Only which document the cursor is in. Asked for every key that is typed, where
    /// the whole anchor, with the text before the cursor and its hash, would be wasted.
    var currentDocumentID: (() -> String?)?
    /// The text in front of the cursor, as the app hands it to the keyboard.
    var contextBeforeInput: (() -> String?)?
    /// How much text is in the field. Only asked for while a dictation waits to be sent.
    var currentFieldExtent: (() -> FieldExtent?)?
    /// Whether the field may hold a password, a code or an identifier. No dictation is timed
    /// there, nor where nobody can say.
    var isSensitiveField: (() -> Bool)?
    /// What kind of field the cursor is in right now. Nothing of a dictation is typed or copied
    /// but in an ordinary one, nor is one started, and one that nobody can say is none.
    var fieldSensitivity: (() -> YapFieldSensitivity)?
    private var isInOrdinaryField: Bool { fieldSensitivity?() == .ordinary }
    /// The keyboard preferences are not what they were: the typing session takes them.
    /// Handed the ones that were in effect before.
    var onKeyboardPreferencesChanged: ((_ previous: YapKeyboardPreferences) -> Void)?
    /// Privacy Lock as it is now: the typing session notes nothing while it is on.
    var onPrivacyLockChanged: ((Bool) -> Void)?
    /// `settings` was read since the keyboard came up. While it was away the lock may have been
    /// turned on, and what `settings` says of it until then is what it was before.
    private(set) var knowsPrivacyLock = false
    /// It was read after the keyboard had come up. What waited for that comes after it.
    var onPrivacyLockKnown: (() -> Void)?
    /// Yap saved something the keyboard goes by, in this file or in one beside it.
    var onKeyboardFilesChanged: (() -> Void)?
    /// A dictation is about to go in: the Studio may change it, hold it or have it pick a word.
    var dictationArrives: ((String) -> YapKeyboardStudio.Arrival)?
    /// Puts the words heard so far in the field, where they may still change. Says whether they
    /// are there. Where they are not they show on the bar alone, as they always have.
    var stageInk: ((String) -> Bool)?
    /// Looks at the field, and says what became of those words.
    var inkState: (() -> InkState)?
    /// The words that are in the field stay as they are.
    var leaveInk: (() -> Void)?
    /// They are taken out again.
    var discardInk: (() -> Void)?
    /// The keyboard put something on the clipboard.
    var onOwnCopy: (() -> Void)?
    /// Every couple of seconds while the keyboard is up.
    var onHeartbeat: (() -> Void)?
    /// Yap changed its store: there may be something new from the Mac.
    var onStoreUpdated: (() -> Void)?
    /// Which note is spoken into from now on. `nil` when none is any more.
    var onNoteDictation: ((UUID?) -> Void)?
    /// The notes on this keyboard, which are where the Scratchpad drafts are. They ask Privacy Lock
    /// themselves, every time, and answer nothing at all once it is on.
    struct Drafts {
        /// Opens the pad on a draft, which need not be there yet.
        var open: (UUID) -> Void
        /// The pad goes when there is nothing on it.
        var closeIfBlank: () -> Void
        /// The keys are back.
        var close: () -> Void
        var isOpen: (UUID) -> Bool
        /// The draft that is open on the pad, to be spoken into. `nil` when none is, or it may not be.
        var openID: () -> UUID?
        var save: (_ text: String, _ id: UUID, _ done: @escaping @MainActor (Bool) -> Void) -> Void
        var read: (_ id: UUID, _ done: @escaping @MainActor ((text: String, state: YapNoteDraft.State)?) -> Void) -> Void
        var mark: (UUID, YapNoteDraft.State) -> Void
    }
    var drafts: Drafts?
    /// Takes the last insertion back out of the field. Says whether it is out.
    var takeBackInsertion: (() -> Bool)?
    /// Opens the host app. The completion reports whether iOS accepted the request.
    var openHostApp: ((URL, @escaping (Bool) -> Void) -> Void)?
    var openSystemSettings: (() -> Void)?

    private let store: YapSharedStore
    /// The diagnostic log that goes with `store`. `nil` for Yap's shared one, which is
    /// not made until there is a line to write to it.
    private let diagnostics: YapDiagnosticLog?
    /// Serial utility queue for non-critical App Group disk I/O (setup status, presence
    /// heartbeats, periodic preference checks, diagnostic logs) so cold-start presentation
    /// and 120Hz typing never stall the main thread on filesystem calls.
    private let ioQueue = DispatchQueue(label: "app.yap.keyboard.io", qos: .utility)
    private var preferencesReloadInFlight = false
    /// Goes up with every read of the settings: an answer that is overtaken is dropped.
    private var settingsReads: UInt64 = 0
    private var warmthCheckInFlight = false
    /// Monotonic main-actor generation counters so an older queued `ioQueue` read can
    /// never overwrite a newer synchronous notification read or local write.
    private var settingsGeneration: UInt64 = 0
    private var keyboardPreferencesGeneration: UInt64 = 0
    private var idlePhaseGeneration: UInt64 = 0
    private var activeRequest: YapKeyboardPendingRequest?
    /// The last dictation, when the keyboard has stopped waiting for its text. It may still come,
    /// and is then offered (`takeOverdue`).
    private var overdue: YapKeyboardPendingRequest?
    /// What of its words was in the field by then.
    private var overdueInk: String?
    /// The overdue one that Privacy Lock had the keyboard forget. Yap may still be reading it.
    private var droppedOverdue: UUID?
    /// The dictation that was asked for on this keyboard, which has been on screen ever since.
    private var uninterruptedRequest: UUID?
    /// When Yap was asked to finish the dictation that is being waited for. `nil` while nobody
    /// waits.
    private(set) var finishAskedAt: Date?
    private var lastHandledFinalId: UUID?
    enum InkState {
        case none
        case live
        /// The app made a mess of them. Nothing may be put in there without asking.
        case untidy
    }

    /// The dictation whose words are in the field while it is taken.
    private var inkRequest: UUID?
    /// What stayed in the field of that dictation when the user typed on, or left.
    private var inkLeft: String?
    /// What goes in now takes the place of those words.
    private(set) var landsInk = false
    /// What waits behind Insert and Discard is in Yap's history. A lip-read sentence is not.
    private var pendingIsInHistory = true
    private var undo = YapKeyboardUndoStack()
    private var undoCheck: Task<Void, Never>?
    private var lastOwnEditAt = Date.distantPast
    private var watchdog: Task<Void, Never>?
    private var noteTask: Task<Void, Never>?
    private var warmthTimer: Timer?
    private var observerTokens: [(UUID, YapDarwinNotification)] = []
    private var keyboardPreferencesLoadedAt = Date.distantPast
    /// When `settings` was last read from the shared store.
    private var settingsLoadedAt = Date.distantPast
    /// The Catch-Up drawer has been opened since the keyboard appeared: turns are kept up
    /// to date from here on.
    private var wantsTurns = false
    /// Goes up with every read of the turns, so an older read that finishes late is dropped.
    private var turnsRequest = 0
    /// When the keyboard last sent the user to Yap to wake the microphone.
    private var lastWakeRequestedAt: Date?
    private(set) var isVisible = false
    /// The keyboard has finished appearing, so the text field it types into is known.
    private var isOnScreen = false
    private var lastDeliveryAt = Date.distantPast
    private var presenceTimer: Timer?
    /// The field the presence stamp last named.
    private var presenceAnchor: YapDocumentAnchor?
    /// The last Action Button dictation this keyboard dealt with.
    private var lastHandledDeliveryId: UUID?

    /// Lengths, never the text itself.
    struct FieldExtent {
        var before: Int
        var after: Int
        /// Everything in the field is selected: if it goes, it was cut or typed over.
        var isAllSelected: Bool
    }

    /// Times each dictation from its start to its send. See `YapDictationSendLatencyStore`.
    private var sendTracker = YapDictationSendSessionTracker()
    /// The field the dictation being timed went into.
    private var sendDocumentID: String?
    private var sendFieldWasAllSelected = false
    private var lastDeleteAt = -Double.infinity
    private var sendRecheck: Task<Void, Never>?
    /// The draft that was typed into the field, until it is sent.
    private var pastedDraft: YapPastedDraft?
    /// Since when the draft on the bar has been offered. Not for ever, from one app to the next.
    private var readySince = Date()
    /// What `cancelledTake` and `draftBar` say goes by itself.
    private var aftermath: Task<Void, Never>?
    /// The cancelled dictation that Yap has been asked to read after all.
    private var restoring: (requestID: UUID, take: YapCancelledTake)?
    private let memory: YapKeyboardMemory
    /// Times how fast the letter keys are typed on. See `YapTypingCadenceTracker`.
    private var cadence = YapTypingCadenceTracker()
    /// An app may take this long to show that Delete emptied the field.
    private static let deleteSettleSeconds: Double = 1

    /// A request older than this is abandoned rather than resumed: the longest dictation there
    /// is, and a while to come back to it.
    private static let requestLifetime: TimeInterval = 12 * 60
    /// What was read from the store this recently is not read again as the keyboard
    /// appears: the view model is built a few milliseconds before `keyboardWillAppear`, and
    /// decoding the same files twice on the main thread is time the first frame waits for.
    private static let launchFreshness: TimeInterval = 1

    /// - Parameters:
    ///   - store: the shared store the keyboard reads and writes. Yap's, in the extension.
    ///   - diagnostics: the log in that store. `nil` for Yap's shared log.
    init(store: YapSharedStore, diagnostics: YapDiagnosticLog?) {
        self.store = store
        self.diagnostics = diagnostics
        memory = YapKeyboardMemory(store: store)
        takesSoFar = memory.handsFreeTakes
        // Read once, here. The turns are not: see `loadTurnsIfNeeded()`.
        let loadedSettings = store.loadSettings()
        self.settings = loadedSettings
        // With no preferences saved yet, "Auto-Listen on Keyboard Open" comes from the
        // settings just read, not from a second decode of the same file.
        self.keyboardPreferences = store.loadKeyboardPreferences(fallbackSettings: loadedSettings)
        let now = Date()
        settingsLoadedAt = now
        keyboardPreferencesLoadedAt = now
        savedKeyboardPreferences = keyboardPreferences
        profileOverride = YapKeyboardProfileOverrideStore(store: store).activeOverride(now: now)
        keyboardPreferences = Self.preferences(savedKeyboardPreferences, under: profileOverride)
        sendTracker.isPrivacyLocked = loadedSettings.privacyLockEnabled
        observeBridge()
    }

    deinit {
        warmthTimer?.invalidate()
        presenceTimer?.invalidate()
        undoCheck?.cancel()
        sendRecheck?.cancel()
        watchdog?.cancel()
        noteTask?.cancel()
        aftermath?.cancel()
        overrideExpiry?.cancel()
        for (token, name) in observerTokens {
            YapDarwinNotifier.shared.removeObserver(token, for: name)
        }
    }

    /// The photos in the keyboard's store, for the Catch-Up recap. Read when one is made.
    var visualMoments: @Sendable () -> [YapVisualMoment] {
        let store = self.store
        return { store.loadVisualMoments() }
    }

    // MARK: - Lifecycle

    func keyboardWillAppear() {
        isVisible = true
        // Both were read when the view model was built, a moment ago, the first time
        // through. After that the keyboard has been away and they are read again.
        reloadSettings(minimumInterval: Self.launchFreshness)
        reloadKeyboardPreferences(minimumInterval: Self.launchFreshness)
        // Now, and not with the rest of what is read: a profile that ran out while the keyboard
        // was away must not be on its first frame.
        refreshProfileOverride()
        let fullAccess = hasFullAccess
        let wokeAt = lastWakeRequestedAt
        if wokeAt != nil {
            lastWakeRequestedAt = nil
        }
        // Defer non-essential App Group writes and diagnostic logs off the first frame.
        let store = self.store
        let diagnostics = self.diagnostics
        ioQueue.async {
            if fullAccess {
                store.saveKeyboardSetupStatus(YapKeyboardSetupStatus(hasFullAccess: fullAccess))
                let warm = store.isBridgeWarm()
                let logger = diagnostics ?? .shared
                if let wokeAt {
                    logger.log(.keyboard, "wake.returned", [
                        "warm": warm,
                        "seconds": Int(Date().timeIntervalSince(wokeAt))
                    ])
                }
                logger.log(.keyboard, "appear", ["full_access": fullAccess, "warm": warm])
            }
        }
        if fullAccess { adoptSavedRequest() }
        // Before the first frame: Privacy Lock may have been turned on while the keyboard was away.
        dropWhatWaitsIfLocked()
        refreshSession()
        warmthTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshIdlePhaseAsync()
                // Yap says so when it is done. In case that was missed.
                if self?.overdue != nil { self?.refreshSession() }
                self?.onHeartbeat?()
            }
        }
        timer.tolerance = 0.5
        warmthTimer = timer
    }

    /// The dictation as the shared store has it. The keyboard process may have been recreated
    /// while Yap was in front, or this is the keyboard in another app than the one the dictation
    /// was asked for in: either way the session is picked up where it is.
    private func adoptSavedRequest() {
        let saved = store.loadPendingKeyboardRequest()
        if let mine = activeRequest, saved?.id != mine.id {
            // The keyboard in another app took this one over, and is done with it. The text is
            // not put in here as well.
            log("request.gone", ["request": mine.id])
            endInk()
            activeRequest = nil
            destination = .field
            onNoteDictation?(nil)
            liveText = ""
            audioLevel = 0
            watchdog?.cancel()
            watchdog = nil
            finishAskedAt = nil
        }
        if let late = overdue, saved?.id != late.id {
            overdue = nil
            overdueInk = nil
        }
        if let mine = activeRequest, mine.anchor != nil, inkLeft == nil, let saved, saved.anchor == nil {
            // The user has been in another field with it since.
            activeRequest = saved
        }
        guard activeRequest == nil, let saved else { return }
        if saved.gaveUpAt != nil {
            if overdue == nil { overdue = saved }
        } else if Date().timeIntervalSince1970 - saved.startedAt < Self.requestLifetime {
            activeRequest = saved
            destination = .init(noteID: saved.noteID, isDraft: saved.isDraft)
            onNoteDictation?(saved.noteID)
        }
    }

    /// The keyboard is fully on screen and its text field is known: a dictation that
    /// finished while it was away can be placed now.
    func keyboardDidAppear() {
        isOnScreen = true
        countWakeReturn()
        beginPresence()
        if knowsPrivacyLock { placeWhatWaited() } else { refreshSession() }
    }

    /// Once the keyboard is on screen and has read how Privacy Lock stands, whichever comes last.
    /// What a delivery may do beside typing the text is up to the settings: it waits for them.
    private func placeWhatWaited() {
        guard isOnScreen, knowsPrivacyLock else { return }
        refreshSession()
        dropUnansweredLipReading()
        settleContinuedDraft()
        // One that was posted while the keyboard was still coming up.
        handleDirectDelivery()
    }

    func keyboardDidDisappear() {
        isVisible = false
        isOnScreen = false
        uninterruptedRequest = nil
        // Yap may change them before the keyboard is back: they are read again then, however
        // soon that is, and an answer that is still on its way is not waited for.
        knowsPrivacyLock = false
        settingsLoadedAt = .distantPast
        settingsReads &+= 1
        overrideExpiry?.cancel()
        warmthTimer?.invalidate()
        warmthTimer = nil
        endPresence()
        stopTimingSend()
        saveCadence(cadence.finish())
        cadence.isBlocked = true
        // The next field starts clean: nothing to undo there, and no result to act on.
        undoCheck?.cancel()
        undo.removeAll()
        if canUndo { canUndo = false }
        if offersUndoFirst { offersUndoFirst = false }
        if showsResultActions { showsResultActions = false }
        // A draft that is ready may be for the next chat: it is offered there. Only which one it is
        // is written down.
        if case .ready(let id)? = draftBar, activeRequest == nil, overdue == nil, mayUseDrafts {
            store.savePendingKeyboardRequest(YapKeyboardPendingRequest(
                startedAt: readySince, noteID: id, isDraft: true, isContinued: true))
        }
        dropAftermath()
        // The transcript is the largest thing the keyboard holds. It goes with the keyboard
        // and is read again if Catch-Up is opened next time.
        wantsTurns = false
        turnsRequest += 1
        if !turns.isEmpty { turns = [] }
        let busy = phase.isBusy
        let fullAccess = hasFullAccess
        let diagnostics = self.diagnostics
        ioQueue.async {
            guard fullAccess else { return }
            (diagnostics ?? .shared).log(.keyboard, "disappear", ["busy": busy])
        }
    }

    // MARK: - Settings And Turns From The Shared Store

    /// Reads `YapSettings` again, unless it was read more recently than `minimumInterval`.
    func reloadSettings(minimumInterval: TimeInterval = 0) {
        let now = Date()
        let age = now.timeIntervalSince(settingsLoadedAt)
        guard age < 0 || age >= minimumInterval else {
            knowsPrivacyLock = isVisible
            return
        }
        // What is read while the keyboard is away does not save it the reading when it is back.
        settingsLoadedAt = isVisible ? now : .distantPast
        settingsReads &+= 1
        settingsGeneration &+= 1
        if minimumInterval > 0 {
            let read = settingsReads, generation = settingsGeneration
            let store = self.store
            ioQueue.async { [weak self] in
                let loaded = store.loadSettings()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.settingsReads == read else { return }
                        guard self.settingsGeneration == generation else {
                            // Changed from here while it was read. This may be from before that,
                            // and the lock is not known yet: once more.
                            self.settingsLoadedAt = .distantPast
                            return self.reloadSettings(minimumInterval: minimumInterval)
                        }
                        self.adopt(loaded)
                    }
                }
            }
            return
        }
        adopt(store.loadSettings())
    }

    /// The settings as they are in the store at this moment.
    private func adopt(_ loaded: YapSettings) {
        if loaded != settings { settings = loaded }
        dropWhatWaitsIfLocked()
        guard isVisible, !knowsPrivacyLock else { return }
        knowsPrivacyLock = true
        onPrivacyLockKnown?()
        // Catch-Up was opened before.
        reloadTurns()
        placeWhatWaited()
    }

    /// Memory is short: the transcript goes. It is read again if Catch-Up is still open
    /// when the store next changes, or is opened again.
    func releaseMemory() {
        wantsTurns = false
        turnsRequest += 1
        if !turns.isEmpty { turns = [] }
    }

    /// The Catch-Up drawer was opened: the transcript is wanted now, and kept current until
    /// the keyboard goes away.
    func loadTurnsIfNeeded() {
        guard !wantsTurns else { return }
        wantsTurns = true
        reloadTurns()
    }

    /// Reads the turns off the main thread. Decoding hundreds of them takes long enough to
    /// drop frames, and a keyboard that stalls while it is coming up is taken away.
    private func reloadTurns() {
        guard wantsTurns, hasFullAccess, knowsPrivacyLock else { return }
        turnsRequest += 1
        let request = turnsRequest
        let store = self.store
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let loaded = store.loadTurns()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.wantsTurns, self.turnsRequest == request else { return }
                    if self.turns != loaded { self.turns = loaded }
                }
            }
        }
    }

    /// A dictation started by waking Yap counts how often the keyboard has appeared since:
    /// only the first time back is it likely to be the field the user left.
    private func countWakeReturn() {
        guard var request = activeRequest, var wake = request.wake else { return }
        wake.appearances += 1
        request.wake = wake
        activeRequest = request
        store.savePendingKeyboardRequest(request)
    }

    // MARK: - Presence (Action Button Straight Into This Keyboard)

    /// Says "there is a cursor here" for as long as the keyboard is on screen, so an
    /// Action Button dictation can be typed into the app in front. Needs Full Access, like
    /// everything that reaches Yap.
    private func beginPresence() {
        guard hasFullAccess else { return }
        stampPresence()
        presenceTimer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: YapActiveKeyboardPresence.heartbeatInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stampPresence()
            }
        }
        timer.tolerance = 0.5
        presenceTimer = timer
    }

    private func stampPresence() {
        guard hasFullAccess, isVisible, isOnScreen else { return }
        let anchor = currentAnchor?()
        presenceAnchor = anchor
        let presence = YapActiveKeyboardPresence(isVisible: true, anchor: anchor)
        let store = self.store
        ioQueue.async {
            store.saveActiveKeyboardPresence(presence)
        }
    }

    private func endPresence() {
        presenceTimer?.invalidate()
        presenceTimer = nil
        presenceAnchor = nil
        guard hasFullAccess else { return }
        let store = self.store
        ioQueue.async {
            store.saveActiveKeyboardPresence(YapActiveKeyboardPresence(isVisible: false))
        }
    }

    /// Yap has an Action Button dictation for the keyboard on screen. It is typed at the
    /// cursor when this is the field Yap saw the keyboard in; if the cursor has moved to
    /// another field since, it waits behind Insert and Discard instead. Either way Yap is
    /// told, so it does not send the same text to the Mac as well.
    func handleDirectDelivery() {
        // Not yet: `placeWhatWaited` is back here as soon as it is known.
        guard knowsPrivacyLock, hasFullAccess, let delivery = store.loadKeyboardDelivery() else { return }
        let current = currentAnchor?() ?? YapDocumentAnchor(documentID: nil, contextBeforeInput: nil)
        var acceptance = YapKeyboardDirectInsert.accept(
            delivery,
            current: current,
            isOnScreen: isVisible && isOnScreen,
            handled: lastHandledDeliveryId
        )
        // Yap names the document alone, and a page has one for all of its fields. This is not the
        // one it saw the keyboard in.
        if acceptance == .insert, presenceAnchor?.isAnotherField(than: current) == true { acceptance = .askFirst }
        // Left where it is when it is not for this keyboard: Yap withdraws it.
        guard acceptance != .ignore, store.consumeKeyboardDelivery()?.id == delivery.id else { return }
        lastHandledDeliveryId = delivery.id
        // It started outside this keyboard, at a time that is not known here.
        stopTimingSend()

        switch acceptance {
        case .insert:
            // Anything still waiting behind Insert and Discard makes way; it stays in
            // Yap's history.
            pendingText = nil
            deliver(delivery.text, offersUndo: true, copies: false)
            store.saveKeyboardDeliveryAck(YapKeyboardDeliveryAck(
                id: delivery.id,
                outcome: showsResultActions ? .inserted : .ignored
            ))
            log("direct.insert", ["chars": delivery.text.count, "inserted": showsResultActions])
        case .askFirst:
            // One that may not wait here goes where it would with no keyboard up.
            let waits = offer(delivery.text)
            store.saveKeyboardDeliveryAck(YapKeyboardDeliveryAck(id: delivery.id, outcome: waits ? .pending : .ignored))
            log("direct.ask", ["chars": delivery.text.count, "waits": waits])
        case .ignore:
            break
        }
    }

    /// Reads Settings → Keyboard again and, when anything in it changed, hands it on.
    ///
    /// - Parameter minimumInterval: skip the read when the last one was more recent than
    ///   this. `textDidChange` passes one: it fires for every key, and the Darwin
    ///   notification is what carries a change that is made while the keyboard is up.
    func reloadKeyboardPreferences(minimumInterval: TimeInterval = 0) {
        let now = Date()
        guard now.timeIntervalSince(keyboardPreferencesLoadedAt) >= minimumInterval else { return }
        keyboardPreferencesLoadedAt = now
        if minimumInterval > 0 {
            // Periodic check from `textDidChange` / `keyboardWillAppear`: keep disk I/O off the main thread.
            guard !preferencesReloadInFlight else { return }
            preferencesReloadInFlight = true
            keyboardPreferencesGeneration &+= 1
            let generation = keyboardPreferencesGeneration
            let store = self.store
            ioQueue.async { [weak self] in
                let loaded = store.loadKeyboardPreferences()
                let active = YapKeyboardProfileOverrideStore(store: store).activeOverride()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.preferencesReloadInFlight = false
                        guard self.keyboardPreferencesGeneration == generation else { return }
                        self.adopt(loaded, under: active)
                    }
                }
            }
            return
        }
        keyboardPreferencesGeneration &+= 1
        let loaded = store.loadKeyboardPreferences()
        let previous = keyboardPreferences
        guard take(loaded, under: YapKeyboardProfileOverrideStore(store: store).activeOverride()) else {
            // Nothing in this file, but it may be one beside it that was saved.
            onKeyboardFilesChanged?()
            return
        }
        onKeyboardPreferencesChanged?(previous)
        onKeyboardFilesChanged?()
    }

    private func adopt(_ loaded: YapKeyboardPreferences, under active: YapKeyboardProfileOverride?) {
        let previous = keyboardPreferences
        if take(loaded, under: active) { onKeyboardPreferencesChanged?(previous) }
    }

    /// Returns whether the keyboard has anything new to go by.
    private func take(_ loaded: YapKeyboardPreferences, under active: YapKeyboardProfileOverride?) -> Bool {
        savedKeyboardPreferences = loaded
        profileOverride = active
        awaitExpiry()
        let effective = Self.preferences(loaded, under: active)
        guard effective != keyboardPreferences else { return false }
        keyboardPreferences = effective
        log("preferences_changed", [
            "generation": loaded.dictionaryResetGeneration, "profile": active?.presetID.rawValue
        ])
        return true
    }

    /// What is saved, with the profile laid over it. A copy: nothing of it is written back.
    private static func preferences(
        _ saved: YapKeyboardPreferences, under active: YapKeyboardProfileOverride?
    ) -> YapKeyboardPreferences {
        (active?.applied(to: saved) ?? saved).followingBlend
    }

    // MARK: - A Shortcut's or a Focus's Profile

    /// Reads which profile stands now and goes by it, or by the user's own settings again. One
    /// small file, and none at all for most: it is read right here.
    func refreshProfileOverride() {
        adopt(savedKeyboardPreferences, under: YapKeyboardProfileOverrideStore(store: store).activeOverride())
    }

    /// A profile that runs out while the keyboard is up goes then, with nothing posted for it.
    private func awaitExpiry() {
        overrideExpiry?.cancel()
        overrideExpiry = nil
        guard isVisible, let expiresAt = profileOverride?.expiresAt else { return }
        let wait = max(expiresAt.timeIntervalSinceNow, 0) + 0.05
        overrideExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.refreshProfileOverride()
        }
    }

    // MARK: - What Is Set on the Keyboard Itself

    /// The blend slider, moved on the keyboard. It is the same one as in the Studio, and is
    /// saved there; under a profile, or without Full Access, it holds for as long as the
    /// keyboard is up.
    func setBlend(_ blend: Double?) {
        guard keyboardPreferences.customization.fusion.blend != blend else { return }
        let previous = keyboardPreferences
        let isSaved = profileOverride == nil
        if isSaved {
            savedKeyboardPreferences.customization.fusion.blend = blend
            keyboardPreferences = Self.preferences(savedKeyboardPreferences, under: nil)
        } else {
            keyboardPreferences.customization.fusion.blend = blend
            keyboardPreferences = keyboardPreferences.followingBlend
        }
        // An older read that is still on its way must not put the slider back.
        keyboardPreferencesGeneration &+= 1
        onKeyboardPreferencesChanged?(previous)
        guard isSaved, hasFullAccess else { return }
        blendSave?.cancel()
        let store = self.store
        let ioQueue = self.ioQueue
        blendSave = Task { @MainActor in
            // A finger on the slider sets it many times a second.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            ioQueue.async { _ = store.updateKeyboardPreferences { $0.customization.fusion.blend = blend } }
        }
    }

    private var blendSave: Task<Void, Never>?

    /// "Hide Indicator" on the bar: the switch in the Studio, turned off from here. It is no part
    /// of a Shortcut's profile, so it is saved whichever one is on. Without Full Access it holds
    /// for as long as the keyboard is up.
    func hideLearningIndicator() {
        guard keyboardPreferences.customization.fields.showsLearningLamp else { return }
        let previous = keyboardPreferences
        savedKeyboardPreferences.customization.fields.showsLearningLamp = false
        keyboardPreferences.customization.fields.showsLearningLamp = false
        // An older read that is still on its way must not bring it back.
        keyboardPreferencesGeneration &+= 1
        onKeyboardPreferencesChanged?(previous)
        guard hasFullAccess else { return }
        let store = self.store
        ioQueue.async { _ = store.updateKeyboardPreferences { $0.customization.fields.showsLearningLamp = false } }
    }

    /// The bar was pulled down to Reed, or back up. The Studio's switch says the same
    /// afterwards. Returns whether anything will: without Full Access nothing can be saved.
    func reedPulled(_ isReed: Bool) -> Bool {
        // The user wanted it another way for now. Their own setting, and the profile, stand.
        guard profileOverride == nil else { return true }
        guard hasFullAccess else { return false }
        if isReed {
            if !savedKeyboardPreferences.startsInReed { setBlend(YapKeyboardBlend.reed) }
        } else if savedKeyboardPreferences.startsInReed {
            // As the Studio's switch leaves it. For someone whose keyboard is the voice-only one
            // that would take the letters away as well, so there it is the letters' end instead.
            setBlend(savedKeyboardPreferences.defaultDeckMode == .abc ? nil : 1)
        }
        return true
    }

    /// Called ~220 ms after the keyboard appears. Starts listening only when the bridge is
    /// already warm; a cold bridge is never woken without a tap, so nothing steals focus.
    ///
    /// - Parameter isQwerty: the letter keys are showing: someone who is typing gets to type.
    func autoListenIfReady(isQwerty: Bool) {
        guard isVisible else { return }
        // Text that was just inserted on the way back from Yap should not start another take.
        guard Date().timeIntervalSince(lastDeliveryAt) > 2 else { return }
        // Nor should a dictation that is waiting to be placed be pushed aside.
        guard pendingText == nil, draftBar == nil, cancelledTake == nil else { return }
        let status = store.loadBridgeStatus()
        guard YapBridgeLogic.shouldAutoListen(
            hasFullAccess: hasFullAccess,
            // "Auto-Listen on Keyboard Open". Saving it writes the older setting in
            // `YapSettings` too, and reading it falls back there, so the two agree.
            autoListenEnabled: keyboardPreferences.autoListenOnKeyboardOpen,
            isWarm: YapBridgeLogic.isWarm(status),
            // One whose text may still come would be replaced by a new one.
            isBusy: phase.isBusy || activeRequest != nil || overdue.map { YapLateDelivery.isAwaited($0) } == true,
            isQwerty: isQwerty,
            hostIsCapturing: status?.isCapturing ?? false
        ) else { return }
        log("auto_listen")
        start(trigger: .autoListen)
    }

    // MARK: - Voice Key

    /// The voice key was tapped: the pad on the voice-only keyboard, or the Mic key on the
    /// letters. What that means is `YapMicKeyGesture`'s to say; it is the same for both.
    func voiceTapped() {
        perform(YapMicKeyGesture.tap(in: phase))
    }

    /// Held: push-to-talk. On the letter keyboard the letters stay on screen meanwhile.
    func voiceHoldBegan() {
        perform(YapMicKeyGesture.holdBegan(in: phase))
    }

    func voiceHoldEnded() {
        perform(YapMicKeyGesture.holdEnded(in: phase, startedByHold: activeRequest?.trigger == .hold))
    }

    /// The finger holding the Mic key was taken away without lifting: the keyboard is
    /// leaving, the keys were relaid, or the system claimed the touch. It ends the hold
    /// like a lift does. Leaving the microphone open with no finger on it and no key on
    /// screen to close it would be worse than finishing, and what was said is still placed
    /// by the same rules as any dictation: at the cursor it was asked for, or behind
    /// Insert and Discard when that cannot be told.
    func voiceHoldInterrupted() {
        guard activeRequest?.trigger == .hold else { return }
        log("hold.interrupted", ["request": activeRequest?.id])
        voiceHoldEnded()
    }

    private func perform(_ action: YapMicKeyGesture.Action) {
        switch action {
        case .startHold:
            startWhereTheUserLooks(trigger: .hold)
        case .startHandsFree, .wakeHost:
            // `start` asks the store again: a bridge that warmed up since the key was last
            // drawn dictates in place, and a cold one opens Yap.
            startWhereTheUserLooks(trigger: .tap)
        case .finish:
            finish()
        case .cancel:
            cancel()
        case .openSettings:
            openSystemSettings?()
        case .none:
            break
        }
    }

    /// With a draft open on the pad the microphone is for that, and not for the field above it.
    private func startWhereTheUserLooks(trigger: YapDictationTrigger) {
        let draft = drafts?.openID()
        start(trigger: trigger, noteID: draft, isDraft: draft != nil)
    }

    /// Cancel in the bar: stop listening and keep nothing, but for what Undo needs.
    func voiceCancelled() {
        switch phase {
        case .connecting, .listening:
            cancel()
        default:
            break
        }
    }

    /// The microphone on the note card: speaks into that note, or finishes it. Yap writes what it
    /// hears in the note itself. Nothing of it is typed, copied or put in Yap's history.
    ///
    /// - Parameter isDraft: it is a Scratchpad draft, and is begun as one when it is not there yet.
    func dictateNote(_ id: UUID, isDraft: Bool = false) {
        if activeRequest?.noteID == id {
            if phase.isListening { finish() }
            return
        }
        guard activeRequest == nil, !phase.isBusy else { return flash("Finish dictating first") }
        start(trigger: .tap, noteID: id, isDraft: isDraft)
    }

    private func start(trigger: YapDictationTrigger, noteID: UUID? = nil, isDraft: Bool = false) {
        // Without Full Access it says so instead, and starts nothing.
        guard !hasFullAccess || isInOrdinaryField else {
            log("start.refused", ["trigger": trigger.rawValue])
            if trigger != .autoListen { flash("Can't dictate in this field") }
            return
        }
        // A new one would cut off the one that Yap is still reading, and all that was said in it.
        if let late = overdue.flatMap({ YapLateDelivery.isAwaited($0) ? $0.id : nil }) ?? droppedOverdue,
           store.loadKeyboardProgress()?.isFresh(for: late, now: Date()) == true {
            log("start.refused", ["trigger": trigger.rawValue, "why": "still_finishing"])
            return flash("Still working on the last one", duration: 3)
        }
        let startedAt = YapDictationSendClock.now()
        let decision = YapBridgeLogic.decideStart(
            hasFullAccess: hasFullAccess,
            status: store.loadBridgeStatus()
        )
        log("start", ["trigger": trigger.rawValue, "decision": String(describing: decision)])
        switch decision {
        case .needsFullAccess:
            phase = .needsFullAccess
            openSystemSettings?()

        case .startWarm:
            let request = YapKeyboardPendingRequest(
                trigger: trigger, anchor: currentAnchor?(), noteID: noteID, isDraft: isDraft ? true : nil)
            begin(request)
            stopTimingSend()
            store.postKeyboardCommand(YapKeyboardCommand(
                action: .startDictation,
                payload: "keyboard",
                requestId: request.id,
                trigger: trigger,
                noteID: noteID,
                isDraft: isDraft ? true : nil
            ))
            // Yap has been asked to listen: nothing waits for these. A note is not sent.
            if noteID == nil {
                checkPrivacyLockForSend()
                checkFieldForSend()
                sendTracker.dictationStarted(at: startedAt)
            }
            armWatchdog(after: YapBridgeTiming.wakeAckTimeout) { model in
                // Yap stopped answering even though its heartbeat looked fresh.
                model.log("start.timeout", ["request": request.id])
                model.store.clearPendingKeyboardCommand()
                model.abandonRequest()
                model.phase = .needsWake
                model.flash("Yap didn't answer")
            }

        case .wakeHost:
            guard trigger != .autoListen else { return }
            wakeHost()
        }
    }

    /// Opens Yap once so it can take the microphone: `yap://dictate?source=keyboard&wake=1`.
    ///
    /// Nothing is recorded on the way. Yap warms the voice bridge and tells the user to
    /// come straight back; the keyboard finds the bridge warm when it reappears, and the
    /// Mic key is a microphone again. So there is no request to carry across the app
    /// switch, no text waiting to be placed in a field the keyboard cannot be sure of, and
    /// nothing to time out while the user is away.
    private func wakeHost() {
        log("wake.requested", ["mode": "wake_only"])
        guard let openHostApp else {
            failWake()
            return
        }
        lastWakeRequestedAt = Date()
        flash("Opening Yap…", duration: 3)
        openHostApp(YapKeyboardWakeLink.wakeOnlyURL) { [weak self] opened in
            Task { @MainActor [weak self] in
                guard let self, !opened else { return }
                self.failWake()
            }
        }
    }

    /// Opens Silent Lip-Reading in Yap: `yap://lip-read?source=keyboard`. The camera is Yap's
    /// alone, and iOS lets no keyboard near it.
    ///
    /// The field is noted in the shared store, as it is for a dictation, and the sentence that
    /// is chosen in Yap comes back the way a dictation does: `keyboardWillAppear` picks the
    /// request up, and `place` decides whether it may go in without asking.
    func openLipReading() {
        guard hasFullAccess else {
            flash("Lip-reading needs Full Access")
            return
        }
        guard activeRequest == nil, !phase.isBusy else {
            flash("Finish dictating first")
            return
        }
        guard isInOrdinaryField else {
            flash("Can't dictate in this field")
            return
        }
        guard let openHostApp else { return }
        let request = YapKeyboardPendingRequest(anchor: currentAnchor?(), wake: YapWakeReturn(), isLipReading: true)
        store.savePendingKeyboardRequest(request)
        log("lip_read.requested", ["request": request.id])
        flash("Opening Yap…", duration: 3)
        openHostApp(YapLipReadLink.url(fromKeyboard: true, requestID: request.id)) { [weak self] opened in
            Task { @MainActor [weak self] in
                guard let self, !opened else { return }
                self.store.clearPendingKeyboardRequest()
                self.flash("Open Yap, then come back", duration: 4)
            }
        }
    }

    /// Opens Yap's saved iOS Stickers importer (`yap://settings/keyboard-stickers`) so users can
    /// bring Apple's sandboxed stickers/Memoji/Genmoji into Yap Keyboard.
    func openStickerImporter() {
        guard hasFullAccess else {
            flash("Stickers need Full Access")
            return
        }
        // Fail closed by re-reading persisted Privacy Lock state before leaving the keyboard.
        guard !settings.privacyLockEnabled, store.isPrivacyLockConfirmedOff() else {
            flash("Turn off Privacy Lock first")
            return
        }
        guard let openHostApp, let url = URL(string: "yap://settings/keyboard-stickers") else { return }
        log("stickers.import_requested")
        flash("Opening Yap…", duration: 3)
        openHostApp(url) { [weak self] opened in
            Task { @MainActor [weak self] in
                guard let self, !opened else { return }
                self.flash("Open Yap → Settings → Keyboard → Saved Stickers", duration: 4)
            }
        }
    }

    /// Back from Yap with no sentence chosen: nothing is on its way. One chosen later finds no
    /// request, and waits behind Insert and Discard (`YapSharedStore.stageLipReadText`).
    private func dropUnansweredLipReading() {
        guard let request = activeRequest, request.isLipReading == true else { return }
        log("lip_read.unanswered", ["request": request.id])
        abandonRequest()
        refreshIdlePhase()
    }

    private func failWake() {
        log("wake.failed", ["request": activeRequest?.id])
        lastWakeRequestedAt = nil
        watchdog?.cancel()
        if activeRequest != nil {
            abandonRequest()
        }
        phase = .needsWake
        flash("Open Yap, then come back", duration: 4)
    }

    private func begin(_ request: YapKeyboardPendingRequest) {
        endInk()
        activeRequest = request
        uninterruptedRequest = request.id
        finishAskedAt = nil
        overdue = nil
        overdueInk = nil
        droppedOverdue = nil
        store.savePendingKeyboardRequest(request)
        liveText = ""
        audioLevel = 0
        note = nil
        // A new dictation replaces one that was still waiting to be placed. Its text
        // stays in Yap's history.
        pendingText = nil
        showsResultActions = false
        offersUndoFirst = false
        dropAftermath()
        destination = .init(noteID: request.noteID, isDraft: request.isDraft)
        // Before the phase: the card stays where it is for this one.
        onNoteDictation?(request.noteID)
        phase = .connecting
    }

    private func finish() {
        // Where the finger lifts does not say where the text is wanted: that is where it was asked
        // for, and the cursor may be in another chat by now.
        checkFieldOfRequest()
        guard let request = activeRequest else {
            refreshIdlePhase()
            return
        }
        let requestId = request.id
        log("finish", ["request": requestId])
        store.postKeyboardCommand(YapKeyboardCommand(
            action: .stopDictation,
            payload: "keyboard",
            requestId: requestId,
            // Again: there is room for one command at a time, and Yap may not have read the last.
            noteID: request.noteID,
            isDraft: request.isDraft
        ))
        phase = .processing
        watchFinish(of: requestId)
    }

    // MARK: - Waiting for the Text

    /// Waits for as long as Yap says that it is at work, and a little for a Yap that says
    /// nothing. See `YapFinishWatch`.
    private func watchFinish(of requestId: UUID) {
        watchdog?.cancel()
        finishAskedAt = Date()
        watchdog = Task { @MainActor [weak self] in
            var pause = YapFinishWatch.firstLook
            while true {
                try? await Task.sleep(for: .seconds(pause))
                guard !Task.isCancelled, let next = self?.lookAtFinish(of: requestId) else { return }
                pause = next
            }
        }
    }

    /// Looks whether the text is there, or still coming. The store is read first, so an answer
    /// that arrived while the keyboard was suspended is never mistaken for a timeout.
    ///
    /// - Returns: when to look again. `nil` once there is nothing to wait for.
    func lookAtFinish(of requestId: UUID, now: Date = Date()) -> TimeInterval? {
        refreshSession()
        guard phase == .processing, activeRequest?.id == requestId, let askedAt = finishAskedAt else { return nil }
        // Text that is ready but waiting for the keyboard to come back is not a timeout, and
        // nobody is looking at a keyboard that is away. It is watched again when it is back.
        let session = store.loadKeyboardSession()
        guard isVisible, session.status != .completed || session.requestId != requestId else {
            watchdog = nil
            finishAskedAt = nil
            return nil
        }
        let progress = store.loadKeyboardProgress()
        let verdict = YapFinishWatch.verdict(request: requestId, askedAt: askedAt, progress: progress, now: now)
        if case .wait(let pause) = verdict { return max(0.25, pause) }
        log("finish.timeout", [
            "request": requestId,
            "why": verdict == .gone ? "gone" : "too_long",
            "stage": progress?.requestId == requestId ? progress?.stage.rawValue : nil,
            "waited_ms": Int(now.timeIntervalSince(askedAt) * 1000)
        ])
        giveUpWaiting()
        if verdict == .gone, let restoring, restoring.requestID == requestId {
            keepWhatWasOnScreen(of: restoring.take)
            return nil
        }
        flash(verdict == .gone ? "Yap didn't answer" : "Still working on it", duration: 4)
        return nil
    }

    /// Stops waiting, and keeps the request: its text may be a second away.
    private func giveUpWaiting() {
        guard var request = activeRequest else { return }
        // The words that are in the field stay. They are noted before the request goes.
        if inkRequest != nil { leaveInk?() }
        let left = inkLeft
        if left != nil { request.dropAnchor(.inkLeft) }
        request.gaveUpAt = Date().timeIntervalSince1970
        watchdog = nil
        abandonRequest()
        overdue = request
        overdueInk = left
        store.savePendingKeyboardRequest(request)
        refreshIdlePhase()
    }

    /// The text the keyboard had stopped waiting for, if it has come: behind Insert, and by
    /// itself only where nothing has changed since it was asked for (`YapLateDelivery`).
    private func takeOverdue(now: Date = Date()) {
        dropWhatWaitsIfLocked()
        guard let request = overdue else { return }
        let session = store.loadKeyboardSession()
        let isAnswer = session.requestId == request.id
        guard isAnswer, session.status == .completed else {
            // Nothing was heard, or it failed: the user has been told as much. Or it is too late.
            if isAnswer && (session.status == .idle || session.status == .error)
                || !YapLateDelivery.isAwaited(request, now: now) { forgetOverdue() }
            return
        }
        // As for any other: the field and Privacy Lock have to be known.
        guard isVisible, isOnScreen, knowsPrivacyLock else { return }
        let ink = overdueInk
        forgetOverdue()
        let text = session.finalText ?? ""
        guard YapLateDelivery.isOffered(request, completedAt: session.updatedAt, now: now),
              session.finalTextId == nil || session.finalTextId != lastHandledFinalId else { return }
        lastHandledFinalId = session.finalTextId
        if request.noteID != nil, text.isEmpty { return noteWasWritten(request) }
        guard !text.isEmpty else { return }
        placeLate(text, for: request, ink: ink, completedAt: session.updatedAt, now: now)
    }

    private func forgetOverdue() {
        overdue = nil
        overdueInk = nil
        // Only its own: a new dictation may have been started in another app meanwhile.
        if let saved = store.loadPendingKeyboardRequest(), saved.gaveUpAt != nil { store.clearPendingKeyboardRequest() }
    }

    private func placeLate(
        _ text: String, for request: YapKeyboardPendingRequest, ink: String?, completedAt: Date, now: Date
    ) {
        var text = text
        if let ink {
            switch YapLiveInkRest.rest(of: text, after: ink) {
            case .nothing:
                log("deliver.late", ["request": request.id, "decision": "ink_left", "chars": 0])
                lastResult = text
                return
            case .words(let rest):
                text = rest
            case .different:
                break
            }
        }
        guard isInOrdinaryField else {
            pendingIsInHistory = true
            return withhold(text)
        }
        // As it is saved, and not as this keyboard last heard: this may be its first word since.
        let goesIn = YapLateDelivery.insertsByItself(
            request, current: currentAnchor?(), completedAt: completedAt,
            isPrivacyLocked: isPrivacyLockOnOrUnknown, now: now)
        log("deliver.late", [
            "request": request.id,
            "decision": goesIn ? "auto_insert" : "ask",
            "lost": request.anchorLoss?.rawValue,
            "late_ms": request.gaveUpAt.map { Int((now.timeIntervalSince1970 - $0) * 1000) },
            "chars": text.count
        ])
        if goesIn {
            land(text, offersUndo: true)
        } else {
            offer(text)
        }
    }

    // MARK: - Privacy Lock and What Waits

    /// Privacy Lock is on in what is saved, or there is no telling, or it was when it was last read.
    private var isPrivacyLockOnOrUnknown: Bool { settings.privacyLockEnabled || !store.isPrivacyLockConfirmedOff() }

    /// Has `text` wait behind Insert and Discard. With Privacy Lock on nothing does: it is left
    /// where it is. Returns whether it waits.
    @discardableResult
    private func offer(_ text: String, isInHistory: Bool = true) -> Bool {
        pendingIsInHistory = isInHistory
        showsResultActions = false
        guard !isPrivacyLockOnOrUnknown else {
            dropWhatWaits()
            flashNotTyped()
            return false
        }
        dropAftermath()
        pendingText = text
        return true
    }

    /// Privacy Lock is on: what waits behind Insert and Discard goes, and text that is still to
    /// come is not looked out for any more.
    private func dropWhatWaits() {
        if pendingText != nil {
            pendingText = nil
            stopTimingSend()
            log("pending.locked")
        }
        if let late = overdue {
            log("overdue.locked", ["request": late.id])
            droppedOverdue = late.id
            forgetOverdue()
        }
    }

    /// The settings are read only when there is something to lose.
    private func dropWhatWaitsIfLocked() {
        let take = cancelledTake ?? restoring?.take
        if take != nil || draftBar != nil || pastedDraft != nil {
            let generation = store.draftsUnlockedGeneration
            // It is on, or it was and is off again: a take from before that is gone for good.
            if generation == nil || take?.isUntouchedByLock(generation: generation) == false { dropAftermath() }
        }
        guard pendingText != nil || overdue != nil, isPrivacyLockOnOrUnknown else { return }
        dropWhatWaits()
    }

    /// Whether the cursor is still in the field the dictation was asked for in. Once it was not,
    /// the text is not typed by itself any more, not even back in that field: it waits behind
    /// Insert and Discard. A trip to Yap is another matter: iOS gives the field a new name for
    /// it, and `YapPendingDeliveryLogic` weighs what else there is.
    private func checkFieldOfRequest() {
        // One that is overdue as well: its text would not go in by itself any more.
        guard isVisible, isOnScreen, var request = activeRequest ?? overdue, request.wake == nil,
              let asked = request.anchor, let here = currentAnchor?(), asked.isAnotherField(than: here) else { return }
        log("field_changed", ["request": request.id])
        request.dropAnchor(.fieldChanged)
        if activeRequest != nil { activeRequest = request } else { overdue = request }
        // A keyboard that is started again has to ask as well.
        store.savePendingKeyboardRequest(request)
    }

    private func cancel() {
        guard let request = activeRequest else {
            refreshIdlePhase()
            return
        }
        stopTimingSend()
        // The user threw it away, and saw it in the field: it goes there too.
        if inkRequest != nil { discardInk?() }
        // One slip of a finger is not to cost a minute of talking. Yap closes the microphone now, and
        // holds on to what it has for as long as Undo is on the bar.
        let take = mayUseDrafts ? YapCancelledTake(
            requestID: request.id, noteID: request.noteID ?? UUID(), isDraft: request.noteID == nil || request.isDraft == true,
            heard: liveText, startedAt: Date(timeIntervalSince1970: request.startedAt), wasListening: phase.isListening,
            generation: store.draftsUnlockedGeneration, isSpoken: UIAccessibility.isVoiceOverRunning
        ) : nil
        log("cancel", ["request": request.id, "undoable": take != nil])
        store.postKeyboardCommand(YapKeyboardCommand(
            action: .cancelDictation,
            payload: "keyboard",
            requestId: request.id,
            noteID: take?.noteID,
            isDraft: take?.isDraft
        ))
        watchdog?.cancel()
        abandonRequest()
        drafts?.closeIfBlank()
        refreshIdlePhase()
        if let take { offerUndo(of: take) }
    }

    // MARK: - Undo of a Cancelled Dictation

    private func offerUndo(of take: YapCancelledTake) {
        dropAftermath()
        cancelledTake = take
        aftermath = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(take.window))
            guard !Task.isCancelled, self?.cancelledTake == take else { return }
            self?.cancelledTake = nil
        }
    }

    /// Undo on "Discarded": Yap reads it after all, into a draft. Not back into the field, where the
    /// cursor and the words around it may be others by now.
    func undoCancel() {
        guard let take = cancelledTake else { return }
        guard mayUseDrafts else {
            dropWhatWaitsIfLocked()
            return flash("Can't do that here")
        }
        dropAftermath()
        guard take.isRestorable(generation: store.draftsUnlockedGeneration), activeRequest == nil else {
            return flash("Too late to bring it back")
        }
        let request = YapKeyboardPendingRequest(noteID: take.noteID, isDraft: take.isDraft)
        log("cancel.undone", ["request": request.id])
        begin(request)
        restoring = (request.id, take)
        store.postKeyboardCommand(YapKeyboardCommand(
            action: .restoreDictation,
            payload: "keyboard",
            requestId: request.id,
            noteID: take.noteID,
            isDraft: take.isDraft,
            cancelledRequestId: take.requestID
        ))
        phase = .processing
        watchFinish(of: request.id)
    }

    /// Yap is gone, and the recording with it. The words that were on screen are still here.
    private func keepWhatWasOnScreen(of take: YapCancelledTake) {
        restoring = nil
        // Nothing more will come of it.
        forgetOverdue()
        // Not whether its time is up: Yap was asked in time, and took longer than that to say no.
        guard !take.heard.isEmpty, mayUseDrafts, take.isUntouchedByLock(generation: store.draftsUnlockedGeneration),
              let drafts else { return flash("Yap didn't answer", duration: 4) }
        let id = UUID()
        drafts.save(take.heard, id) { [weak self] isSaved in
            guard let self else { return }
            guard self.mayUseDrafts, take.isUntouchedByLock(generation: self.store.draftsUnlockedGeneration) else {
                return self.dropAftermath()
            }
            if isSaved { self.show(.ready(id)) } else { self.flash("Yap didn't answer", duration: 4) }
        }
    }

    // MARK: - Scratchpad Drafts

    /// Asked again for whatever is done with a draft: the saved settings, and the field.
    private var mayUseDrafts: Bool {
        drafts != nil && YapDraftAccess.isOpen(
            isPrivacyLocked: settings.privacyLockEnabled, generation: store.draftsUnlockedGeneration,
            sensitivity: fieldSensitivity?() ?? .unknown, hasStorage: hasFullAccess && !store.isUsingFallbackContainer)
    }

    /// What the bar has for a moment after a dictation or a draft goes.
    private func dropAftermath() {
        aftermath?.cancel()
        aftermath = nil
        if cancelledTake != nil { cancelledTake = nil }
        if draftBar != nil { draftBar = nil }
        pastedDraft = nil
        restoring = nil
    }

    private func show(_ bar: YapDraftBar, since: Date = Date()) {
        guard mayUseDrafts else { return dropAftermath() }
        aftermath?.cancel()
        readySince = since
        cancelledTake = nil
        showsResultActions = false
        offersUndoFirst = false
        draftBar = bar
        aftermath = bar.lifetime(isSpoken: UIAccessibility.isVoiceOverRunning).map { seconds in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, let self else { return }
                // From here on it is only a draft that was pasted once, whatever becomes of the field.
                self.pastedDraft = nil
                if self.draftBar == bar { self.draftBar = nil }
            }
        }
    }

    /// The dictation being taken goes into a new draft from here on. What it put in the field so far
    /// is taken out again, and the pad shows it. Yap has the microphone, and nothing is interrupted.
    func talkIntoDraft() {
        if let request = moveToDraft(), let id = request.noteID { drafts?.open(id) }
    }

    /// Slid up with a finger on the microphone: into a draft, and done.
    func voiceHoldDrafted() {
        guard activeRequest?.trigger == .hold else { return }
        _ = moveToDraft()
        voiceHoldEnded()
    }

    private func moveToDraft() -> YapKeyboardPendingRequest? {
        guard phase.isListening, var request = activeRequest, request.isLipReading != true else { return nil }
        // Before anything else: one that goes into a draft already is not opened under the lock either.
        guard mayUseDrafts else {
            flash("Drafts are closed here")
            return nil
        }
        guard request.noteID == nil else { return request.isDraft == true ? request : nil }
        // It is not sent from here, and not timed.
        stopTimingSend()
        if inkRequest != nil { discardInk?() }
        inkRequest = nil
        inkLeft = nil
        request.noteID = UUID()
        request.isDraft = true
        activeRequest = request
        destination = .draft
        store.savePendingKeyboardRequest(request)
        log("draft.retarget", ["request": request.id])
        store.postKeyboardCommand(YapKeyboardCommand(
            action: .retargetDictation,
            payload: "keyboard",
            requestId: request.id,
            noteID: request.noteID,
            isDraft: true
        ))
        onNoteDictation?(request.noteID)
        return request
    }

    /// Yap has written a dictation in a note.
    private func noteWasWritten(_ request: YapKeyboardPendingRequest) {
        restoring = nil
        guard request.isDraft == true, let id = request.noteID else { return flash("Added to the note") }
        guard mayUseDrafts else { return dropAftermath() }
        if drafts?.isOpen(id) == true { return flash("Added to the draft") }
        show(.ready(id), since: request.isContinued == true ? Date(timeIntervalSince1970: request.startedAt) : Date())
    }

    /// A button on the bar that says what became of a draft.
    func perform(_ action: YapDraftBar.Action) {
        guard let bar = draftBar else { return }
        guard mayUseDrafts else {
            dropAftermath()
            return flash("Can't do that here")
        }
        let id = bar.draftID
        switch action {
        case .paste:
            let document = currentDocumentID?()
            drafts?.read(id) { [weak self] found in
                // The cursor may be in another chat by the time it is read.
                guard let self, self.draftBar == bar, self.currentDocumentID?() == document else { return }
                guard let found else {
                    self.dropAftermath()
                    return self.flash("Open it in Yap")
                }
                self.pasteDraft(id, found.text, state: found.state)
            }
        case .continueInYap:
            openInYap(YapKeyboardPendingRequest(noteID: id, isDraft: true, isContinued: true))
        case .undo:
            if case .sent = bar {
                drafts?.mark(id, .pasted)
                dropAftermath()
                return flash("Kept in Drafts")
            }
            let previous = pastedDraft?.previous ?? .open
            // Says so itself when the text is not what it was.
            guard takeBackInsertion?() == true else { return }
            pastedDraft = nil
            drafts?.mark(id, previous)
            show(.ready(id))
        case .markDone:
            drafts?.mark(id, .done)
            dropAftermath()
            flash("Done")
        }
    }

    /// Types a draft into the field. It stays a draft: the same one often goes to three chats.
    func pasteDraft(_ id: UUID, _ text: String, state: YapNoteDraft.State) {
        guard mayUseDrafts, !text.isEmpty else { return flash("Can't type this here") }
        stopTimingSend()
        dropAftermath()
        guard insertText?(text) == true else { return }
        sendDocumentID = currentDocumentID?()
        pastedDraft = YapPastedDraft(id: id, previous: state, length: text.count, at: YapDictationSendClock.now())
        log("draft.pasted", ["chars": text.count])
        drafts?.mark(id, .pasted)
        drafts?.close()
        show(.pasted(id))
        // Not every app reports what the keyboard itself puts in.
        checkWhetherSentSoon()
    }

    /// Copy on the pad.
    func copyDraft(_ text: String) {
        guard mayUseDrafts else { return flash("Can't do that here") }
        copyByHand(text)
    }

    private func draftWasSent() {
        guard let draft = pastedDraft else { return }
        pastedDraft = nil
        guard mayUseDrafts else { return dropAftermath() }
        log("draft.sent")
        drafts?.mark(draft.id, .done)
        show(.sent(draft.id))
    }

    /// Lift on the bar after a dictation went in: it comes out of the field again, and is a draft.
    /// It is saved first, so that there is no moment in which it is nowhere.
    func liftLastResult() {
        guard let text = lastResult, canUndo else { return }
        guard mayUseDrafts, let drafts else { return flash("Drafts are closed here") }
        let id = UUID(), document = currentDocumentID?(), generation = store.draftsUnlockedGeneration
        drafts.save(text, id) { [weak self] isSaved in
            guard let self else { return }
            guard self.mayUseDrafts, self.store.draftsUnlockedGeneration == generation else { return self.dropAftermath() }
            guard isSaved else { return self.flash("Couldn't save the draft") }
            guard self.currentDocumentID?() == document, self.takeBackInsertion?() == true else {
                return self.flash("Kept as a draft too", duration: 3)
            }
            self.log("draft.lifted", ["chars": text.count])
            self.show(.ready(id))
        }
    }

    // MARK: - Continue in Yap

    /// The dictation goes on in Yap, on a page of its own, or the one that waits here opens there.
    /// Either way it is a draft: once this keyboard is gone nothing can be typed where it was.
    func continueInYap() {
        if phase.isCapturing {
            guard var request = moveToDraft(), let id = request.noteID else { return }
            request.isContinued = true
            activeRequest = request
            // For when Yap does not open.
            drafts?.open(id)
            return openInYap(request)
        }
        guard let text = pendingText else { return }
        guard mayUseDrafts, let drafts else {
            dropWhatWaitsIfLocked()
            return flash("Drafts are closed here")
        }
        let id = UUID(), generation = store.draftsUnlockedGeneration
        drafts.save(text, id) { [weak self] isSaved in
            guard let self, self.pendingText == text else { return }
            guard self.store.draftsUnlockedGeneration == generation else {
                // On, or on and off again: neither the text nor the draft stays on the bar.
                self.dropAftermath()
                return self.dropWhatWaits()
            }
            guard self.mayUseDrafts else {
                self.dropWhatWaitsIfLocked()
                return self.flash("Drafts are closed here")
            }
            guard isSaved else { return self.flash("Couldn't save the draft") }
            self.pendingText = nil
            self.stopTimingSend()
            self.show(.ready(id))
            self.openInYap(YapKeyboardPendingRequest(noteID: id, isDraft: true, isContinued: true))
        }
    }

    /// - Parameter request: what the keyboard comes back to. One for a dictation that is being taken,
    ///   or for a draft that is done and only opened.
    private func openInYap(_ request: YapKeyboardPendingRequest) {
        guard let openHostApp, let id = request.noteID else { return }
        store.savePendingKeyboardRequest(request)
        log("draft.continue", ["request": request.id, "running": activeRequest?.id == request.id])
        openHostApp(YapKeyboardWakeLink.continueURL(requestID: request.id, noteID: id)) { [weak self] opened in
            Task { @MainActor [weak self] in
                guard let self, !opened else { return }
                if self.activeRequest?.id == request.id {
                    // It goes on here, into the pad.
                    self.activeRequest?.isContinued = nil
                    if let mine = self.activeRequest { self.store.savePendingKeyboardRequest(mine) }
                } else if self.store.loadPendingKeyboardRequest()?.id == request.id {
                    self.store.clearPendingKeyboardRequest()
                }
                self.flash("Couldn't open Yap", duration: 4)
            }
        }
    }

    /// Back from Yap, where a draft that was done was only opened: Yap says nothing about that, and
    /// it is as ready as it was.
    private func settleContinuedDraft() {
        guard let request = activeRequest, request.isContinued == true,
              store.loadKeyboardSession().requestId != request.id else { return }
        abandonRequest()
        refreshIdlePhase()
        noteWasWritten(request)
    }

    private func abandonRequest() {
        endInk()
        activeRequest = nil
        if destination != .field { destination = .field }
        finishAskedAt = nil
        onNoteDictation?(nil)
        store.clearPendingKeyboardRequest()
        liveText = ""
        audioLevel = 0
    }

    // MARK: - Live Ink

    /// The words so far go in the field the dictation was asked for in, while it is being taken
    /// right here. One that was started by a trip to Yap has its field looked at first.
    private func ink(_ text: String, for request: YapKeyboardPendingRequest) {
        guard isVisible, isOnScreen, knowsPrivacyLock, !text.isEmpty, inkLeft == nil,
              request.wake == nil, request.isLipReading != true, request.noteID == nil, isInOrdinaryField,
              // It was asked for in an ordinary field too. One an older build saved does not say.
              let anchor = request.anchor, anchor.sensitivity == .ordinary,
              // Every time: the cursor may have gone to another field since the last words.
              let document = anchor.documentID, currentDocumentID?() == document else { return }
        if stageInk?(text) == true { inkRequest = request.id }
    }

    /// The user typed, moved the cursor or put the keyboard away. What was in the field stayed,
    /// and only what is not there yet may still go in.
    func inkWasLeft(_ words: String) {
        recordInsertion(words)
        guard inkRequest != nil, var request = activeRequest, request.id == inkRequest else { return }
        inkLeft = [inkLeft, words].compactMap { $0 }.joined(separator: " ")
        // A keyboard that is started again knows nothing of these words: it has to ask.
        request.dropAnchor(.inkLeft)
        store.savePendingKeyboardRequest(request)
    }

    /// The cursor is in another field, and the words are in the last one. Nothing more goes in by
    /// itself, there or here: back in that field all of it would be in there twice.
    func inkWasLeftBehind() {
        guard inkRequest != nil, var request = activeRequest, request.id == inkRequest else { return }
        inkRequest = nil
        request.dropAnchor(.fieldChanged)
        activeRequest = request
        store.savePendingKeyboardRequest(request)
    }

    // MARK: - Fields That Take No Dictation

    /// The cursor is in a field for a password, a code or an identifier, or the field it is in
    /// has become one. Words in it that could still change go, and so does what waited behind
    /// Insert and Discard.
    func enteredRestrictedField() {
        // Notes are shut here, and the microphone was open for one. What was said before is still
        // for that note, and Yap puts it there. Nothing of it stays on the bar.
        if activeRequest?.noteID != nil {
            liveText = ""
            if phase.isListening { finish() } else if phase == .connecting { cancel() }
        }
        if inkRequest != nil {
            discardInk?()
            inkRequest = nil
            inkLeft = nil
        }
        if showsResultActions { showsResultActions = false }
        if offersUndoFirst { offersUndoFirst = false }
        dropAftermath()
        guard pendingText != nil else { return }
        pendingText = nil
        stopTimingSend()
        log("pending.restricted")
        flashNotTyped()
    }

    /// Text that may not go in where the cursor is. It is not typed, and not copied either.
    private func withhold(_ text: String) {
        stopTimingSend()
        log("deliver", ["decision": "withheld", "chars": text.count])
        if fieldSensitivity?() == .restricted {
            enteredRestrictedField()
            flashNotTyped()
        } else {
            // It may be a password field that has not said so. In the next one it can be asked.
            if inkRequest != nil { leaveInk?() }
            offer(text, isInHistory: pendingIsInHistory)
        }
    }

    private func flashNotTyped() {
        flash(pendingIsInHistory ? "Not Typed Here · Still in Yap" : "Not Typed Here · Still Copied", duration: 4)
    }

    /// Whatever became of the dictation, words the user has seen are not taken away.
    private func endInk() {
        let hadInk = inkRequest != nil
        inkRequest = nil
        inkLeft = nil
        if hadInk { leaveInk?() }
    }

    /// The end of a dictation the start of which is in the field already.
    private func placeRest(
        of text: String, after left: String, for request: YapKeyboardPendingRequest, completedAt: Date
    ) {
        let rest: String
        switch YapLiveInkRest.rest(of: text, after: left) {
        case .nothing:
            log("deliver", ["request": request.id, "decision": "ink_left", "chars": 0])
            lastResult = text
            lastDeliveryAt = Date()
            return
        case .words(let words): rest = words
        case .different:
            // It was heard differently in the end. Both in one field would be a mess.
            log("deliver", ["request": request.id, "decision": "ask", "reason": "ink_differs", "chars": text.count])
            offer(text)
            return
        }
        let decision = currentAnchor.map {
            YapPendingDeliveryLogic.decide(
                anchor: request.anchor, current: $0(), completedAt: completedAt,
                isUninterrupted: uninterruptedRequest == request.id)
        }
        guard decision == .insert, case .insert(let words) = dictationArrives?(rest) ?? .insert(rest) else {
            offer(rest)
            return
        }
        log("deliver", ["request": request.id, "decision": "ink_rest", "chars": words.count])
        let before = contextBeforeInput?() ?? ""
        deliver((before.last?.isWhitespace ?? true ? "" : " ") + words)
        // Copy is about all of it.
        lastResult = text
    }

    /// Runs `onTimeout` unless the phase has moved on. The store is re-read first, so a reply
    /// that arrived while the keyboard was suspended is never mistaken for a timeout.
    private func armWatchdog(after seconds: TimeInterval, onTimeout: @escaping (KeyboardExtensionViewModel) -> Void) {
        watchdog?.cancel()
        let expected = phase
        let requestId = activeRequest?.id
        let startedAt = Date()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.refreshSession()
            guard self.phase == expected, self.activeRequest?.id == requestId else { return }
            // Text that is ready but waiting for the keyboard to come back is not a timeout.
            let session = self.store.loadKeyboardSession()
            if session.status == .completed, session.requestId == requestId, requestId != nil { return }
            guard YapBridgeLogic.hasTimedOut(
                requestedAt: startedAt,
                acknowledged: false,
                timeout: seconds
            ) else { return }
            onTimeout(self)
        }
    }

    // MARK: - Session Updates From The Host App

    func refreshSession() {
        checkFieldOfRequest()
        guard let request = activeRequest else {
            takeOverdue()
            refreshIdlePhase()
            return
        }
        let session = store.loadKeyboardSession()
        // Results of dictations started elsewhere (in Yap, or the Action Button) are not ours to insert.
        guard session.requestId == request.id else { return }

        switch session.status {
        case .connecting:
            break
        case .listening:
            // Level updates still in flight after we asked to finish must not undo that.
            guard phase != .processing else { return }
            if !phase.isListening {
                log("listening", [
                    "request": request.id,
                    "ack_ms": Int((Date().timeIntervalSince1970 - request.startedAt) * 1000)
                ])
                countTake(request)
            }
            phase = .listening(hold: request.trigger == .hold)
            liveText = session.partialText
            ink(session.partialText, for: request)
            audioLevel = session.audioLevel
            watchdog?.cancel()
            watchdog = nil
        case .processing:
            if phase != .processing {
                phase = .processing
            }
            // It ended by itself, or the keyboard has come back to it: nobody pressed Done here.
            if finishAskedAt == nil, isVisible { watchFinish(of: request.id) }
        case .completed:
            // Wait until the keyboard is on screen and knows which field it is typing into, and
            // how Privacy Lock stands.
            guard isVisible, isOnScreen, knowsPrivacyLock else { return }
            watchdog?.cancel()
            let text = session.finalText ?? ""
            if request.anchorLoss == .startedInYap,
               Date().timeIntervalSince(session.updatedAt) > YapLateDelivery.window {
                // Nobody asked this keyboard for it, and it was a while ago.
                abandonRequest()
                refreshIdlePhase()
                return
            }
            if request.noteID != nil {
                abandonRequest()
                refreshIdlePhase()
                // Yap has written it down. Or it was done before Yap heard that it was for a draft,
                // and hands the words back: they wait on the bar, and nothing types them.
                if text.isEmpty { noteWasWritten(request) } else { offer(text) }
                return
            }
            if !text.isEmpty, session.finalTextId != lastHandledFinalId {
                lastHandledFinalId = session.finalTextId
                place(text, for: request, completedAt: session.updatedAt)
            }
            abandonRequest()
            refreshIdlePhase()
        case .idle:
            watchdog?.cancel()
            log("nothing_heard", ["request": request.id, "trigger": request.trigger.rawValue])
            let quiet = request.trigger == .autoListen
            // Nobody asked for that one, and it was no speech after all: a word the room put in
            // the field goes. One the user asked for stays, as they saw it.
            if quiet, inkRequest == request.id { discardInk?() }
            abandonRequest()
            refreshIdlePhase()
            if let restoring, restoring.requestID == request.id { return keepWhatWasOnScreen(of: restoring.take) }
            if !quiet {
                flash(session.errorMessage ?? "Didn't catch that")
            }
        case .error:
            watchdog?.cancel()
            log("error", ["request": request.id])
            abandonRequest()
            refreshIdlePhase()
            if let restoring, restoring.requestID == request.id { return keepWhatWasOnScreen(of: restoring.take) }
            flash(session.errorMessage ?? "Yap couldn't listen", duration: 4)
        }
    }

    /// For whoever is new to it the bar says how a hands-free dictation is finished.
    private func countTake(_ request: YapKeyboardPendingRequest) {
        guard request.trigger != .hold, request.noteID == nil else { return }
        let count = memory.handsFreeTakes
        takesSoFar = count
        if count < YapDictationBar.coachedTakes { memory.handsFreeTakes = count + 1 }
    }

    /// With no dictation in flight, the voice key shows whether a tap dictates in place
    /// (bridge warm) or first has to open Yap (bridge cold).
    private func refreshIdlePhase() {
        idlePhaseGeneration &+= 1
        guard activeRequest == nil else { return }
        let next: YapKeyboardVoicePhase
        if !hasFullAccess {
            next = .needsFullAccess
        } else if store.isBridgeWarm() {
            next = .ready
        } else {
            next = .needsWake
        }
        if phase != next {
            phase = next
        }
    }

    /// Background-queue variant for the 2-second warmth timer so periodic bridge-status
    /// file reads never touch the main thread during active typing.
    private func refreshIdlePhaseAsync() {
        guard isVisible, activeRequest == nil else { return }
        if !hasFullAccess {
            idlePhaseGeneration &+= 1
            if phase != .needsFullAccess { phase = .needsFullAccess }
            return
        }
        guard !warmthCheckInFlight else { return }
        warmthCheckInFlight = true
        idlePhaseGeneration &+= 1
        let generation = idlePhaseGeneration
        let store = self.store
        ioQueue.async { [weak self] in
            let warm = store.isBridgeWarm()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.warmthCheckInFlight = false
                    guard self.idlePhaseGeneration == generation else { return }
                    guard self.isVisible, self.activeRequest == nil, self.hasFullAccess else { return }
                    let next: YapKeyboardVoicePhase = warm ? .ready : .needsWake
                    if self.phase != next { self.phase = next }
                }
            }
        }
    }

    /// Puts a finished dictation where it belongs. It is only inserted by itself when the
    /// cursor is certainly where the dictation was asked for; otherwise the bar shows
    /// "Dictation ready" with Insert and Discard. A reply must never land in another chat.
    private func place(_ text: String, for request: YapKeyboardPendingRequest, completedAt: Date) {
        guard isInOrdinaryField else {
            pendingIsInHistory = request.isLipReading != true
            return withhold(text)
        }
        if inkRequest == request.id {
            // What the app shows now, and not what it was handed.
            var state = inkState?() ?? .none
            if state == .live, request.anchor?.sensitivity != .ordinary {
                // The field is not what it was when they went in, or nobody knows what it was: they
                // stay, and the rest is asked about.
                leaveInk?()
                state = .none
            }
            if let inkLeft { return placeRest(of: text, after: inkLeft, for: request, completedAt: completedAt) }
            switch state {
            case .live:
                // It is in the field it was asked for in, and the user has watched it there.
                log("deliver", ["request": request.id, "decision": "ink", "chars": text.count])
                landsInk = true
                land(text)
                landsInk = false
                return
            case .untidy:
                log("deliver", ["request": request.id, "decision": "ask", "reason": "ink_untidy", "chars": text.count])
                offer(text)
                return
            case .none:
                // An app that cannot have marked text: it goes in as it always did.
                inkRequest = nil
            }
        }
        let decision: YapPendingDeliveryDecision
        let current = currentAnchor?()
        if let current {
            decision = YapPendingDeliveryLogic.decide(
                anchor: request.anchor,
                current: current,
                completedAt: completedAt,
                wake: request.wake,
                isUninterrupted: uninterruptedRequest == request.id
            )
        } else {
            decision = .askFirst(.unverifiable)
        }
        switch decision {
        case .insert:
            log("deliver", ["request": request.id, "decision": "insert", "chars": text.count])
            land(text)
        case .askFirst(let reason):
            log("deliver", [
                "request": request.id, "decision": "ask", "reason": reason.rawValue,
                "branch": reason == .unverifiable
                    ? YapPendingDeliveryLogic.unverifiableBranch(anchor: request.anchor, current: current) : nil,
                "lost": request.anchorLoss?.rawValue,
                "chars": text.count
            ])
            offer(text, isInHistory: request.isLipReading != true)
        }
    }

    /// A dictation that belongs at the cursor: by the Studio first, which may have it wait on
    /// the bar, or find that it was one of the words offered there.
    private func land(_ text: String, offersUndo: Bool = false) {
        switch dictationArrives?(text) ?? .insert(text) {
        case .insert(let text):
            deliver(text, offersUndo: offersUndo)
        case .taken:
            // Nothing is in the field yet that could be sent.
            stopTimingSend()
            lastResult = text
            lastDeliveryAt = Date()
        }
    }

    /// Insert on the proof strip: it goes in as it stands there.
    func insertProofed(_ text: String) {
        deliver(text)
    }

    /// - Parameters:
    ///   - offersUndo: the text was not asked for at this cursor a moment ago, so Undo
    ///     leads the bar for as long as it can still take it back out.
    ///   - copies: whether the keyboard may put it on the clipboard. Yap already has, for
    ///     a dictation that came from the Action Button.
    private func deliver(_ text: String, offersUndo: Bool = false, copies: Bool = true) {
        guard isInOrdinaryField else { return withhold(text) }
        dropAftermath()
        let inserted = insertText?(text + " ") ?? false
        if inserted {
            let deliveredAt = YapDictationSendClock.now()
            sendDocumentID = currentDocumentID?()
            checkPrivacyLockForSend()
            checkFieldForSend()
            sendTracker.dictationDelivered(
                at: deliveredAt,
                wordCount: text.split(whereSeparator: \.isWhitespace).count,
                insertedCharCount: text.count
            )
            // Not every app reports what the keyboard itself puts in.
            checkWhetherSentSoon()
        } else {
            stopTimingSend()
        }
        lastResult = text
        lastDeliveryAt = Date()
        showsResultActions = inserted
        offersUndoFirst = inserted && offersUndo
        if copies, settings.autoCopyDictations, hasFullAccess {
            // Nobody pressed Copy: it stays on this iPhone, and never replaces what was
            // just copied on a Mac nearby (Universal Clipboard). Copy still goes there.
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
            onOwnCopy?()
            flash(inserted ? "Inserted · Copied" : "Copied", duration: offersUndo ? 6 : 1.4)
        } else if inserted {
            flash("Inserted", duration: offersUndo ? 6 : 1.4)
        }
    }

    /// Insert on "Dictation ready".
    func insertPending() {
        guard let text = pendingText else { return }
        guard !isPrivacyLockOnOrUnknown else {
            dropWhatWaits()
            return flashNotTyped()
        }
        pendingText = nil
        log("pending.insert", ["chars": text.count])
        deliver(text)
    }

    /// Discard on "Dictation ready". The text is still in Yap's history.
    func discardPending() {
        guard pendingText != nil else { return }
        pendingText = nil
        stopTimingSend()
        log("pending.discard")
        flash(pendingIsInHistory ? "Discarded · Still in Yap" : "Discarded · Still Copied")
    }

    // MARK: - Result Actions

    func copyLastResult() {
        guard let lastResult else { return }
        guard hasFullAccess else {
            flash("Copy needs Full Access")
            return
        }
        copyByHand(lastResult)
    }

    /// Somebody pressed Copy: it goes wherever the clipboard goes, a Mac nearby included.
    private func copyByHand(_ text: String) {
        UIPasteboard.general.string = text
        onOwnCopy?()
        flash("Copied", duration: 1.4)
    }

    func insertLastResultAgain() {
        guard let lastResult else { return }
        guard isInOrdinaryField else { return flash("Can't type this here") }
        if insertText?(lastResult + " ") ?? false {
            flash("Inserted", duration: 1.4)
        }
    }

    /// A key was typed: the result actions for the last dictation make way.
    func userTyped() {
        if showsResultActions {
            showsResultActions = false
        }
        if offersUndoFirst {
            offersUndoFirst = false
        }
        // What was pasted is watched a little longer: it may be sent now.
        if draftBar != nil { draftBar = nil }
    }

    // MARK: - Undo

    /// The keyboard inserted `text` at the cursor.
    func recordInsertion(_ text: String, checkUndo: Bool = true) {
        undo.record(text)
        let nextCanUndo = undo.canUndo
        if canUndo != nextCanUndo {
            canUndo = nextCanUndo
        }
        ownEditHappened()
        // Check that the app took the text as it was given (a field with a length limit,
        // or one that rewrites what is typed, may not have).
        if checkUndo {
            scheduleUndoCheck()
        }
    }

    /// The keyboard changed the text itself (a key, Delete, Undo).
    func ownEditHappened() {
        lastOwnEditAt = Date()
    }

    /// How many backward deletes take the last insertion back out, or `nil` when the text
    /// in front of the cursor is no longer exactly what the keyboard put there.
    func popUndo() -> Int? {
        let count = undo.popForUndo(contextBeforeInput: contextBeforeInput?())
        let nextCanUndo = undo.canUndo
        if canUndo != nextCanUndo {
            canUndo = nextCanUndo
        }
        if offersUndoFirst {
            // Used, or no longer possible: either way the bar goes back to normal.
            offersUndoFirst = false
            showsResultActions = false
            note = count == nil ? note : nil
        }
        log("undo", ["chars": count, "refused": count == nil])
        return count
    }

    /// Called whenever the text or the selection changes. The cursor moving, an edit, or a
    /// different field make Undo unsafe: it is switched off before it can be pressed.
    ///
    /// - Parameter documentID: Pre-read document identifier for this callback when available,
    ///   avoiding redundant `UITextDocumentProxy.documentIdentifier` XPC reads per keystroke.
    func documentChanged(documentID: String?? = nil) {
        checkFieldOfRequest()
        scheduleUndoCheck()
        checkWhetherSent()
        // A different field: say so at once, so an Action Button dictation is not aimed
        // at the one the cursor just left. Read only the document ID (1 XPC read instead
        // of 5 via `currentAnchor`) and only stamp full anchor when it actually changed.
        if isOnScreen, presenceTimer != nil {
            let docID = documentID != nil ? documentID! : (currentDocumentID?() ?? currentAnchor?().documentID)
            if docID != presenceAnchor?.documentID {
                stampPresence()
            }
        }
    }

    private func scheduleUndoCheck() {
        guard undo.canUndo else { return }
        undoCheck?.cancel()
        // Right after the keyboard's own insertion some apps still report the old text.
        let wait = max(0, 0.35 - Date().timeIntervalSince(lastOwnEditAt))
        undoCheck = Task { @MainActor [weak self] in
            if wait > 0 {
                try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
            }
            guard !Task.isCancelled, let self else { return }
            self.undo.validate(contextBeforeInput: self.contextBeforeInput?())
            if self.canUndo != self.undo.canUndo {
                self.canUndo = self.undo.canUndo
            }
            if !self.canUndo, self.offersUndoFirst {
                self.offersUndoFirst = false
            }
        }
    }

    // MARK: - Start To Send

    /// Before a dictation is timed, when its text lands, and before its send is recorded.
    private func checkFieldForSend() {
        sendTracker.isInSensitiveField = isSensitiveField?() ?? true
    }

    /// Before a dictation is timed and when its text lands; `saveSend` asks once more.
    /// `settings` cannot tell: it has the lock off when there are no saved settings, and goes by
    /// the file alone where the other copy says something else.
    private func checkPrivacyLockForSend() {
        sendTracker.isPrivacyLocked = !store.isPrivacyLockConfirmedOff()
    }

    /// The keyboard put `text` in the field for the user. Called before it does.
    func willInsertForSend(_ text: String, returnKeyType: @autoclosure () -> YapReturnKeyType) {
        if pastedDraft?.isAwaitingSend == true {
            let now = YapDictationSendClock.now()
            if !text.hasSuffix("\n") {
                pastedDraft?.edited(at: now)
            } else if pastedDraft?.returnPressed(at: now, returnKeyType: returnKeyType().rawValue) == true {
                draftWasSent()
            }
        }
        guard sendTracker.isAwaitingSend else { return }
        let now = YapDictationSendClock.now()
        guard text.hasSuffix("\n") else {
            sendTracker.userEdited(at: now)
            return
        }
        checkFieldForSend()
        // The keys on screen have no Shift+Return or ⌘Return.
        saveSend(sendTracker.returnOrSendKeyPressed(
            at: now, isShiftModified: false, isCommandModified: false, returnKeyType: returnKeyType().rawValue
        ))
    }

    func deletedForSend() {
        guard sendTracker.isAwaitingSend || pastedDraft?.isAwaitingSend == true else { return }
        lastDeleteAt = YapDictationSendClock.now()
        pastedDraft?.edited(at: lastDeleteAt)
        sendTracker.userEdited(at: lastDeleteAt)
    }

    /// The dictation being timed will not be sent, or not in a way that can be told.
    func stopTimingSend() {
        sendRecheck?.cancel()
        sendRecheck = nil
        sendFieldWasAllSelected = false
        lastDeleteAt = -.infinity
        sendTracker.cancelled()
    }

    /// The app's own Send button cannot be seen from here, only that the field is empty
    /// afterward without the user having emptied it.
    private func checkWhetherSent() {
        guard sendTracker.isAwaitingSend || pastedDraft?.isAwaitingSend == true,
              let extent = currentFieldExtent?() ?? nil else { return }
        if let current = currentDocumentID?(), let sendDocumentID, current != sendDocumentID {
            sendTracker.fieldOrAppChanged()
            pastedDraft?.leftTheField()
            return
        }
        let now = YapDictationSendClock.now()
        let mayHaveEmptiedIt = sendFieldWasAllSelected || now - lastDeleteAt < Self.deleteSettleSeconds
        sendFieldWasAllSelected = extent.isAllSelected
        if pastedDraft?.fieldChanged(
            at: now, before: extent.before, after: extent.after, hadRecentDelete: mayHaveEmptiedIt
        ) == true { draftWasSent() }
        if pastedDraft?.needsRecheck == true { checkWhetherSentSoon() }
        guard sendTracker.isAwaitingSend else { return }
        // Only an empty field can mean a send.
        if extent.before == 0, extent.after == 0 { checkFieldForSend() }
        saveSend(sendTracker.hostDocumentChanged(
            at: now, beforeLength: extent.before, afterLength: extent.after, hadRecentDeleteOrCut: mayHaveEmptiedIt
        ))
        if sendTracker.needsHostRecheck { checkWhetherSentSoon() }
    }

    /// Once the app has had time to show the keyboard's last edit.
    private func checkWhetherSentSoon() {
        guard sendRecheck == nil else { return }
        sendRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(YapDictationSendSessionTracker.hostSettleSeconds * 1000) + 20))
            guard !Task.isCancelled, let self else { return }
            self.sendRecheck = nil
            self.checkWhetherSent()
        }
    }

    private func saveSend(_ sample: YapDictationSendSample?) {
        guard let sample, hasFullAccess else { return }
        let store = self.store
        let diagnostics = self.diagnostics
        // Off the main thread, and kept running until it is written: iOS ends a keyboard it
        // suspends while it holds a lock in the App Group.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving dictation timing") { expired in
            guard !expired else { return }
            do {
                // Privacy Lock may have come on in Yap without this keyboard having heard yet.
                guard let all = try YapDictationSendLatencyStore.record(sample, in: store) else { return }
                (diagnostics ?? .shared).log(.keyboard, "send_timing", [
                    "ms": Int(sample.startToSendSeconds * 1000),
                    "average_ms": all.averageStartToSendSeconds.map { Int($0 * 1000) },
                    "median_ms": all.medianStartToSendSeconds.map { Int($0 * 1000) },
                    "sent": all.sampleCount,
                    "signal": sample.sendSignal.rawValue
                ])
            } catch {
                (diagnostics ?? .shared).log(.keyboard, "send_timing.not_saved")
            }
        }
    }

    // MARK: - Typing Pace

    /// The field the letter keys type into. Nothing is timed under Privacy Lock, in a field
    /// that may hold something private or did not say what it is, or where it cannot be kept.
    func cadenceField(_ field: YapKeyboardFieldContext) {
        let isBlocked = settings.privacyLockEnabled || !knowsPrivacyLock || !hasFullAccess || !field.hasTraits
            || !field.traits.policy.allowsLearning
        if cadence.isBlocked != isBlocked { cadence.isBlocked = isBlocked }
    }

    /// How many characters went in, never which.
    func timeTyping(_ count: Int) {
        saveCadence(cadence.typed(count, at: ProcessInfo.processInfo.systemUptime))
    }

    func timeDeletion() {
        cadence.deleted()
    }

    private func saveCadence(_ sample: YapCadenceSample?) {
        guard let sample, hasFullAccess else { return }
        let store = self.store
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving typing pace") { expired in
            guard !expired else { return }
            // Asks the saved settings first: Privacy Lock may have come on in Yap meanwhile.
            YapCircadianSampleStore.recordTyping(sample, in: store)
        }
    }

    // MARK: - Quick Catch-Up Window

    /// Remembers the window chosen in the drawer for Yap and the Live Activity too.
    func setCatchUpWindow(_ window: YapCatchUpWindow) {
        guard hasFullAccess else { return }
        // Read again first, so nothing Yap saved in the meantime is overwritten.
        settingsGeneration &+= 1
        settingsLoadedAt = Date()
        var fresh = store.loadSettings()
        guard fresh.defaultCatchUpWindow != window else {
            if fresh != settings { settings = fresh }
            return
        }
        fresh.defaultCatchUpWindow = window
        guard store.saveSettings(fresh) else { return flash("Couldn't save. Try again") }
        settings = fresh
    }

    // MARK: - Helpers

    /// Without Full Access the shared container cannot be written, so nothing is logged.
    func log(_ event: String, _ fields: KeyValuePairs<String, Any?> = [:]) {
        guard hasFullAccess else { return }
        (diagnostics ?? .shared).log(.keyboard, event, fields)
    }

    func flash(_ message: String, duration: TimeInterval = 2.2) {
        note = message
        noteTask?.cancel()
        noteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard !Task.isCancelled, let self, self.note == message else { return }
            self.note = nil
        }
    }

    private func observe(_ name: YapDarwinNotification, _ handler: @escaping @MainActor (KeyboardExtensionViewModel) -> Void) {
        let token = YapDarwinNotifier.shared.observe(name) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                handler(self)
            }
        }
        observerTokens.append((token, name))
    }

    private func observeBridge() {
        observe(.sessionUpdated) { $0.refreshSession() }
        observe(.bridgeChanged) { $0.refreshSession() }
        observe(.keyboardDelivery) { $0.handleDirectDelivery() }
        observe(.storeUpdated) { model in
            model.reloadSettings()
            if model.isVisible { model.onStoreUpdated?() }
            // Only when Catch-Up has been opened, and off the main thread.
            model.reloadTurns()
        }
        // A switch was flipped in Settings → Keyboard while this keyboard is alive.
        observe(.keyboardPreferencesChanged) { $0.reloadKeyboardPreferences() }
    }
}

/// The text field the keyboard types into, as the typing engine sees it.
///
/// Every read goes to the controller's `textDocumentProxy` at that moment: the proxy
/// object is replaced when the field changes, so it is never kept. What it reports may be
/// stale, `nil` or cut short, which is why nothing is decided from it directly: the
/// coordinator's shadow buffer stands between.
///
/// Nothing is read until `attach()`. The typing session is built in `viewDidLoad`, before
/// the app in front has finished connecting to the keyboard, and a proxy asked then
/// answers with whatever it has, which for `documentIdentifier` can be a `nil` that Swift
/// does not survive. Until the keyboard is about to appear this bridge says "no field".
final class YapDocumentProxyBridge: YapTextInputBridge {
    private weak var controller: KeyboardViewController?
    /// The keyboard is about to appear, or has: the proxy may be read.
    private(set) var isAttached = false

    init(controller: KeyboardViewController) {
        self.controller = controller
    }

    /// Called from `viewWillAppear`. From here on the bridge reads the real field.
    func attach() {
        isAttached = true
    }

    private var proxy: UITextDocumentProxy? {
        guard isAttached else { return nil }
        return controller?.textDocumentProxy
    }

    var documentContextBeforeInput: String? { proxy?.documentContextBeforeInput }
    var documentContextAfterInput: String? { proxy?.documentContextAfterInput }
    var selectedText: String? { proxy?.selectedText }
    var hasText: Bool { proxy?.hasText ?? false }
    /// Read by selector and checked, never through the Swift property: a `nil` from
    /// Objective-C bridged to the non-optional `UUID` it is declared as is a trap.
    var documentIdentifier: String? { YapSafeDocumentIdentifier.readString(from: proxy) }

    func insertText(_ text: String) {
        controller?.typeFromKeys(text)
    }

    func deleteBackward() {
        controller?.deleteFromKeys()
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        proxy?.adjustTextPosition(byCharacterOffset: offset)
    }

    /// Every proxy takes it. What the app behind it makes of it is seen in what it shows after:
    /// `YapLiveInkEngine`.
    var supportsMarkedText: Bool { proxy != nil }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        guard isAttached else { return }
        controller?.markFromKeys(markedText, selectedRange: selectedRange)
    }

    func unmarkText() {
        guard isAttached else { return }
        controller?.unmarkFromKeys()
    }
}

/// The Yap keyboard extension. Stays light: it links only `YapCore`, never `FluidAudio`
/// or Core ML, and leaves all audio work to the host app.
final class KeyboardViewController: UIInputViewController {
    /// The shared store this keyboard reads and writes: Yap's, as iOS makes the keyboard.
    /// Everything the keyboard keeps goes through this one, so a keyboard made on another
    /// store never touches the App Group.
    private let store: YapSharedStore
    private let viewModel: KeyboardExtensionViewModel
    private var surface: YapKeyboardSurfaceController?
    private var typing: YapKeyboardTypingSession?
    private var heightConstraint: NSLayoutConstraint?
    private var documentBridge: YapDocumentProxyBridge?
    private var phaseSink: AnyCancellable?
    private var deckSink: AnyCancellable?
    private var isQwerty = false
    private var drawerOpen = false
    /// The contact names, text replacements and learned corrections are in the typing
    /// engine for the keyboard as it is on screen now.
    private var lexiconsLoaded = false
    /// The compact flag waiting for the turn of the run loop it is published on.
    private var pendingCompact: Bool?
    private var autoListenWork: DispatchWorkItem?
    /// Goes up each time the contact names and text replacements are asked for, so an
    /// answer that arrives after a newer request is dropped.
    private var lexiconRequest = 0
    /// How many of the answers to it are still on their way.
    private var lexiconsAwaited = 0
    /// Where the cursor was when they were last asked for, or let go of.
    private var lexiconPlace: LexiconPlace?

    private struct LexiconPlace: Equatable {
        var document: String?
        var traits: YapTextFieldTraits
        var contentType: String?
        var sensitivity: YapFieldSensitivity
        var isPrivacyLocked: Bool
    }
    /// How often `textDidChange` may read the keyboard preferences again.
    private static let preferencesReloadInterval: TimeInterval = 1
    /// What is left to go in of a dictation that lands a word at a time.
    private var landing: (
        text: String, document: String?, traits: YapTextTraitsFingerprint, steps: ArraySlice<YapLandingStyle.Step>, task: Task<Void, Never>
    )?

    /// What the chip has for a clipboard. The system's, but for a test that sets its own before the
    /// view is loaded.
    var incomingClipboard: (any YapIncomingClipboard)?

    /// The keyboard's one root: both `view` and `inputView`, made in `loadView()`. The
    /// system shows `inputView`, so the surface, its edges and the height constraint all
    /// go on this view and nothing in this file reaches for `view` instead.
    ///
    /// It conforms to `UIInputViewAudioFeedback`: only then does `playInputClick()` sound,
    /// and only if the user has Keyboard Clicks on.
    ///
    /// `nil` until `loadView()` has run. It is not made in a property initializer: that
    /// runs while the controller is still being initialized, before UIKit has set the
    /// controller up as an input view controller at all.
    private var rootInputView: YapAudibleInputView?

    /// How iOS makes the keyboard: on Yap's shared store. The view model is made here,
    /// before `super.init`, which is when it was made as a property with a default.
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        store = .shared
        viewModel = KeyboardExtensionViewModel(store: .shared, diagnostics: nil)
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    required init?(coder: NSCoder) {
        store = .shared
        viewModel = KeyboardExtensionViewModel(store: .shared, diagnostics: nil)
        super.init(coder: coder)
    }

    /// A keyboard on a store of its own, with its log in that store's folder.
    ///
    /// `ios/YapKeyboardTests` runs this controller on a simulator, where the App Group is
    /// the one the installed Yap uses: its settings are not the tests' to read or to
    /// overwrite.
    init(store: YapSharedStore) {
        self.store = store
        viewModel = KeyboardExtensionViewModel(
            store: store,
            diagnostics: YapDiagnosticLog(directory: store.containerURL)
        )
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        autoListenWork?.cancel()
        phaseSink?.cancel()
        deckSink?.cancel()
    }

    /// Makes the root the way UIKit expects of an input view controller.
    ///
    /// `super.loadView()` runs first. It is what makes the controller's `view` and
    /// `inputView` one object and registers that with the keyboard's host; a controller
    /// that assigns its own views instead skips it. Only then is the system's plain
    /// `UIInputView` replaced by ours, through `inputView`, the one property UIKit documents
    /// for that, which moves `view` along with it.
    ///
    /// The root keeps `translatesAutoresizingMaskIntoConstraints` on, the way the view
    /// from `super.loadView()` has it. The keyboard's host adds no constraints of its own
    /// to the root: it gives it a frame and a width-and-height autoresizing mask, and that
    /// frame is the only thing that says how wide the keyboard is and where it starts.
    /// With the flag off Auto Layout does not look at the frame. All it then knows about
    /// the root is the keyboard's height constraint, so the root is laid out at its full
    /// height and zero wide: the voice keyboard was centred on the screen's left edge with
    /// only its right half showing, and Native Keyboard, laid out for no width, had no
    /// keys at all (Build 9).
    ///
    /// The height is the keyboard's own: `allowsSelfSizing`, and the one constraint made in
    /// `viewDidLoad`. The host reads that and sizes itself, and so the root's frame, to it.
    override func loadView() {
        super.loadView()
        // `.keyboard`, as before. On an iPhone 16 Pro on iOS 27 the glass sheet behind
        // Yap's keys and behind the system keyboard's read the same to the pixel,
        // `RGB(32, 32, 32)` with the same rim: this style puts nothing of its own over the
        // system's glass. What made Yap look more solid was the keys' own fill
        // (`YapKeyboardSurfacePalette.GlassKeyFill`), not the view they sit in.
        let root = YapAudibleInputView(frame: .zero, inputViewStyle: .keyboard)
        // Let the height constraint size the keyboard instead of the system default, which
        // is what clipped the top and bottom rows before.
        root.allowsSelfSizing = true
        // What the host sets as well. Said here so that the root follows whatever it is
        // put in from the first frame it is given, whichever host that is.
        root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Nothing of Yap's is painted behind the keys: the system's glass is the backdrop.
        root.backgroundColor = YapKeyboardSurfacePalette.touchCatchingClear
        root.isOpaque = false
        // A callout over the top row of keys reaches above the keyboard's own bounds.
        root.clipsToBounds = false
        inputView = root
        rootInputView = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard let rootInputView else { return }
        assert(
            view === rootInputView && inputView === rootInputView,
            "The keyboard's view and inputView must be the one root input view"
        )

        // Nothing in here asks the text field anything. The app in front may not have
        // finished connecting yet: `needsInputModeSwitchKey` and every read of
        // `textDocumentProxy` wait for `viewWillAppear`.
        viewModel.hasFullAccess = hasFullAccess
        viewModel.insertText = { [weak self] text in
            guard let self, self.viewModel.isVisible else { return false }
            self.land(text)
            return true
        }
        viewModel.currentAnchor = { [weak self] in
            guard let self else { return YapDocumentAnchor(documentID: nil, contextBeforeInput: nil) }
            let proxy = self.textDocumentProxy
            return YapDocumentAnchor(
                // By selector, and checked: see `YapSafeDocumentIdentifier`.
                documentID: YapSafeDocumentIdentifier.read(from: proxy),
                contextBeforeInput: proxy.documentContextBeforeInput,
                // What kind of field this is: an empty message field and an empty search
                // field differ in these when they differ in nothing else.
                traits: self.fieldFingerprint()
            )
        }
        viewModel.contextBeforeInput = { [weak self] in
            self?.textDocumentProxy.documentContextBeforeInput
        }
        viewModel.currentDocumentID = { [weak self] in
            guard let self else { return nil }
            return YapSafeDocumentIdentifier.readString(from: self.textDocumentProxy)
        }
        viewModel.openHostApp = { [weak self] url, completion in
            guard let self else {
                completion(false)
                return
            }
            self.open(url, completion: completion)
        }
        viewModel.openSystemSettings = { [weak self] in
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            self?.open(url, completion: { _ in })
        }

        let actions = YapKeyboardActions(
            onVoiceTap: { [weak self] in self?.viewModel.voiceTapped() },
            onVoiceHoldBegan: { [weak self] in self?.viewModel.voiceHoldBegan() },
            onVoiceHoldEnded: { [weak self] in self?.viewModel.voiceHoldEnded() },
            onVoiceCancel: { [weak self] in self?.viewModel.voiceCancelled() },
            onInsertText: { [weak self] text in
                self?.viewModel.userTyped()
                // A snippet or a recap was not written here. The voice deck's Space was.
                self?.insertTextTracked(text, isUsersOwn: text == " ")
            },
            onDeleteBackward: { [weak self] in
                self?.viewModel.userTyped()
                self?.typing?.leaveInk()
                self?.viewModel.deletedForSend()
                self?.deleteDirectly()
                self?.viewModel.ownEditHappened()
                self?.typing?.noteExternalEdit()
            },
            onDeleteWord: { [weak self] in self?.deleteWordBackward() },
            onNewLine: { [weak self] in
                self?.viewModel.userTyped()
                self?.insertTextTracked("\n")
            },
            onUndo: { [weak self] in self?.performUndo() },
            onCopyLast: { [weak self] in self?.viewModel.copyLastResult() },
            onInsertLastAgain: { [weak self] in self?.viewModel.insertLastResultAgain() },
            onInsertPending: { [weak self] in self?.viewModel.insertPending() },
            onDiscardPending: { [weak self] in self?.viewModel.discardPending() },
            onCatchUpWindowChange: { [weak self] window in self?.viewModel.setCatchUpWindow(window) },
            // The transcript is read when Catch-Up is first opened, not before.
            onCatchUpOpen: { [weak self] in self?.viewModel.loadTurnsIfNeeded() },
            onInsertPunctuation: { [weak self] mark in self?.insertPunctuation(mark) },
            onNextKeyboard: { [weak self] in self?.advanceToNextInputMode() },
            onLayoutChange: { [weak self] isQwerty, drawerOpen in
                self?.isQwerty = isQwerty
                self?.drawerOpen = drawerOpen
                self?.updateHeight(animated: true)
            },
            onLipRead: { [weak self] in self?.viewModel.openLipReading() },
            onImportStickers: { [weak self] in self?.viewModel.openStickerImporter() },
            onDictateNote: { [weak self] id in
                self?.viewModel.dictateNote(id, isDraft: self?.typing?.drawers.notes.card?.draft != nil)
            },
            drafts: .init(
                onTalkInto: { [weak self] in self?.viewModel.talkIntoDraft() },
                onHoldInto: { [weak self] in self?.viewModel.voiceHoldDrafted() },
                onContinueInYap: { [weak self] in self?.viewModel.continueInYap() },
                onUndoCancel: { [weak self] in self?.viewModel.undoCancel() },
                onBar: { [weak self] in self?.viewModel.perform($0) },
                onPaste: { [weak self] in self?.viewModel.pasteDraft($0, $1, state: $2) },
                onCopy: { [weak self] in self?.viewModel.copyDraft($0) },
                onLift: { [weak self] in self?.viewModel.liftLastResult() }
            )
        )

        // The keyboard's settings: Settings → Keyboard, read from the shared store and
        // mapped one for one (`YapKeyboardRuntimeSettings.init(preferences:)`). Without
        // Full Access the store cannot be read and these are Apple's defaults.
        let documentBridge = YapDocumentProxyBridge(controller: self)
        self.documentBridge = documentBridge
        let typing = YapKeyboardTypingSession(
            bridge: documentBridge,
            settings: YapKeyboardRuntimeSettings(preferences: viewModel.keyboardPreferences),
            // A plain field until the real one can be asked, in `viewWillAppear`.
            field: YapKeyboardFieldContext(showsGlobe: true),
            deferInitialSessionSync: true,
            // On this keyboard's own store. Neither reads anything yet: the drawers wait to be
            // opened, and the Mac's chip for the field to be known.
            drawers: YapKeyboardDrawerModel(store: store, worker: Self.keptRunning(on: "app.yap.keyboard.drawers")),
            macDraft: YapContinueFromMacModel(store: store, worker: Self.keptRunning(on: "app.yap.keyboard.mac")),
            incoming: makeIncomingChips(),
            keepsakes: store,
            followUpWorker: Self.keptRunningFromTheCall(on: "app.yap.keyboard.followups")
        )
        // From here on every change to them reaches the session as it is made.
        viewModel.onKeyboardPreferencesChanged = { [weak self] previous in
            guard let self else { return }
            self.typing?.apply(self.viewModel.keyboardPreferences, replacing: previous)
            // Taller keys, a row more, or Reed: the height is the settings' too.
            self.updateHeight(animated: self.viewModel.isVisible)
        }
        typing.isPrivacyLocked = viewModel.settings.privacyLockEnabled
        viewModel.onPrivacyLockChanged = { [weak self] _ in self?.syncPrivacyLock() }
        // Off: only now is anything looked for on the clipboard, from Yap and from the Mac.
        viewModel.onPrivacyLockKnown = { [weak self] in self?.syncPrivacyLock() }
        viewModel.onStoreUpdated = { [weak typing] in
            // The lock may be on in one saved copy only, which `settings` does not show.
            typing?.silent.gateMayHaveChanged()
            typing?.macDraft.refresh()
            typing?.incoming.refresh()
            typing?.followUps.storeWasUpdated()
        }
        connectNotes(typing)
        viewModel.onOwnCopy = { [weak typing] in typing?.incoming.noteOwnCopy() }
        connectInk(typing)
        typing.onLocalEdit = { [weak self] in self?.viewModel.userTyped() }
        connectFollowUps(typing)
        // The microphone of a letter deck that has one of its own: Yap's is on the bar.
        typing.onMicTap = { [weak self] in self?.viewModel.voiceTapped() }
        typing.onMicHoldBegan = { [weak self] in self?.viewModel.voiceHoldBegan() }
        typing.onMicHoldEnded = { [weak self] in self?.viewModel.voiceHoldEnded() }
        typing.onMicHoldCancelled = { [weak self] in self?.viewModel.voiceHoldInterrupted() }
        self.typing = typing
        connectStudio(typing)
        isQwerty = typing.isDeckActive
        // The Mic keycap shows whether a press dictates here or first has to open Yap.
        typing.voicePhase = viewModel.phase
        phaseSink = viewModel.$phase
            .removeDuplicates()
            .sink { [weak typing] phase in typing?.voicePhase = phase }
        // Switched to Native Keyboard in Settings while this keyboard is up: the letters
        // need their lexicons now. Voice-only never loads them.
        deckSink = typing.$isDeckActive
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isActive in
                guard let self else { return }
                self.lexiconsLoaded = false
                if isActive { self.syncLexicons() }
                // The height follows the mode from here as well as from the bar's
                // `onLayoutChange`: SwiftUI reports a change only while the bar is on
                // screen, and a keyboard left at the other mode's height is cut short
                // or has a gap under it.
                if self.isQwerty != isActive {
                    self.isQwerty = isActive
                    self.updateHeight(animated: self.viewModel.isVisible)
                }
            }

        // SwiftUI bar and voice deck, the UIKit key deck, and the callout overlay on top.
        let surface = YapKeyboardSurfaceController(
            session: typing,
            chrome: AnyView(KeyboardExtensionRootView(viewModel: viewModel, typing: typing, actions: actions)),
            isOverSystemBackdrop: true
        )
        addChild(surface)
        surface.view.translatesAutoresizingMaskIntoConstraints = false
        rootInputView.addSubview(surface.view)
        NSLayoutConstraint.activate([
            surface.view.leadingAnchor.constraint(equalTo: rootInputView.leadingAnchor),
            surface.view.trailingAnchor.constraint(equalTo: rootInputView.trailingAnchor),
            surface.view.topAnchor.constraint(equalTo: rootInputView.topAnchor),
            surface.view.bottomAnchor.constraint(equalTo: rootInputView.bottomAnchor)
        ])
        surface.didMove(toParent: self)
        self.surface = surface
        surface.deck.hardwareStyle = viewModel.settings.hardwareDeckStyle

        // Globe: every touch on the key goes to the system, which switches keyboard on a
        // tap and shows its list of keyboards on a long press.
        surface.deck.globeControl.addTarget(
            self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents
        )
        surface.deck.onGlobeTap = { [weak self] in self?.advanceToNextInputMode() }

        // Explicit height for the whole input view, on the root the system shows. Priority
        // 999 so it never fights the temporary constraints iOS installs while the keyboard
        // animates in.
        let height = rootInputView.heightAnchor.constraint(equalToConstant: currentHeight)
        height.priority = UILayoutPriority(999)
        height.isActive = true
        heightConstraint = height

        // The system went Light or Dark with the keyboard up, and the glass behind the keys
        // with it. The proxy does not follow: it says what the field asked for when the
        // keyboard came up, for as long as it is up (seen on iOS 27.3).
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (keyboard: Self, _: UITraitCollection) in
            keyboard.glassDidChangeAppearance()
        }
    }

    /// What was copied, and what Yap sent here. Which copy was seen last is remembered in the
    /// keyboard's own defaults, so that one that was answered is not offered again.
    private func makeIncomingChips() -> YapIncomingChipModel {
        let memory = YapKeyboardMemory(store: store)
        let incoming = YapIncomingChipModel(
            store: store, clipboard: incomingClipboard ?? YapSystemIncomingClipboard(), record: memory.clipboardRecord,
            save: { memory.clipboardRecord = $0 }, worker: Self.keptRunning(on: "app.yap.keyboard.incoming")
        )
        // Not every app says at once that its field has become another.
        incoming.lookAgain = { [weak self] in
            guard let self, self.viewModel.isVisible else { return }
            self.fieldIsNow(self.currentField())
        }
        return incoming
    }

    /// The note card, to the microphone and to the field it must not be seen over.
    private func connectNotes(_ typing: YapKeyboardTypingSession) {
        viewModel.onNoteDictation = { [weak typing] id in typing?.drawers.notes.setDictating(id) }
        let drawers = typing.drawers, notes = drawers.notes
        viewModel.drafts = .init(
            open: { [weak drawers] in drawers?.openDraft($0) },
            closeIfBlank: { [weak drawers] in
                if drawers?.open == .notes, drawers?.notes.card?.draft != nil, drawers?.notes.card?.isBlank == true {
                    drawers?.close()
                }
            },
            close: { [weak drawers] in if drawers?.open == .notes { drawers?.close() } },
            isOpen: { [weak drawers] in drawers?.open == .notes && drawers?.notes.card?.id == $0 },
            openID: { [weak drawers] in
                guard drawers?.open == .notes, drawers?.notes.card?.draft != nil else { return nil }
                return drawers?.notes.noteToDictateInto()
            },
            save: { [weak notes] text, id, done in notes?.saveDraft(text, id: id, done: done) },
            read: { [weak notes] id, done in notes?.readDraft(id, done: done) },
            mark: { [weak notes] in notes?.mark($0, as: $1) }
        )
        viewModel.takeBackInsertion = { [weak self] in self?.performUndo() ?? false }
        // Not every app says at once that its field has become another, a password's maybe.
        typing.drawers.notes.lookAgain = { [weak self] in
            guard let self, self.viewModel.isVisible else { return }
            self.fieldIsNow(self.currentField())
        }
    }

    /// The chips after a message, to the field they are for and to Undo.
    private func connectFollowUps(_ typing: YapKeyboardTypingSession) {
        // The dictation was sent: there is nothing left in the field to undo.
        typing.followUps.onOffer = { [weak self] in self?.viewModel.userTyped() }
        // What the field is by now, and not only what is in it.
        typing.followUps.lookAgain = { [weak self] in
            guard let self, self.viewModel.isVisible else { return }
            self.fieldIsNow(self.currentField())
        }
    }

    /// The words of a dictation, in the field while it is taken.
    private func connectInk(_ typing: YapKeyboardTypingSession) {
        viewModel.stageInk = { [weak typing] text in typing?.stageInk(text) ?? false }
        viewModel.inkState = { [weak typing] in
            guard let typing else { return .none }
            typing.checkInk()
            return typing.isInkLive ? .live : typing.isInkUntidy ? .untidy : .none
        }
        viewModel.leaveInk = { [weak typing] in typing?.leaveInk() }
        viewModel.discardInk = { [weak typing] in typing?.discardInk() }
        typing.onInkLeft = { [weak self] words in self?.viewModel.inkWasLeft(words) }
        typing.onInkLeftBehind = { [weak self] in self?.viewModel.inkWasLeftBehind() }
    }

    /// Reed and the Studio, to what only this controller can do for them.
    private func connectStudio(_ typing: YapKeyboardTypingSession) {
        let studio = typing.studio
        studio.onDismiss = { [weak self] in self?.dismissKeyboard() }
        studio.onUndo = { [weak self] in self?.performUndo() }
        studio.onInsertDictation = { [weak self] text in self?.viewModel.insertProofed(text) }
        studio.fieldSensitivity = { [weak self] in self?.currentField().sensitivity ?? .unknown }
        studio.onBlendChange = { [weak self] blend in self?.viewModel.setBlend(blend) }
        studio.onHideLearningIndicator = { [weak self] in self?.viewModel.hideLearningIndicator() }
        studio.onCatchUpOpen = { [weak self] in self?.viewModel.loadTurnsIfNeeded() }
        studio.snippets = { [weak self] in self?.viewModel.settings.activeSnippets ?? [] }
        typing.feedback.soundPack = viewModel.settings.soundPack
        typing.reed.onPulled = { [weak self] isReed in self?.viewModel.reedPulled(isReed) ?? false }
        typing.reed.onTransition = { [weak self] posture in
            guard let self else { return }
            if posture == .dismissed {
                self.dismissKeyboard()
            } else {
                self.updateHeight(animated: self.viewModel.isVisible)
            }
        }
        // Another row over the letters, or none: another height.
        typing.onLayoutOptionsChange = { [weak self] in self?.updateHeight(animated: false) }
        viewModel.onKeyboardFilesChanged = { [weak studio, weak typing] in
            studio?.reload()
            typing?.silent.reload()
        }
        // Murmur, and a message to be written whole, are Yap's to do: no keyboard has the microphone.
        typing.silent.onOpenYap = { [weak self] url, completion in
            guard let open = self?.viewModel.openHostApp else { return completion(false) }
            open(url, completion)
        }
        viewModel.onHeartbeat = { [weak studio, weak typing] in
            studio?.refreshSurroundings()
            typing?.incoming.refreshClipboard()
            typing?.refreshMeetingTerms()
        }
        viewModel.dictationArrives = { [weak studio] text in studio?.receive(text) ?? .insert(text) }
        // "Reset Keyboard Dictionary" may have been used while no keyboard was up.
        typing.honorReset(generation: viewModel.keyboardPreferences.dictionaryResetGeneration)
    }

    private func glassDidChangeAppearance() {
        // Not up yet, or gone again: the field may not be asked, and is when it appears.
        guard viewModel.isVisible else { return }
        let glassIsDark = traitCollection.userInterfaceStyle == .dark
        let asked = textDocumentProxy.keyboardAppearance ?? .default
        outdatedAppearance = asked == (glassIsDark ? .light : .dark) ? asked : nil
        fieldIsNow(currentField())
    }

    /// What the proxy says of the field's appearance and is no longer so. As long as it goes
    /// on saying it, the keyboard goes by its own traits, which follow the glass.
    private var outdatedAppearance: UIKeyboardAppearance?

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let fullAccess = hasFullAccess
        if viewModel.hasFullAccess != fullAccess {
            viewModel.hasFullAccess = fullAccess
        }
        viewModel.needsInputModeSwitchKey = needsInputModeSwitchKey
        updateHeight(animated: false)
        connectSendTiming()
        viewModel.keyboardWillAppear()
        // The first moment the text field can be asked about: the bridge goes live, and
        // the typing session starts on the field as it really is.
        documentBridge?.attach()
        typing?.drawers.hasStorage = fullAccess
        typing?.incoming.hasFullAccess = fullAccess
        surface?.deck.hardwareStyle = viewModel.settings.hardwareDeckStyle
        typing?.feedback.soundPack = viewModel.settings.soundPack
        // Before anything is looked for: nothing is, nor is anything of an earlier time offered,
        // until the lock is known to be off still.
        syncPrivacyLock()
        typing?.begin(field: currentField())
        if typing?.field.sensitivity == .restricted { viewModel.enteredRestrictedField() }
        // A keypad has no rows over it, and a password has no Reed.
        updateHeight(animated: false)
        if let typing { viewModel.cadenceField(typing.field) }
        syncLexicons()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        viewModel.keyboardDidAppear()
        // Pre-warm UITextChecker on the background QuickType queue after the first frame
        // is visible so the first Space press never stalls on spell-checker initialization.
        typing?.prewarmSpellChecker()
        // Wait a beat before auto-listening: someone tapping Globe to get past Yap to
        // another keyboard is gone again before this fires.
        autoListenWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.viewModel.autoListenIfReady(isQwerty: self.isQwerty)
        }
        autoListenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + YapBridgeTiming.autoListenDelay, execute: work)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        autoListenWork?.cancel()
        autoListenWork = nil
        // A field that turned into a password's as the keyboard goes keeps none of the words.
        settleInkInField()
        finishLanding()
        // No finger, callout or repeat outlives the keyboard, and nothing typed is kept.
        surface?.cancelInteraction()
        // Nor does a dictation held on the bar's microphone: it ends as a lift would.
        viewModel.voiceHoldInterrupted()
        typing?.end()
        typing?.dropLexicons()
        lexiconRequest += 1
        lexiconsLoaded = false
        lexiconPlace = nil
        viewModel.keyboardDidDisappear()
        // Yap may turn it on before the keyboard is back.
        typing?.awaitPrivacyLock()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateHeight(animated: false)
    }

    /// The text, the cursor or the whole field is about to change. Words that may still change
    /// must not be left marked in a field that is no longer theirs. It comes before the change
    /// the keyboard makes itself too, so nothing is read when there are none.
    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        settleInkInField()
    }

    private func settleInkInField() {
        guard let typing, typing.isInkLive || typing.isInkUntidy else { return }
        let field = currentField()
        if field.sensitivity == .restricted { viewModel.enteredRestrictedField() }
        typing.hostWillChange(field: field)
    }

    /// What the field says of itself, wherever that is asked: a restricted one is cleared of what
    /// is Yap's before the typing engine starts on it.
    private func fieldIsNow(_ field: YapKeyboardFieldContext, documentID: String?? = nil) {
        if field.sensitivity == .restricted { viewModel.enteredRestrictedField() }
        typing?.hostDidChange(field: field, documentID: documentID)
        syncLexicons(documentID: documentID)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        let needsSwitch = needsInputModeSwitchKey
        if viewModel.needsInputModeSwitchKey != needsSwitch {
            viewModel.needsInputModeSwitchKey = needsSwitch
        }
        let documentID = YapSafeDocumentIdentifier.readString(from: textDocumentProxy)
        viewModel.documentChanged(documentID: .some(documentID))
        // A change made in Yap while its notification could not be delivered (the keyboard
        // was suspended) is picked up here. At most once a second: this runs for every key.
        viewModel.reloadKeyboardPreferences(minimumInterval: Self.preferencesReloadInterval)
        let field = currentField()
        fieldIsNow(field, documentID: .some(documentID))
        updateHeight(animated: false)
        viewModel.cadenceField(field)
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        let documentID = YapSafeDocumentIdentifier.readString(from: textDocumentProxy)
        viewModel.documentChanged(documentID: .some(documentID))
        fieldIsNow(currentField(), documentID: .some(documentID))
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Forget what was typed, let the spell checker go and drop what can be redrawn.
        surface?.cancelInteraction()
        settleInkInField()
        typing?.handleMemoryWarning()
        surface?.deck.purgeCaches()
        viewModel.releaseMemory()
    }

    /// Runs work on the App Group's files one after another, off the main thread, and has iOS
    /// let each finish: it ends a keyboard it suspends while that holds a lock there.
    nonisolated private static func keptRunning(on label: String) -> YapKeyboardDrawerModel.Worker {
        let queue = DispatchQueue(label: label, qos: .userInitiated)
        return { @Sendable job in
            queue.async {
                let done = DispatchSemaphore(value: 0)
                ProcessInfo.processInfo.performExpiringActivity(withReason: "Keyboard drawer") { expired in
                    // Called a second time when time runs out, with the job still going.
                    if !expired { job() }
                    done.signal()
                }
                done.wait()
            }
        }
    }

    /// The same, with iOS asked before the call returns, and not once the queue has got to the job.
    /// For what is saved as the keyboard goes.
    nonisolated private static func keptRunningFromTheCall(on label: String) -> YapFollowUpModel.Worker {
        let work = YapExpiringWork(label: label) { block in
            ProcessInfo.processInfo.performExpiringActivity(withReason: "Keyboard follow-ups", using: block)
        }
        return { job in work.run(job) }
    }

    // MARK: - Field And Lexicons

    /// What the timing of a send asks of the field. Not connected before the keyboard is about
    /// to appear: until then the view model has no field to ask, and takes it for a private one.
    private func connectSendTiming() {
        viewModel.currentFieldExtent = { [weak self] in self?.fieldExtent() }
        viewModel.isSensitiveField = { [weak self] in self?.isInSensitiveField() ?? true }
        viewModel.fieldSensitivity = { [weak self] in self?.currentField().sensitivity ?? .unknown }
    }

    private func fieldExtent() -> KeyboardExtensionViewModel.FieldExtent {
        let proxy = textDocumentProxy
        // One read for nearly every key: the rest matter only when nothing is before the cursor.
        if let before = proxy.documentContextBeforeInput, !before.isEmpty {
            return .init(before: before.count, after: 0, isAllSelected: false)
        }
        let after = proxy.documentContextAfterInput?.count ?? 0
        let selected = proxy.selectedText?.count ?? 0
        // Some apps show only the line the cursor is on. There is still text then.
        let unseen = after == 0 && selected == 0 && proxy.hasText ? 1 : 0
        return .init(before: selected + unseen, after: after, isAllSelected: selected > 0 && after == 0)
    }

    private func isInSensitiveField() -> Bool {
        let field = currentField()
        return YapDictationSendSessionTracker.isSensitive(
            field.hasTraits ? field.traits : nil,
            contentType: textDocumentProxy.textContentType.flatMap { $0 }?.rawValue
        )
    }

    /// What the focused field asks of the keyboard, read fresh from the proxy.
    private func currentField() -> YapKeyboardFieldContext {
        var field = YapKeyboardFieldContext(
            inputTraits: textDocumentProxy,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        if let outdatedAppearance {
            if textDocumentProxy.keyboardAppearance == outdatedAppearance {
                field.appearance = .default
            } else {
                self.outdatedAppearance = nil
            }
        }
        return field
    }

    /// What of the field tells it from another one of the same document.
    private func fieldFingerprint() -> YapTextTraitsFingerprint {
        let proxy = textDocumentProxy
        return YapTextTraitsFingerprint(
            keyboardType: (proxy.keyboardType ?? .default).rawValue,
            returnKeyType: (proxy.returnKeyType ?? .default).rawValue,
            autocapitalizationType: (proxy.autocapitalizationType ?? .sentences).rawValue,
            sensitivity: viewModel.fieldSensitivity?() ?? .unknown,
            contentType: proxy.textContentType.flatMap { $0 }?.rawValue
        )
    }

    /// Privacy Lock as it was last read, and on for as long as it was not since the keyboard came
    /// up, whatever `settings` says of it until then.
    private func syncPrivacyLock() {
        guard let typing else { return }
        if viewModel.knowsPrivacyLock {
            typing.isPrivacyLocked = viewModel.settings.privacyLockEnabled
            if viewModel.isVisible { viewModel.cadenceField(typing.field) }
        } else {
            typing.awaitPrivacyLock()
        }
        syncLexicons()
    }

    /// Has the typing engine hold the names and corrections where it may, and nowhere else.
    ///
    /// Every other field, and every change of what a field says of itself, is a new place: an
    /// answer that was asked for in the last one is dropped when it comes, and asked for again.
    /// A keyboard that comes back has none until it has read that Privacy Lock is off.
    private func syncLexicons(documentID: String?? = nil) {
        guard viewModel.isVisible, let typing else { return }
        let place = LexiconPlace(
            document: documentID ?? viewModel.currentDocumentID?(), traits: typing.field.traits, contentType: typing.field.contentType,
            sensitivity: typing.field.sensitivity,
            isPrivacyLocked: typing.isPrivacyLocked || !viewModel.knowsPrivacyLock
        )
        if place != lexiconPlace {
            lexiconPlace = place
            lexiconRequest += 1
            if lexiconsAwaited > 0 { lexiconsLoaded = false }
        }
        guard mayLoadLexicons else {
            lexiconsLoaded = false
            return typing.dropLexicons()
        }
        loadLexicons()
    }

    private var mayLoadLexicons: Bool {
        guard let typing else { return false }
        return viewModel.knowsPrivacyLock && typing.field.sensitivity == .ordinary && typing.mayHoldLexicons
    }

    /// Contact names and text replacements from the system, and the corrections Yap has
    /// learned. Both are held in memory by the typing engine and nowhere else: they are
    /// never written out or logged from here.
    ///
    /// Only for the letter keys. The voice-only keyboard corrects nothing, and the
    /// system's lexicon and spell checker are memory it would hold for no reason.
    private func loadLexicons() {
        guard typing?.isDeckActive == true, !lexiconsLoaded else { return }
        guard mayLoadLexicons else { return }
        lexiconsLoaded = true
        lexiconRequest += 1
        let request = lexiconRequest
        lexiconsAwaited = 1
        requestSupplementaryLexicon { [weak self] lexicon in
            let entries = YapSupplementaryLexiconEntry.entries(from: lexicon)
            DispatchQueue.main.async {
                guard let self, self.lexiconRequest == request else { return }
                self.lexiconsAwaited -= 1
                self.typing?.updateSupplementaryLexicon(entries)
            }
        }
        // The shared container can only be read with Full Access.
        guard viewModel.hasFullAccess else { return }
        lexiconsAwaited += 1
        let store = self.store
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let learned = store.loadLearnedCorrections()
            DispatchQueue.main.async {
                guard let self, self.lexiconRequest == request else { return }
                self.lexiconsAwaited -= 1
                self.typing?.updateLearnedCorrections(learned)
            }
        }
    }

    // MARK: - Height

    private var isCompactHeight: Bool {
        traitCollection.verticalSizeClass == .compact
    }

    /// From the input view's own width, never the screen's: in a split or a floating
    /// keyboard they differ.
    private var currentHeight: CGFloat {
        YapKeyboardMetrics.height(
            isQwerty: isQwerty,
            drawerOpen: drawerOpen,
            compact: isCompactHeight,
            width: rootInputView?.bounds.width ?? 0,
            keyboardType: typing?.field.keyboardType ?? .default,
            options: typing?.studio.layoutOptions ?? .default,
            isReed: typing?.reed.isShown ?? false
        )
    }

    /// Runs inside `viewWillLayoutSubviews`, so nothing here publishes to SwiftUI: a
    /// `@Published` change made during a layout pass has SwiftUI invalidate the bar while
    /// UIKit is still laying it out, and that re-entrancy is fatal in an extension.
    private func updateHeight(animated: Bool) {
        publishCompact(isCompactHeight)
        let target = currentHeight
        guard let heightConstraint, heightConstraint.constant != target else { return }
        // A host that gives less than this gets the bar alone: the deck collapses itself
        // below 100 pt, and the constraint yields rather than fight the host's own.
        heightConstraint.constant = target
        guard animated, let rootInputView, rootInputView.window != nil else { return }
        UIView.animate(withDuration: 0.2) {
            rootInputView.superview?.layoutIfNeeded()
        }
    }

    /// Tells the bar whether this is landscape on iPhone: on the next turn of the run
    /// loop, and only when it has changed.
    private func publishCompact(_ compact: Bool) {
        guard viewModel.isCompact != compact || pendingCompact != nil else { return }
        let alreadyScheduled = pendingCompact != nil
        pendingCompact = compact
        guard !alreadyScheduled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let compact = self.pendingCompact else { return }
            self.pendingCompact = nil
            if self.viewModel.isCompact != compact {
                self.viewModel.isCompact = compact
            }
        }
    }

    // MARK: - Text

    /// A dictation goes in as the Studio has it land: whole, or a word at a time with a tick for
    /// each. It is one insertion either way, and Undo takes all of it back.
    private func land(_ text: String) {
        finishLanding()
        if viewModel.landsInk, let typing, typing.isInkLive {
            // It is there already, but for the last words and the commas.
            viewModel.willInsertForSend(text, returnKeyType: currentReturnKeyType)
            typing.landInk(text)
            viewModel.recordInsertion(text)
            typing.noteDictation(text)
            typing.feedback.say(.committed)
            return
        }
        let style = typing?.settings.customization.fusion.landing ?? .allAtOnce
        let steps = style.steps(for: text, reducesMotion: UIAccessibility.isReduceMotionEnabled)
        guard steps.count > 1 else {
            insertTextTracked(text)
            typing?.noteDictation(text)
            typing?.feedback.say(.committed)
            return
        }
        typing?.leaveInk()
        viewModel.willInsertForSend(text, returnKeyType: currentReturnKeyType)
        let task = Task { @MainActor [weak self] in
            var last: TimeInterval = 0
            for step in steps {
                if step.delay > last { try? await Task.sleep(for: .seconds(step.delay - last)) }
                last = step.delay
                guard !Task.isCancelled, let self, self.landing != nil else { return }
                guard self.mayGoOnLanding else { return self.stopLanding() }
                self.insertDirectly(step.text)
                self.typing?.feedback.selectionChanged(now: YapKeyboardTypingSession.now())
                self.landing?.steps.removeFirst()
            }
            self?.landed(text)
        }
        landing = (text, viewModel.currentDocumentID?(), fieldFingerprint(), steps[...], task)
    }

    /// The rest goes in at once: the keyboard is leaving, or something else is to be typed.
    private func finishLanding() {
        guard let landing else { return }
        guard mayGoOnLanding else { return stopLanding() }
        landing.task.cancel()
        let rest = landing.steps.map(\.text).joined()
        if !rest.isEmpty { insertDirectly(rest) }
        landed(landing.text)
    }

    /// The words still belong where the cursor is: the same field, and still an ordinary one.
    private var mayGoOnLanding: Bool {
        guard let landing, landing.document == viewModel.currentDocumentID?() else { return false }
        let here = fieldFingerprint()
        return here == landing.traits && here.sensitivity == .ordinary
    }

    /// The cursor went elsewhere in the middle of it. The rest is not typed into another field.
    private func stopLanding() {
        landing?.task.cancel()
        landing = nil
        viewModel.flash("Stopped: another field")
    }

    private func landed(_ text: String) {
        landing = nil
        viewModel.recordInsertion(text)
        typing?.noteExternalEdit()
        typing?.noteDictation(text)
    }

    /// Text that did not come from a key: a dictation, a snippet, Catch-Up, the voice
    /// deck's own Space and Return.
    private func insertTextTracked(_ text: String, isUsersOwn: Bool = true) {
        typing?.leaveInk()
        viewModel.willInsertForSend(text, returnKeyType: currentReturnKeyType)
        insertDirectly(text, isUsersOwn: isUsersOwn)
        viewModel.recordInsertion(text)
        typing?.noteExternalEdit()
    }

    /// Into the field, and not by way of the typing engine: what follows a message that is sent is
    /// learned from these words too, so it is told of them here. First, for an app may answer at once.
    private func insertDirectly(_ text: String, isUsersOwn: Bool = true) {
        typing?.followUps.inserted(text, isUsersOwn: isUsersOwn)
        textDocumentProxy.insertText(text)
    }

    private func deleteDirectly() {
        typing?.followUps.deleted()
        textDocumentProxy.deleteBackward()
    }

    /// What Return does in this field, as the key on the letter deck says.
    private var currentReturnKeyType: YapReturnKeyType {
        let field = currentField()
        return field.returnKeyType.resolved(for: field.keyboardType)
    }

    /// `,` `.` or `?` from the voice-only keyboard: against the word before it, with the
    /// space a dictation left behind it moved to the far side.
    private func insertPunctuation(_ mark: String) {
        viewModel.userTyped()
        typing?.leaveInk()
        let edit = YapQuickPunctuation.edit(
            for: mark, contextBefore: textDocumentProxy.documentContextBeforeInput
        )
        for _ in 0..<edit.deleteCount {
            deleteDirectly()
        }
        insertTextTracked(edit.insert)
    }

    /// A key on the letter deck typed `text`, by way of the typing engine.
    fileprivate func typeFromKeys(_ text: String) {
        finishLanding()
        viewModel.willInsertForSend(text, returnKeyType: currentReturnKeyType)
        viewModel.timeTyping(text.count)
        textDocumentProxy.insertText(text)
        // Skip spawning a per-keystroke undo validation Task on the letter deck where
        // the dictation Undo button is hidden; undo validation still runs on voice/dictation inserts.
        viewModel.recordInsertion(text, checkUndo: !isQwerty)
    }

    /// Provisional words, by way of the typing engine: nothing the user typed, and no send.
    fileprivate func markFromKeys(_ text: String, selectedRange: NSRange) {
        finishLanding()
        textDocumentProxy.setMarkedText(text, selectedRange: selectedRange)
        viewModel.ownEditHappened()
    }

    fileprivate func unmarkFromKeys() {
        textDocumentProxy.unmarkText()
        viewModel.ownEditHappened()
    }

    /// The typing engine deleted one character: Delete, or part of a correction.
    fileprivate func deleteFromKeys() {
        finishLanding()
        viewModel.deletedForSend()
        viewModel.timeDeletion()
        textDocumentProxy.deleteBackward()
        viewModel.ownEditHappened()
    }

    private func deleteWordBackward() {
        typing?.leaveInk()
        viewModel.deletedForSend()
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            deleteDirectly()
            return
        }
        var count = 0
        var chars = Array(before)
        while let last = chars.last, last.isWhitespace {
            chars.removeLast()
            count += 1
        }
        while let last = chars.last, !last.isWhitespace {
            chars.removeLast()
            count += 1
        }
        for _ in 0..<max(1, count) {
            deleteDirectly()
        }
        viewModel.userTyped()
        viewModel.ownEditHappened()
        typing?.noteExternalEdit()
    }

    /// Takes the keyboard's last insertion back out, and only that. The exact text is
    /// checked against what is in front of the cursor first: if the cursor moved, the text
    /// was edited or this is a different field, nothing is deleted.
    ///
    /// - Returns: whether it is out.
    @discardableResult
    private func performUndo() -> Bool {
        // What is still landing a word at a time is all there first, or there is nothing to take back.
        finishLanding()
        typing?.leaveInk()
        guard let count = viewModel.popUndo() else {
            viewModel.flash("Nothing to undo here")
            return false
        }
        // What is sent after this is no longer what was dictated.
        viewModel.stopTimingSend()
        for _ in 0..<count {
            deleteDirectly()
        }
        viewModel.ownEditHappened()
        typing?.noteExternalEdit()
        return true
    }

    // MARK: - Opening The Host App

    /// Opens a URL from inside the keyboard extension.
    ///
    /// `UIApplication.shared` is unavailable to extensions, so the application object is found
    /// by walking the responder chain. The one-argument `openURL:` that used to be called this
    /// way is a no-op since iOS 18, which is why the keyboard used to sit on "Connecting…"
    /// forever. `openURL:options:completionHandler:` is the selector that still works.
    private func open(_ url: URL, completion: @escaping (Bool) -> Void) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication, application.responds(to: selector) {
                typealias OpenFunction = @convention(c) (
                    AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?
                ) -> Void
                guard let implementation = application.method(for: selector) else { break }
                let function = unsafeBitCast(implementation, to: OpenFunction.self)
                let handler: @convention(block) (Bool) -> Void = { success in
                    DispatchQueue.main.async { completion(success) }
                }
                function(application, selector, url as NSURL, NSDictionary(), handler)
                return
            }
            responder = current.next
        }

        guard let extensionContext else {
            completion(false)
            return
        }
        extensionContext.open(url) { success in
            DispatchQueue.main.async { completion(success) }
        }
    }
}

private struct KeyboardExtensionRootView: View {
    @ObservedObject var viewModel: KeyboardExtensionViewModel
    let typing: YapKeyboardTypingSession
    let actions: YapKeyboardActions

    var body: some View {
        YapKeyboardView(
            phase: viewModel.phase,
            liveText: viewModel.liveText,
            audioLevel: viewModel.audioLevel,
            note: viewModel.note,
            showsResultActions: viewModel.showsResultActions && viewModel.lastResult != nil,
            hasPendingResult: viewModel.pendingText != nil,
            needsInputModeSwitchKey: viewModel.needsInputModeSwitchKey,
            canUndo: viewModel.canUndo,
            offersUndoFirst: viewModel.offersUndoFirst,
            snippets: viewModel.settings.activeSnippets,
            turns: viewModel.turns,
            privacyLockEnabled: viewModel.settings.privacyLockEnabled,
            defaultCatchUpWindow: viewModel.settings.defaultCatchUpWindow,
            dictation: .init(
                destination: viewModel.destination, takesSoFar: viewModel.takesSoFar,
                canUndoCancel: viewModel.cancelledTake != nil, draftBar: viewModel.draftBar
            ),
            paintsBackdrop: false,
            isCompact: viewModel.isCompact,
            visualMoments: viewModel.visualMoments,
            typing: typing,
            actions: actions
        )
    }
}
