import Combine
import Foundation

/// What to say next, right after a message was sent: up to three chips over the keys, until the
/// next letter, another field, or `lifetime`.
///
/// It is told what the keyboard puts in the field and what the app shows of it, and works out from
/// that when a message went (`YapMessageSendDetector`), which one follows which
/// (`YapFollowUpStore`), and what a tap on the bar was meant for (`YapSuggestionStabilityGate`).
///
/// Nothing is watched, learned or offered unless `isOpen`, nor under Privacy Lock, which counts as
/// on until it is said to be off. The keyboard never sees what the other person answers, so what it
/// offers is soon out of date.
@MainActor
public final class YapFollowUpModel: ObservableObject {
    /// Runs what touches the disk, one after another and off the main thread. In an extension it has
    /// to have iOS let each finish, and to have asked for that by the time it returns: `end` is the
    /// last that is heard of a keyboard before it may be suspended. Nothing here asks once more.
    public typealias Worker = (@escaping @Sendable () -> Void) -> Void

    public nonisolated static let lifetime: TimeInterval = 90
    /// Two messages further apart than this have nothing to do with each other.
    public nonisolated static let pairInterval: TimeInterval = 300
    /// How long after a finger is gone its tap may still be told of.
    nonisolated static let tapDelay: TimeInterval = 0.25
    private nonisolated static let recentLimit = 6
    private nonisolated static let reloadInterval: TimeInterval = 30

    /// Likeliest first.
    @Published public private(set) var chips: [YapFollowUp] = []

    /// Looks at the field again, and calls `looked` with what it shows.
    public var lookAgain: (() -> Void)?
    /// A chip as it would go in here: its capital, and its apostrophe.
    public var shape: ((YapFollowUp) -> String)?
    /// There are chips now, and the bar is to make room.
    public var onOffer: (() -> Void)?

    /// Return says "Send" in this field, and puts no line in it.
    public var returnSends = false
    /// Chips have a place on the bar. Without one, in Reed, messages are still learned from.
    public var showsChips = true {
        didSet { if !showsChips, oldValue { clear() } }
    }
    /// The setting is on and the field is one that messages are written in: `mayFollow`.
    public var isOpen = false {
        didSet { if !isOpen, oldValue { forget() } }
    }
    public var isLearningEnabled: Bool {
        get { store.isLearningEnabled }
        set {
            guard store.isLearningEnabled != newValue else { return }
            store.isLearningEnabled = newValue
            clear()
            thread = nil
        }
    }

    /// What was sent last here, for the next one to be paired with.
    private struct Thread {
        var documentID: String
        var message: YapFollowUpMessage?
        var sentAt: TimeInterval
        var recent: [UInt64]
    }

    /// What was in a slot of the bar.
    private enum Slot: Equatable, Sendable {
        /// Words, or anything else that is no chip.
        case other
        case chip(YapFollowUp)
    }

    private let store: YapFollowUpStore
    private let work: Worker
    private let clock: () -> TimeInterval
    private var detector = YapMessageSendDetector()
    private var isPrivacyLocked = true
    /// What is saved did not say that the lock is off when it was last updated, whatever was told.
    private var isLockedInStore = false
    private var thread: Thread?
    /// The chip that was tapped, while Backspace would take it back out, and what it followed.
    private var picked: (next: YapFollowUpMessage, first: YapFollowUpMessage)?
    /// Goes up with everything that makes chips still being worked out wrong.
    private var generation = 0
    private var gate = YapSuggestionStabilityGate<Slot>()
    private var expiresAt: TimeInterval = 0
    private var expiry: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var pressedAt: TimeInterval?
    private var liftedAt: TimeInterval?
    private var isPressed = false
    private var loadedAt = -TimeInterval.infinity

    /// - Parameter clock: the one `UITouch.timestamp` is on.
    public init(
        store: YapFollowUpStore, worker: Worker? = nil,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.store = store
        self.clock = clock
        let queue = DispatchQueue(label: "app.yap.keyboard.followups", qos: .userInitiated)
        work = worker ?? { queue.async(execute: $0) }
    }

    deinit {
        expiry?.cancel()
        recheck?.cancel()
    }

    /// Whether messages are written in a field like this one. Not in one for a password, a code, an
    /// address or a search, in a form, in a terminal, or in one that did not say all that would tell.
    public nonisolated static func mayFollow(
        traits: YapTextFieldTraits, returnKeyType: YapReturnKeyType, contentType: String?, saysAll: Bool
    ) -> Bool {
        guard saysAll, contentType?.isEmpty != false, traits.policy.allowsPredictions, traits.policy.allowsLearning,
              !traits.policy.isRestricted, traits.autocorrectionEnabled || traits.spellCheckingEnabled else { return false }
        switch traits.keyboardKind {
        case .default, .asciiCapable, .twitter: return returnKeyType == .default || returnKeyType == .send
        default: return false
        }
    }

