import Combine
import UIKit
import YapCore

/// Lane B, Eyes-Free: Pocket Drafts, Blind Burst and the Reply Pad.
///
/// What it writes goes in at once (`.atOnce`) and never waits on the strip: what waits there is
/// delivered as a dictation is, which copies it where the user has that on, and keeps it for Insert
/// Again. A draft or a reply is in the field, and nowhere else.
///
/// Of the Pocket it holds labels. A draft is read for the tap that puts it in, and what was copied for
/// as long as the Reply Pad is up.
@MainActor
final class YapEyesFreeLane: YapSilentLane {
    private unowned let host: YapSilentTypingCoordinator
    /// Reads Burst's lattice. It has none of the user's stubs: Burst is for whole words.
    var decoder: any YapSentenceDecoding = YapShorthandDecoder()
    /// Read for a tap on Reply and for nothing else.
    var clipboard: any YapIncomingClipboard = YapSystemIncomingClipboard()

    let actions: Set<YapGestureAction> = [.pocket, .burst, .replyPad]
    let pocket = YapPocketPanelModel()
    let reply = YapReplyPadModel()

    /// Everything that touches the disk, in the order it was asked for.
    private let queue = DispatchQueue(label: "app.yap.keyboard.eyes-free", qos: .userInitiated)
    /// Goes up when what is on its way is no longer wanted.
    private var place = 0
    private var panelSink: AnyCancellable?
    private var replySink: AnyCancellable?

    init(host: YapSilentTypingCoordinator) {
        self.host = host
        pocketStore = host.store.map { YapPocketStore(store: $0) }
        burst = YapBurstRun(store: host.store)
        // However the pad closes, what was copied goes with it.
        panelSink = host.$panel.sink { [weak self] panel in
            if panel != .replyPad { self?.reply.reset() }
        }
        replySink = reply.$phase.combineLatest(reply.$grid, reply.$heard).sink { [weak self] phase, grid, heard in
            self?.composeReply(phase == .ready ? grid.cell : nil, heard: heard)
        }
    }

    private var session: YapKeyboardTypingSession? { host.session }
    private var textBefore: String { session?.coordinator.typingContext.text ?? "" }

    // MARK: - The Lane

    /// This field has not been looked at yet: whether there is a draft, or something copied.
    private var wantsLook = true

    var watchesText: Bool { wantsLook || !pocket.matcher.isEmpty || showsReplyChip || lastUsed != nil }
    /// After Privacy Lock ended Burst it is the next key only: that may be a Return, and whatever it
    /// is, two fingers held after it are no longer Burst's.
    var capturesKeys: Bool { burst.isOn || burst.holdsGesture }

