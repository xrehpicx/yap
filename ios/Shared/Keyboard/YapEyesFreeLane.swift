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
    /// Reads Burst's lattice until Shorthand's decoder takes its place.
    var decoder: any YapSentenceDecoding = YapReferenceSentenceDecoder()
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

    init(host: YapSilentTypingCoordinator) {
        self.host = host
        pocketStore = host.store.map { YapPocketStore(store: $0) }
        // However the pad closes, what was copied goes with it.
        panelSink = host.$panel.sink { [weak self] panel in
            if panel != .replyPad { self?.reply.reset() }
        }
    }

    private var session: YapKeyboardTypingSession? { host.session }
    private var textBefore: String { session?.coordinator.typingContext.text ?? "" }

    // MARK: - The Lane

    /// This field has not been looked at yet: whether there is a draft, or something copied.
    private var wantsLook = true

    var watchesText: Bool { wantsLook || !pocket.matcher.isEmpty || showsReplyChip || lastUsed != nil }
    var capturesKeys: Bool { latch.isOn }

    func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)? {
        gate.allows(YapSilentFeature.burst) ? burstGuard : nil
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
        case .burst, .replyPad: return .start
        default: return .pass
        }
    }

    func start(_ action: YapGestureAction, in context: YapSilentContext) {
        switch action {
        case .pocket: host.show(.pocket)
        case .burst: toggleBurst()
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
        sentence.reset()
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
        endBurst()
        strip.forget()
        stripWork?.cancel()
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
        let found = pocket.matcher.isEmpty || latch.isOn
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
                    guard keep == .untilUsed else { return }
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
                    guard let self, self.place == asked, self.textBefore.isEmpty, !self.latch.isOn else { return }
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
            guard let self, self.place == asked, self.reply.round == round, self.host.panel == .replyPad,
                  self.host.gate.allows(YapSilentFeature.replyPad) else { return }
            guard let text, YapClipboardSafety.skipReason(text: text) == nil else {
                return self.reply.receivedNothing(isPrivate: text?.isEmpty == false)
            }
            self.reply.received(text, copy: copy)
            self.readWhatAmbientHeard(about: text, round: round)
        }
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
    private var latch = YapBurstLatch()
    private var sentence = YapBurstSentence()
    private let burstGuard = YapBurstTokenGuard()
    private var reader: YapBurstReader?
    /// What `reader` was made for. `nil` for a deck it can only go by the keys of.
    private var readerGeometry: YapReedGeometry?
    /// The deck itself took letters away since the last key.
    private var mayBeShorter = false
    private var idle: Task<Void, Never>?
    private var ticks: Task<Void, Never>?

    /// The deck has said that the gesture was made. On, or off again.
    private func toggleBurst() {
        guard !latch.isOn else {
            writeSentence()
            return endBurst(tells: true)
        }
        // Words Reed has not written yet go in first.
        if let reed = session?.reed, reed.isComposing { reed.choose(0) }
        _ = latch.toggle(at: YapKeyboardTypingSession.now())
        burstGuard.isOn = true
        host.latch(.burst)
        guard host.mode == .burst else {
            session?.feedback.refused()
            return endBurst()
        }
        sentence.reset()
        syncPocketChips("")
        if showsReplyChip { hideReplyChip() }
        let epoch = YapGlideLexicon.cacheEpoch
        queue.async { _ = YapReedLexiconIndex.warmEnglish(ifNotPurgedSince: epoch) }
        waitForIdle()
        UIAccessibility.post(notification: .announcement, argument: "Blind Burst On")
    }

    private func endBurst(tells: Bool = false) {
        idle?.cancel()
        idle = nil
        if !tells { cancelTicks() }
        guard latch.isOn else { return }
        latch.end()
        burstGuard.isOn = false
        sentence.reset()
        reader = nil
        readerGeometry = nil
        mayBeShorter = false
        host.latch(nil)
        if tells { UIAccessibility.post(notification: .announcement, argument: "Blind Burst Off") }
    }

    private func waitForIdle() {
        idle?.cancel()
        idle = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let deadline = self?.latch.deadline else { return }
                try? await Task.sleep(for: .seconds(max(deadline - YapKeyboardTypingSession.now(), 0.01)))
                guard !Task.isCancelled, let self else { return }
                guard self.latch.isIdle(at: YapKeyboardTypingSession.now()) else { continue }
                self.writeSentence()
                // The same thunk that began it: nobody is looking.
                self.session?.feedback.gestureRecognized()
                return self.endBurst(tells: true)
            }
        }
    }

    /// The keys go into the text as they are hit, and the sentence follows them there. Delete and
    /// Return stay the deck's: a held Delete goes on, and one takes a whole sentence back.
    func keyTyped(_ stroke: YapSilentKeystroke) -> Bool {
        guard latch.isOn, let session else { return false }
        cancelTicks()
        latch.keyTyped(at: YapKeyboardTypingSession.now())
        catchUpWithDelete()
        switch stroke.key {
        case .text(let text):
            session.character(text, isShiftChord: false, now: stroke.time)
            sentence.typed(text, at: stroke.point, before: textBefore)
            overlay?.landed(at: stroke.point)
        case .space:
            session.space(now: stroke.time)
            sentence.typed(" ", at: nil, before: textBefore)
        case .delete:
            mayBeShorter = true
            return false
        case .return:
            // Where Return sends, the first one only writes: nothing goes out that nobody has seen
            // put right.
            let field = session.field
            let sends = YapReturnSlide.newline(returnKeyType: field.returnKeyType, keyboardType: field.keyboardType) != "\n"
            return writeSentence() && sends
        }
        if sentence.isFinished { writeSentence() }
        return true
    }

    private func catchUpWithDelete() {
        guard mayBeShorter else { return }
        mayBeShorter = false
        sentence.shortened(before: textBefore)
    }

    /// Puts what was meant in the place of what was hit, and says how many words of it may be wrong.
    ///
    /// - Returns: whether there was anything to change.
    @discardableResult
    private func writeSentence() -> Bool {
        catchUpWithDelete()
        defer { sentence.reset() }
        let raw = sentence.raw, before = textBefore
        guard sentence.hasLetters, before.hasSuffix(raw), let session else { return false }
        prepareReader(session)
        let earlier = before.dropLast(raw.count).split(whereSeparator: \.isWhitespace).last.map(String.init)
        guard let lattice = reader?.lattice(for: sentence, previousWord: earlier) else { return false }
        // None of what the lock hides is any of the decoder's business.
        let context = YapSilentContext(before: before, gate: host.keyGate)
        guard let decoding = decoder.decode(lattice, in: context), decoding.text != raw else {
            told(doubts: YapBurstReader.doubts(in: lattice))
            return false
        }
        let doubts = YapBurstReader.doubts(in: decoding)
        let edit = YapSilentEdit(source: .burst, replacing: raw, with: decoding.text, words: decoding.words, doubts: doubts)
        guard host.apply(edit) else { return false }
        session.feedback.say(.committed)
        told(doubts: doubts.count)
        return true
    }

    private func prepareReader(_ session: YapKeyboardTypingSession) {
        let geometry = session.isReed ? session.reed.layout?.geometry : overlay?.deckSnapshot.flatMap(YapReedGeometry.deck)
        guard reader == nil || readerGeometry != geometry else { return }
        let terms = session.coordinator.corrector.vocabularyTerms, model = session.recentWriting
        readerGeometry = geometry
        reader = geometry.map { YapBurstReader(geometry: $0, terms: terms, model: model) }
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
        if touch.phase == .began, !layout.stripTouchFrame.contains(touch.point) || session.reed.state?.layer != .letters { return false }
        let step = strip.touched(touch, isLatched: latch.isOn) { self.holdIsBurst(session) }
        carryOut(step.effects, in: session)
        scheduleHold()
        return step.keeps
    }

    /// Two fingers held are Burst's here: it is on in Settings, and the user has not mapped them.
    private func holdIsBurst(_ session: YapKeyboardTypingSession) -> Bool {
        let customization = session.settings.customization
        return host.keyGate.allows(YapSilentFeature.burst)
            && YapGestureResolver.owner(of: .twoFingerHold, map: customization.gestures, silent: customization.silent) == .burst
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