    // MARK: - Privacy

    private var isWatching: Bool { isOpen && !isPrivacyLocked && !isLockedInStore }

    /// - Parameter isKnown: `false` while nobody has read yet whether it is on. Nothing is watched or
    ///   offered then either, but what is still being saved is not lost for it.
    public func setPrivacyLocked(_ isLocked: Bool, isKnown: Bool = true) {
        if isKnown { store.isPrivacyLocked = isLocked }
        let changes = isPrivacyLocked != isLocked
        isPrivacyLocked = isLocked
        // Said anew. What is saved is still asked before anything is learned or offered.
        isLockedInStore = false
        if isLocked { forget() } else if changes, isKnown { load() }
    }

    /// Lets go of the message being written, the last one sent, and the chips.
    public func forget() {
        clear()
        pendingPick = nil
        detector.forget()
        thread = nil
        recheck?.cancel()
        recheck = nil
        gate.reset()
    }

    /// "Reset Keyboard Dictionary".
    public func forgetLearned() {
        forget()
        store.forgetForReset()
        work { [store] in store.resetAllLearnedData() }
    }

    /// The keyboard goes away: nothing is held, and what was learned is saved.
    public func end() {
        forget()
        work { [store] in _ = try? store.flush() }
    }

    /// Yap saved something. The lock may be on in one saved copy only, or be unreadable, and then
    /// nobody calls `setPrivacyLocked`: what is on the bar goes all the same, and nothing is watched
    /// until what is saved says that it is off.
    public func storeWasUpdated() {
        let wasLocked = isLockedInStore
        isLockedInStore = !store.confirmsUnlocked()
        if isLockedInStore { forget() } else if wasLocked { load() }
    }

    /// The keyboard is up.
    public func load() {
        guard isWatching, clock() - loadedAt >= Self.reloadInterval || store.learnedCount == 0 else { return }
        loadedAt = clock()
        work { [store] in store.refresh() }
    }

    // MARK: - What the keyboard does. Call each before the app is told.

    /// - Parameter isUsersOwn: typed or said by the user, and not pasted.
    public func inserted(_ text: String, isUsersOwn: Bool = true) {
        guard isWatching, !text.isEmpty else { return }
        let now = clock()
        clear()
        if returnSends, text.last?.isNewline == true {
            detector.inserted(String(text.dropLast()), isUsersOwn: isUsersOwn, at: now)
            detector.sendKeyPressed(at: now)
        } else {
            detector.inserted(text, isUsersOwn: isUsersOwn, at: now)
        }
        scheduleRecheck()
    }

    public func deleted() {
        guard isWatching else { return }
        clear(keepsPicked: true)
        detector.deleted(at: clock())
    }

    public func cursorMoved() {
        guard isWatching else { return }
        clear()
        detector.cursorMoved(at: clock())
    }

    /// Words that may still change: a dictation as it is heard.
    public func marked(_ text: String) {
        guard isWatching else { return }
        clear()
        detector.marked(text, at: clock())
    }

    public func unmarked() {
        guard isWatching else { return }
        detector.unmarked(at: clock())
        scheduleRecheck()
    }

    /// Backspace took the chip that was just tapped back out.
    public func pickWasUndone() {
        guard let picked else { return }
        self.picked = nil
        work { [store] in store.reject(picked.next, after: picked.first) }
    }

    // MARK: - What the app shows

    public func looked(_ look: YapHostLook) {
        guard isWatching else { return }
        let now = clock()
        if let thread, thread.documentID != look.documentID {
            clear()
            self.thread = nil
        }
        // Something is in the field that did not come from here.
        if !look.isBlank, !chips.isEmpty { clear() }
        let wasWriting = detector.phase != .idle
        if let message = detector.looked(look, at: now) {
            sent(message)
        } else if wasWriting, detector.phase == .idle {
            // It is gone, and may have been sent or not. The next one is not known to follow the last.
            thread = nil
        }
        scheduleRecheck()
    }