    func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)? {
        if gate.isPrivacyLocked { catchUpWithDelete() }
        let guarding = burst.tokenGuard(for: gate)
        // Privacy Lock went on. `forget()` is only called where that closes something of the suite,
        // and by the spine's gate it does not close Burst.
        if gate.isPrivacyLocked || (!burst.isOn && host.mode == .burst) { dropBurst() }
        return guarding
    }

    func offers(_ action: YapGestureAction, gate: YapSilentGate) -> Bool {
        switch action {
        case .pocket:
            readPocketIfNeeded(gate)
            return !pocket.matcher.isEmpty
        // What is on the clipboard is not looked at to say so. The pad says when there is nothing.
        case .replyPad: return true
        default: return false
        }
    }

    func answer(to action: YapGestureAction, in context: YapSilentContext) -> YapSilentAnswer {
        switch action {
        case .pocket: return pocket.matcher.isEmpty ? .pass : .start
        // While it is on the gesture ends it, whatever the lock says. The lock may have done so just
        // now: the two fingers were still meant for it, and do not type what is under them.
        case .burst:
            return burst.isOn || burst.holdsGesture || (!context.gate.isPrivacyLocked && burst.mayBegin) ? .start : .pass
        case .replyPad: return .start
        default: return .pass
        }
    }

    func start(_ action: YapGestureAction, in context: YapSilentContext) {
        switch action {
        case .pocket: host.show(.pocket)
        case .burst: toggleBurst(gate: context.gate)
        case .replyPad: openReplyPad(gate: context.gate)
        default: break
        }
    }

    func textDidChange(in context: YapSilentContext) {
        if wantsLook {
            wantsLook = false
            readPocketIfNeeded(context.gate)
            lookForReply(context)
        }
        // Delete would no longer take the draft back out.
        if host.receipt == nil { lastUsed = nil }
        syncPocketChips(context.before)
        if showsReplyChip, !context.before.isEmpty { hideReplyChip() }
    }

    func editWasUndone(_ edit: YapSilentEdit) {
        cancelTicks()
        burst.dropSentence()
        // It was not used after all.
        guard edit.source == .pocket, let draft = lastUsed, let pocketStore else { return }
        lastUsed = nil
        let keep = keep
        onDisk { try? pocketStore.save(draft, keep: keep) }
        readPocket()
    }

    func reload() {
        wantsLook = true
        isPocketRead = false
    }

    func forget() {
        place += 1
        wantsLook = true
        isPocketRead = false
        lastUsed = nil
        shownDrafts = []
        showsReplyChip = false
        pocket.matcher = YapPocketMatcher()
        reply.reset()
        // Privacy Lock closing the Pocket gets here before `tokenGuard(for:)` hears of it.
        catchUpWithDelete()
        burst.leave(
            isSameField: burstField == session?.bridge.documentIdentifier, isPrivacyLocked: session?.isPrivacyLocked ?? true
        )
        dropBurst()
        // The coordinator forgets the fingers on Reed too, and tells of none of them again.
        touchesWereDropped()
    }

    func touchesWereDropped() {
        strip.reset()
        stripWork?.cancel()
        stripWork = nil
    }

    // MARK: - Pocket Drafts

    private let pocketStore: YapPocketStore?
    private var isPocketRead = false
    /// Only what the last read found counts: a draft may have gone, or come back, since the one before.
    private var pocketReads = 0
    /// The drafts that have a chip on the bar.
    private var shownDrafts: [YapPocketEntry] = []
    /// A draft that was kept until used, and was: only for as long as one Delete takes it back.
    private var lastUsed: YapPocketDraft?

    private var keep: YapPocketKeep { session?.settings.customization.silent.pocketKeep ?? .oneDay }

    /// iOS ends a keyboard that it suspends while it holds a lock in the App Group.
    private func onDisk(_ work: @escaping @Sendable () -> Void) {
        queue.async {
            let done = DispatchSemaphore(value: 0)
            ProcessInfo.processInfo.performExpiringActivity(withReason: "Reading and saving the Pocket") { expired in
                if !expired { work() }
                done.signal()
            }
            done.wait()
        }
    }

    private func readPocketIfNeeded(_ gate: YapSilentGate) {
        if !isPocketRead, gate.allows(YapSilentFeature.pocket) { readPocket() }
    }

    private func readPocket() {
        guard let pocketStore else { return }
        isPocketRead = true
        pocketReads += 1
        let asked = place, read = pocketReads, keep = keep
        // What is past its time goes off the disk too, and not only off the bar.
        onDisk { try? pocketStore.removeExpired(keep: keep) }
        onDisk { [weak self] in
            let entries = pocketStore.entries(keep: keep)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.place == asked, self.pocketReads == read,
                          self.host.gate.allows(YapSilentFeature.pocket) else { return }
                    let matcher = YapPocketMatcher(entries: entries)
                    guard self.pocket.matcher != matcher else { return }
                    self.pocket.matcher = matcher
                    if matcher.isEmpty, self.host.panel == .pocket { self.host.show(nil) }
                    self.host.syncOffers()
                    // That may have found the lock on.
                    if self.place == asked { self.syncPocketChips(self.textBefore) }
                }
            }
        }
    }

    private func syncPocketChips(_ before: String) {
        let found = pocket.matcher.isEmpty || burst.isOn
            ? [] : YapPocketMatcher.typedPrefix(before: before).map(pocket.matcher.matches(for:)) ?? []
        guard found != shownDrafts else { return }
        shownDrafts = found
        host.setChips(found.map { entry in
            .init(id: "pocket.\(entry.id.uuidString)", title: entry.label, symbol: "tray.and.arrow.up", action: .pocket) { [weak self] in
                self?.insertDraft(entry.id, replacesPrefix: true)
            }
        }, of: "pocket")
    }

    /// - Parameter replacesPrefix: the letters that found it go with it. One Delete brings them back.
    func insertDraft(_ id: UUID, replacesPrefix: Bool = false) {
        guard let pocketStore else { return }
        let asked = place, keep = keep, before = textBefore
        onDisk { [weak self] in
            let draft = pocketStore.draft(id: id, keep: keep)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Another field, the lock, or typed on: not where it was tapped for.
                    guard let self, self.place == asked, self.textBefore == before else { return }
                    guard let draft else {
                        self.session?.feedback.refused()
                        return self.readPocket()
                    }
                    let prefix = replacesPrefix ? YapPocketMatcher.typedPrefix(before: before) ?? "" : ""
                    let edit = YapSilentEdit(
                        source: .pocket, replacing: prefix, with: prefix.isEmpty ? self.spaced(draft.text, after: before) : draft.text
                    )
                    guard self.host.apply(edit) else { return }
                    self.session?.feedback.say(.committed)
                    self.host.show(nil)
                    // Trying it out in Yap does not use it up.
                    guard keep == .untilUsed, !self.host.isSandbox else { return }
                    self.lastUsed = draft
                    self.onDisk { try? pocketStore.remove(id: id) }
                    self.readPocket()
                }
            }
        }
    }

    /// With a space before it where it comes right behind a word.
    private func spaced(_ text: String, after before: String) -> String {
        before.last.map { $0.isLetter || $0.isNumber || ".,;:!?…".contains($0) } ?? false ? " " + text : text
    }

    // MARK: - The Reply Pad

    private var showsReplyChip = false
    /// What was answered last. It is on the clipboard still, and has no chip any more.
    private static var answeredCopy: Int?

    /// Offers a reply in a field nothing is written in yet, when there is text on the clipboard.
    /// Only that there is some is asked: iOS tells nobody of it, and it is not read.
    private func lookForReply(_ context: YapSilentContext) {
        guard context.gate.allows(YapSilentFeature.replyPad), context.before.isEmpty, context.startsAtFieldStart,
              !context.hasSelection, !showsReplyChip else { return }
        let asked = place, answered = Self.answeredCopy
        queue.async { [weak self] in
            guard UIPasteboard.general.hasStrings, UIPasteboard.general.changeCount != answered else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.place == asked, self.textBefore.isEmpty, !self.burst.isOn else { return }
                    self.showsReplyChip = true
                    self.host.setChips([
                        .init(id: "reply.copied", title: "Reply", symbol: "arrowshape.turn.up.left", action: .replyPad) { [weak self] in
                            self?.host.perform(.replyPad)
                        }
                    ], of: "reply")
                }
            }
        }
    }

    private func hideReplyChip() {
        showsReplyChip = false
        host.setChips([], of: "reply")
    }

    /// The user asked for it: only now is what was copied read.
    private func openReplyPad(gate: YapSilentGate) {
        reply.begin()
        host.show(.replyPad)
        guard host.panel == .replyPad else { return reply.reset() }
        let asked = place, round = reply.round, copy = clipboard.changeCount
        clipboard.read { [weak self] text in
            // iOS may have asked the user first, and that takes as long as it takes.
            guard let self, self.place == asked, self.reply.round == round, self.host.panel == .replyPad else { return }
            // The lock went on meanwhile, and the keyboard may not have heard of it.
            guard self.host.gate.allows(YapSilentFeature.replyPad) else { return self.closeReplyPad() }
            guard let text, YapClipboardSafety.skipReason(text: text) == nil else {
                return self.reply.receivedNothing(isPrivate: text?.isEmpty == false)
            }
            self.reply.received(text, copy: copy)
            self.readWhatAmbientHeard(about: text, round: round)
        }
    }

    /// The pad may no longer be there. Nothing of what was copied stays, and the letters are back.
    private func closeReplyPad() {
        reply.reset()
        host.show(nil)
    }

    private func readWhatAmbientHeard(about message: String, round: Int) {
        guard let store = host.store, host.gate.allows(YapSilentFeature.replyAmbient) else { return }
        let asked = place
        onDisk { [weak self] in
            let line = YapStanceAmbient.lines(from: store, about: message).first
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.place == asked, self.reply.round == round,
                          self.host.gate.allows(YapSilentFeature.replyAmbient) else { return }
                    self.reply.heard = line
                }
            }
        }
    }

    /// How long the finger has to stay in a place before a reply is written for it.
    static let replyRest: TimeInterval = 0.35
    private var composing: Task<Void, Never>?

    /// Has the reply for `cell` written by the model, where there is one. Until it is there, and where
    /// there is none or its answer will not do, the pad has its own (`YapStanceReplies`).
    private func composeReply(_ cell: YapStanceCell?, heard: String?) {
        composing?.cancel()
        composing = nil
        guard let cell else { return }
        let asked = place, round = reply.round
        let request = YapSilentComposeRequest.reply(to: reply.source, stance: cell.stance)
        composing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.replyRest))
            guard !Task.isCancelled, let self else { return }
            let result = await self.compose(request, heard: heard.map { [$0] } ?? [])
            guard !Task.isCancelled, self.place == asked, self.reply.round == round else { return }
            guard result.rejection != .privacyLocked else {
                // The keyboard may not have heard of it: what was copied goes now.
                return self.closeReplyPad()
            }
            if !result.text.isEmpty { self.reply.wrote(result.text, for: cell) }
        }
    }

    /// Under Privacy Lock there is no text, and no model is asked.
    private func compose(_ request: YapSilentComposeRequest, heard: [String]) async -> YapDraftResult {
        if let composer = host.composer { return await composer(request, heard) }
        let store = host.store
        let composer = YapSilentComposer(model: NoModel(), prompts: YapStancePromptBuilder(heard: heard)) {
            store?.isPrivacyLockConfirmedOff() != true
        }
        return await composer.compose(request)
    }

    /// The keyboard carries none.
    private struct NoModel: YapOnDeviceTextModel {
        var isAvailable: Bool { false }
        func respond(to prompt: YapOnDevicePrompt) async throws -> String { throw CancellationError() }
    }

    func insertReply() {
        guard let text = reply.text, let copy = reply.copy else {
            session?.feedback.refused()
            return
        }
        guard host.apply(YapSilentEdit(source: .replyPad, with: spaced(text, after: textBefore))) else { return }
        Self.answeredCopy = copy
        session?.feedback.say(.committed)
        host.show(nil)
    }

    // MARK: - Blind Burst

    /// Set by the overlay, which is there while Burst is on.
    weak var overlay: YapBurstOverlayView?
    /// Runs only while Privacy Lock is known to be off, and asks that itself.
    private let burst: YapBurstRun
    /// Where it was begun.
    private var burstField: String?
    /// What its reader was made for. `nil` for a deck it can only go by the keys of.
    private var readerGeometry: YapReedGeometry?
    /// The deck itself took letters away since the last key.
    private var mayBeShorter = false
    private var idle: Task<Void, Never>?
    private var ticks: Task<Void, Never>?

    /// The deck has said that the gesture was made. On, or off again.
    private func toggleBurst(gate: YapSilentGate) {
        guard !burst.isOn else {
            writeSentence()
            return endBurst(tells: true)
        }
        guard !gate.isPrivacyLocked else {
            session?.feedback.refused()
            return
        }
        // Words Reed has not written yet go in first.
        if let reed = session?.reed, reed.isComposing { reed.choose(0) }
        burstField = session?.bridge.documentIdentifier
        if burst.begin(at: YapKeyboardTypingSession.now()) { host.latch(.burst) }
        guard burst.isOn, host.mode == .burst else {
            session?.feedback.refused()
            return endBurst()
        }
        syncPocketChips("")
        if showsReplyChip { hideReplyChip() }
        let epoch = YapGlideLexicon.cacheEpoch
        queue.async {
            _ = YapReedLexiconIndex.warmEnglish(ifNotPurgedSince: epoch)
            YapShorthandDecoder.warm()
        }
        waitForIdle()
        UIAccessibility.post(notification: .announcement, argument: "Blind Burst On")
    }

    private func endBurst(tells: Bool = false) {
        idle?.cancel()
        idle = nil
        if !tells { cancelTicks() }
        burst.forget()
        readerGeometry = nil
        mayBeShorter = false
        // It may have ended by itself already, and the mode may be another lane's.
        guard host.mode == .burst else { return }
        host.latch(nil)
        if tells { UIAccessibility.post(notification: .announcement, argument: "Blind Burst Off") }
    }

    /// It ends here and now, with the fingers that are down and what the bar shows of it.
    private func dropBurst() {
        endBurst()
        strip.forget()
        stripWork?.cancel()
        if host.receipt?.source == .burst { host.closeReceipt() }
    }

    private func waitForIdle() {
        idle?.cancel()
        idle = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let deadline = self?.burst.latch.deadline else { return }
                try? await Task.sleep(for: .seconds(max(deadline - YapKeyboardTypingSession.now(), 0.01)))
                guard !Task.isCancelled, let self else { return }
                guard self.burst.latch.isIdle(at: YapKeyboardTypingSession.now()) else { continue }
                self.writeSentence()
                // Privacy Lock ended it, and that was said.
                guard self.burst.isOn else { return }
                // The same thunk that began it: nobody is looking.
                self.session?.feedback.gestureRecognized()
                return self.endBurst(tells: true)
            }
        }
    }

    /// The keys go into the text as they are hit, and the sentence follows them there. Delete and
    /// Return stay the deck's: a held Delete goes on, and one takes a whole sentence back.
    func keyTyped(_ stroke: YapSilentKeystroke) -> Bool {
        guard let session else { return false }
        guard burst.isOn else {
            guard keepsAfterLock(stroke.key) else { return false }
            session.feedback.refused()
            return true
        }
        cancelTicks()
        burst.keyPressed(at: YapKeyboardTypingSession.now())
        catchUpWithDelete()
        switch stroke.key {
        case .text(let text):
            session.character(text, isShiftChord: false, now: stroke.time)
            burst.typed(text, at: stroke.point, before: textBefore)
            overlay?.landed(at: stroke.point)
        case .space:
            session.space(now: stroke.time)
            burst.typed(" ", at: nil, before: textBefore)
        case .delete:
            mayBeShorter = true
            return false
        case .return:
            // Where Return sends, the first one only writes: nothing goes out that nobody has seen
            // put right.
            let field = session.field
            let sends = YapReturnSlide.newline(returnKeyType: field.returnKeyType, keyboardType: field.keyboardType) != "\n"
            let wrote = writeSentence()
            // The lock ended it on this very press. This is the Return to keep, and not the next.
            return keepsAfterLock(.return) || (wrote && sends)
        }
        if burst.isFinished { writeSentence() }
        return true
    }

    /// Whether this is the Return right after Privacy Lock ended Burst, with something typed in it. No
    /// key after this one is, and no gesture is Burst's to end it.
    private func keepsAfterLock(_ key: YapSilentKeystroke.Key) -> Bool {
        guard burst.holdsGesture else { return false }
        let keeps = burst.keeps(key)
        // Letters may be swiped again.
        session?.silentLanesDidChange()
        return keeps
    }

    private func catchUpWithDelete() {
        guard mayBeShorter else { return }
        mayBeShorter = false
        burst.shortened(before: textBefore)
    }

    /// Puts what was meant in the place of what was hit, and says how many words of it may be wrong.
    /// Under Privacy Lock it does neither, and Burst is over.
    ///
    /// - Returns: whether to look at it before it is sent: something was changed, or it stays as it
    ///   was hit for the lock.
    @discardableResult
    private func writeSentence() -> Bool {
        guard let session else { return false }
        catchUpWithDelete()
        // By what is saved: `keyGate` always has the lock on, and the decoder reads nothing then.
        let outcome = burst.write(before: textBefore, gate: host.gate, decoder: decoder) {
            reader(for: session, $0)
        } apply: {
            host.apply($0)
        }
        switch outcome {
        case .nothing: return false
        case .asTyped(let doubts):
            told(doubts: doubts)
            return false
        case .wrote(let doubts):
            session.feedback.say(.committed)
            told(doubts: doubts)
            return true
        case .locked:
            // The same thunk that began it: nobody is looking.
            session.feedback.gestureRecognized()
            endBurst(tells: true)
            dropBurst()
            // The keyboard may not have heard of the lock. It does now, and not later, when what is
            // forgotten for it would be taken for another field.
            burst.keepingHeld { host.syncTokenGuard() }
            return true
        }
    }

    private func reader(for session: YapKeyboardTypingSession, _ current: YapBurstReader?) -> YapBurstReader {
        let geometry = session.isReed ? session.reed.layout?.geometry : overlay?.deckSnapshot.flatMap(YapReedGeometry.deck)
        if let current, readerGeometry == geometry { return current }
        let terms = session.coordinator.corrector.vocabularyTerms, model = session.recentWriting
        readerGeometry = geometry
        return geometry.map { YapBurstReader(geometry: $0, terms: terms, model: model) }
            ?? YapBurstReader(keys: session.coordinator.letterKeys, terms: terms, model: model)
    }

    /// One tick for each doubtful word, after the rise that says it is written.
    private func told(doubts: Int) {
        cancelTicks()
        overlay?.wrote(doubts: doubts)
        guard host.keyGate.allows(YapSilentFeature.burstTicks) else { return }
        let times = YapBurstTicks.times(doubts: doubts)
        guard !times.isEmpty else { return }
        ticks = Task { @MainActor [weak self] in
            var passed: TimeInterval = 0
            for time in times {
                try? await Task.sleep(for: .seconds(time - passed))
                guard !Task.isCancelled, let self else { return }
                passed = time
                self.session?.feedback.tap()
            }
        }
    }

    private func cancelTicks() {
        ticks?.cancel()
        ticks = nil
    }

    // MARK: Burst on Reed

    private var strip = YapBurstStripRecognizer()
    private var stripWork: DispatchWorkItem?

    func reedTouched(_ touch: YapSilentTouch) -> Bool {
        guard let session, let layout = session.reed.layout else { return false }
        // The bar over the strip is Reed's, and so are the numbers.
        if touch.phase == .began, !layout.stripTouchFrame.contains(touch.point) || session.reed.state?.layer != .letters {
            if !burst.isOn { _ = keepsAfterLock(.text("")) }
            return false
        }
        let step = strip.touched(touch, isLatched: burst.isOn) { self.holdIsBurst(session) }
        // Reed has no Return: what is typed on it is another key. Only as it lifts is it known that a
        // finger was not the first of the two that would have ended Burst.
        if touch.phase == .ended, !step.keeps, !burst.isOn { _ = keepsAfterLock(.text("")) }
        carryOut(step.effects, in: session)
        scheduleHold()
        return step.keeps
    }

    /// Two fingers held are Burst's here: it is on in Settings, the user has not mapped them, and
    /// Privacy Lock is off, or has only just ended it. The disk is asked for that last, and only for two that land together.
    private func holdIsBurst(_ session: YapKeyboardTypingSession) -> Bool {
        let customization = session.settings.customization
        return host.keyGate.allows(YapSilentFeature.burst)
            && YapGestureResolver.owner(of: .twoFingerHold, map: customization.gestures, silent: customization.silent) == .burst
            && (burst.isOn || burst.holdsGesture || (!session.isPrivacyLocked && burst.mayBegin))
    }

    private func carryOut(_ effects: [YapBurstStripRecognizer.Effect], in session: YapKeyboardTypingSession) {
        let reed = session.reed, feedback = session.feedback
        for effect in effects {
            switch effect {
            case .withdraw(let touch): pass(touch, to: reed)
            case .replay(let touches): touches.forEach { pass($0, to: reed) }
            case .held:
                let answer = host.answer(to: .burst)
                guard answer != .pass else { continue }
                feedback.gestureRecognized()
                host.carryOut(.burst, answer)
            case .tap(let point, let time):
                guard let letter = reed.layout?.geometry.nearestKeys(at: point, limit: 1).first else { continue }
                feedback.keyDown(.character, x: across(point))
                reed.view?.glow(at: point)
                _ = keyTyped(YapSilentKeystroke(key: .text(String(letter)), point: point, time: time))
            case .space(let time):
                feedback.keyDown(.space)
                _ = keyTyped(YapSilentKeystroke(key: .space, point: .zero, time: time))
            case .delete(let time):
                feedback.keyDown(.delete, x: 1)
                _ = keyTyped(YapSilentKeystroke(key: .delete, point: .zero, time: time))
                session.backspaceDown(now: time)
                session.backspaceUp(now: time)
            }
        }
    }

    private func across(_ point: CGPoint) -> Double {
        guard let width = session?.reed.layout?.size.width, width > 0 else { return 0 }
        return min(max(Double(point.x / width) * 2 - 1, -1), 1)
    }

    private func pass(_ touch: YapSilentTouch, to reed: YapReedController) {
        let phase: YapReedController.TouchPhase
        switch touch.phase {
        case .began: phase = .began
        case .moved: phase = .moved
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        }
        reed.touch(touch.id, phase, at: touch.point, time: touch.time)
    }

    private func scheduleHold() {
        stripWork?.cancel()
        stripWork = nil
        guard let deadline = strip.holdDeadline else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let session = self.session else { return }
                self.carryOut(self.strip.tick(at: max(YapKeyboardTypingSession.now(), deadline)), in: session)
            }
        }
        stripWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - YapKeyboardTypingSession.now()), execute: work)
    }
}

extension YapSilentTypingCoordinator {
    /// For the views of the lane's own files. `nil` where a test has put other lanes here.
    var eyesFree: YapEyesFreeLane? { lanes.lazy.compactMap { $0 as? YapEyesFreeLane }.first }
}