    private func scheduleRecheck() {
        guard recheck == nil, let time = detector.recheckAt else { return }
        let wait = time - clock()
        // Looked at since, and there was nothing to be made of it.
        guard wait > 0 else { return }
        recheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait + 0.005))
            guard !Task.isCancelled, let self else { return }
            self.recheck = nil
            if self.detector.recheckAt != nil { self.lookAgain?() }
        }
    }

    private func sent(_ sent: YapSentMessage) {
        let message = sent.text.flatMap(YapFollowUpMessage.init)
        let before = thread.flatMap { sent.sentAt - $0.sentAt <= Self.pairInterval ? $0 : nil }
        let recent = Array(((before?.recent ?? []) + [message?.id].compactMap { $0 }).suffix(Self.recentLimit))
        thread = Thread(documentID: sent.documentID, message: message, sentAt: sent.sentAt, recent: recent)
        clear()
        guard let message else { return }
        let asked = generation, offers = showsChips && !sent.isWritingOn
        let expires = sent.sentAt + Self.lifetime
        work { [store, weak self] in
            store.refreshIfNeeded()
            if let first = before?.message { store.record(message, after: first) }
            guard offers else { return }
            let found = store.followUps(to: message, recent: Set(recent))
            guard !found.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.offer(found, generation: asked, until: expires) }
            }
        }
    }

    // MARK: - The chips

    private func offer(_ found: [YapFollowUp], generation asked: Int, until end: TimeInterval) {
        let now = clock()
        // The user typed on, went elsewhere or locked it while this was worked out.
        guard generation == asked, isWatching, showsChips, now < end else { return }
        let shown = found.map { chip in
            var chip = chip
            if let shape { chip.text = shape(chip) }
            return chip
        }
        // A thumb on its way to what the bar had until now does not mean what it has from here on.
        gate.record(Array(repeating: .other, count: YapFollowUpEngine.limit), at: now)
        gate.record(shown.map { .chip($0) }, at: now)
        expiresAt = end
        chips = shown
        onOffer?()
        expire(in: end - now)
    }

    private func expire(in wait: TimeInterval) {
        expiry?.cancel()
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(wait, 0) + 0.005))
            guard !Task.isCancelled else { return }
            self?.dropIfExpired()
        }
    }

    /// Takes chips off that are out of date, but none from under a finger.
    func dropIfExpired() {
        guard !chips.isEmpty else { return }
        let now = clock()
        guard now >= expiresAt else { return expire(in: expiresAt - now) }
        guard !isPressed else { return expire(in: 0.5) }
        clear()
    }

    /// A finger came down on a chip, or was lifted or taken away again.
    public func pressed(_ isDown: Bool) {
        isPressed = isDown
        // Kept for `tapDelay` once it is lifted: the tap itself may be told of after that.
        if isDown { pressedAt = clock() }
        liftedAt = isDown ? nil : clock()
    }

    /// The chip that was tapped, once. `nil` where the bar changed under the thumb, the chips are out
    /// of date, or Privacy Lock went on without a word.
    ///
    /// - Parameter touchDownAt: when the finger came down. Without it, when `pressed` was told.
    public func take(slot: Int, touchDownAt: TimeInterval? = nil) -> YapFollowUp? {
        let now = clock()
        // One finger, one tap. A finger that slid off the chip a while ago has nothing to do with this
        // one, which may be VoiceOver's and have had none.
        let isPressOver = liftedAt.map { now - $0 > Self.tapDelay } ?? false
        let touchDown = touchDownAt ?? (isPressOver ? nil : pressedAt) ?? now
        pressedAt = nil
        guard isWatching, !chips.isEmpty, touchDown < expiresAt,
              case .chip(let chip)? = gate.resolveTap(slot: slot, touchDownTimestamp: touchDown)?.suggestion, chips.contains(chip)
        else { return nil }
        // Asked of what is saved, right before anything goes in.
        guard store.confirmsUnlocked() else {
            forget()
            return nil
        }
        let first = thread?.message
        clear()
        if let first, let next = YapFollowUpMessage(chip.text) { pendingPick = (next, first) }
        return chip
    }

    /// Set by `take`, and `picked` from the moment it is in the field.
    private var pendingPick: (next: YapFollowUpMessage, first: YapFollowUpMessage)?

    /// The chip that `take` gave is in the field.
    public func pickWentIn() {
        picked = pendingPick
        pendingPick = nil
    }

    private func clear(keepsPicked: Bool = false) {
        generation &+= 1
        if !keepsPicked { picked = nil }
        guard !chips.isEmpty else { return }
        expiry?.cancel()
        expiry = nil
        pressedAt = nil
        liftedAt = nil
        isPressed = false
        chips = []
        gate.reset()
    }
}
