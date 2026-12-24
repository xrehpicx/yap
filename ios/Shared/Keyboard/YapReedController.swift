import UIKit
import YapCore

/// Runs Reed, the one-row keyboard, for one typing session.
///
/// `YapReedGestureArbiter` says what a finger meant and `YapReedDecoder` which word some taps
/// were; what either wants done is done here, in the order it comes. The text goes in through
/// the session, as it does from the whole deck. `YapReedStripView` draws what this says, and
/// the host changes the keyboard's height when it is told to.
///
/// Reed is only offered where there is a host that can change that height (`onTransition`): the
/// preview in Settings has a panel of a fixed size, and keeps the whole deck.
@MainActor
public final class YapReedController {
    /// The keyboard takes another posture: change its height, or put it away.
    public var onTransition: ((YapReedPosture) -> Void)? {
        didSet { publishPosture() }
    }
    /// The user pulled the bar to Reed, or back up. Returns whether that was saved with the
    /// user's settings; where it could not be, the keyboard remembers it by itself.
    public var onPulled: ((_ isReed: Bool) -> Bool)?
    /// The bar is being pulled: how far the keyboard is on its way to another posture. `nil`
    /// once the finger has let go.
    var onPreview: ((_ target: YapReedPosture, _ progress: CGFloat, _ from: YapReedPosture) -> Void)?
    var onPreviewEnded: (() -> Void)?
    /// The deck has the strip to put up, or its keys.
    var onPostureChange: (() -> Void)?

    weak var session: YapKeyboardTypingSession?
    weak var view: YapReedStripView?

    private(set) var layout: YapReedLayout?
    /// The part of Reed's bar the microphone has. The layout engine leaves none.
    private(set) var micFrame = CGRect.zero
    static let micWidth: CGFloat = 44
    /// How tall Reed's bar is on this deck.
    var barHeight: CGFloat { layout?.barFrame.height ?? YapReedMetrics.portrait.barHeight }

    private var arbiter: YapReedGestureArbiter?
    /// The deck `layout` was folded from.
    private var source: YapKeyLayoutSnapshot?
    private var decoder: YapReedDecoder?
    /// The word a slide to the left is taking out, until the finger lifts.
    private var swept: YapReedDecoder?
    /// What the bar offers for the taps so far.
    private(set) var candidates: [String] = []
    private(set) var loupe: YapReedLoupe?

    /// The posture asked for in Settings, by a Shortcut, or by the last pull on the bar.
    private var wantsReed = false
    private var settingWantsReed: Bool?
    private var isTouching = false
    private var sweepsText = false
    private var holdWork: DispatchWorkItem?

    private let touchStore: YapReedTouchModelStore?
    private let voiceStore: YapVoiceMagicStore<YapLastDictationEvidence>?
    private let memory: YapKeyboardMemory?
    private let queue = DispatchQueue(label: "app.yap.keyboard.reed", qos: .utility)
    private(set) var touchModel = YapReedTouchModel.neutral
    /// The last word, until it is known to have stood.
    private var unsettled: (decoder: YapReedDecoder, word: String)?
    private var unsaved: [YapReedTouch] = []
    /// What the recognizer had for the last dictation, for typing one of its words again.
    private var evidence: YapLastDictationEvidence?
    private var dictation: (words: [String], at: Date)?

    /// - Parameter store: where what is learned of the user's taps is kept. `nil` keeps it for
    ///   as long as the keyboard is up.
    init(store: YapSharedStore?) {
        touchStore = store.map { YapReedTouchModelStore(containerURL: $0.containerURL) }
        voiceStore = store.map { YapVoiceMagicStore(containerURL: $0.containerURL) }
        memory = store.map { YapKeyboardMemory(store: $0) }
    }

    // MARK: How Much Is Up

    private var fieldAllowsReed: Bool {
        session.map { YapReedFieldVerdict(traits: $0.field.traits) == .reedAllowed } ?? false
    }

    /// The posture the keyboard has, or will have when it is next up.
    public var posture: YapReedPosture {
        guard onTransition != nil else { return .full }
        guard let arbiter, arbiter.state.posture != .dismissed else { return wantsReed && fieldAllowsReed ? .reed : .full }
        return arbiter.state.posture
    }

    /// The strip is what the letter keyboard shows. A drawer needs the whole keyboard.
    public var isShown: Bool {
        guard let session else { return false }
        return posture == .reed && session.isDeckActive && session.drawers.open == nil
    }

    var state: YapReedState? { arbiter?.state }
    var isComposing: Bool { arbiter?.state.isComposing ?? false }
    /// Every key counts here, and nothing is guessed. Said only to someone who uses Reed.
    private var showsExactLamp: Bool {
        guard onTransition != nil, let state = arbiter?.state else { return false }
        return state.isExactLampLit && (state.posture == .reed || state.prefersReed)
    }

    private func publishPosture() {
        session?.reedDidChange(isReed: posture == .reed, showsExactLamp: showsExactLamp, isLoupeOpen: loupe != nil)
    }

    /// Settings, a Shortcut or the field's profile changed.
    func settingsDidChange(_ settings: YapKeyboardRuntimeSettings) {
        arbiter?.periodShortcut = settings.doubleSpacePeriod
        arbiter?.backspaceSwipeSensitivity = settings.backspaceSwipeSensitivity
        let blend = settings.customization.fusion.blend
        // The Studio's switch says it now, and once that is off again nothing older counts.
        if blend != nil { memory?.prefersReed = nil }
        let wants = blend.map { YapVoiceKeyBlend.posture($0) == .reed } ?? memory?.prefersReed ?? false
        guard settingWantsReed != wants else { return }
        settingWantsReed = wants
        guard wantsReed != wants else { return }
        let before = posture
        wantsReed = wants
        makeArbiter()
        settlePosture(from: before)
    }

    /// The deck was laid out with its letters: the strip stands where they do.
    func deckDidLayOut(_ snapshot: YapKeyLayoutSnapshot) {
        guard snapshot.layer == .letters, !snapshot.isCollapsed, snapshot != source,
              var folded = YapReedLayoutEngine.layout(snapshot) else { return }
        micFrame = Self.makeRoomForMic(in: &folded)
        let isSameStrip = folded == layout
        source = snapshot
        layout = folded
        if arbiter == nil {
            makeArbiter()
        } else {
            arbiter?.layout = folded
            arbiter?.fullHeight = snapshot.size.height
            arbiter?.fullBarHeight = snapshot.accessoryBarFrame.height
        }
        guard !isSameStrip else { return }
        // The letters are somewhere else: taps on where they were mean nothing here.
        if isComposing { dropWord() }
        decoder = nil
        view?.setNeedsLayout()
    }

    private static func makeRoomForMic(in layout: inout YapReedLayout) -> CGRect {
        let bar = layout.barFrame
        let mic = CGRect(x: layout.deleteFrame.minX - micWidth, y: bar.minY, width: micWidth, height: bar.height)
        let slot = (mic.minX - layout.lampFrame.maxX) / CGFloat(max(layout.candidateFrames.count, 1))
        for index in layout.candidateFrames.indices {
            layout.candidateFrames[index] = CGRect(
                x: layout.lampFrame.maxX + CGFloat(index) * slot, y: bar.minY, width: slot, height: bar.height
            )
        }
        return mic
    }

    private func makeArbiter() {
        guard let layout, let source, let session else { arbiter = nil; return }
        var made = YapReedGestureArbiter(
            layout: layout, snapshot: source, posture: wantsReed ? .reed : .full,
            periodShortcut: session.settings.doubleSpacePeriod
        )
        made.backspaceSwipeSensitivity = session.settings.backspaceSwipeSensitivity
        // It starts in this field, not on its way into it.
        _ = made.fieldDidChange(session.field.traits, isNewDocument: false)
        arbiter = made
        candidates = []
        decoder?.removeAll()
    }

    /// Tells everyone when the posture is not what it was.
    private func settlePosture(from before: YapReedPosture) {
        publishPosture()
        let now = posture
        guard now != before else { return }
        onTransition?(now)
        onPostureChange?()
    }

    /// The keyboard is about to appear.
    func keyboardWillAppear() {
        if arbiter?.state.posture == .dismissed { run(arbiter?.keyboardDidAppear() ?? [], now: YapKeyboardTypingSession.now()) }
        loadTouchModel()
        warm()
        publishPosture()
    }

    func fieldDidChange(isNewDocument: Bool) {
        guard let session else { return }
        let before = posture
        if arbiter != nil {
            run(
                arbiter?.fieldDidChange(session.field.traits, isNewDocument: isNewDocument) ?? [],
                now: YapKeyboardTypingSession.now()
            )
        } else if before != posture {
            onPostureChange?()
        }
        publishPosture()
        if isShown { warm() }
        view?.refresh()
    }

    /// The word list is read before the first tap needs it, off the main thread.
    private func warm() {
        guard wantsReed || posture == .reed, fieldAllowsReed else { return }
        let epoch = YapGlideLexicon.cacheEpoch
        queue.async { _ = YapReedLexiconIndex.warmEnglish(ifNotPurgedSince: epoch) }
        loadEvidence()
    }

    // MARK: Fingers

    enum TouchPhase { case began, moved, ended, cancelled }

    /// A finger on the strip or its bar, or one that pulls at the bar over the whole deck.
    func touch(_ id: UInt64, _ phase: TouchPhase, at point: CGPoint, time: TimeInterval) {
        guard arbiter != nil else { return }
        let effects: [YapReedEffect]
        switch phase {
        case .began: effects = arbiter?.touchBegan(id, at: point, time: time) ?? []
        case .moved: effects = arbiter?.touchMoved(id, to: point, time: time) ?? []
        case .ended: effects = arbiter?.touchEnded(id, at: point, time: time) ?? []
        case .cancelled: effects = arbiter?.touchCancelled(id) ?? []
        }
        isTouching = true
        run(effects, now: time)
        isTouching = false
        scheduleHold()
    }

    /// The deck lets go of these fingers and will not say that they lift. One that stayed here would
    /// be typed as a tap when the next one lands, or be in its way for good.
    func touchesWereDropped(_ ids: [UInt64]) {
        guard arbiter != nil, !ids.isEmpty else { return }
        let now = YapKeyboardTypingSession.now()
        for id in ids { run(arbiter?.touchCancelled(id) ?? [], now: now) }
        scheduleHold()
    }

    /// A finger held on the strip opens the Loupe with nothing more happening to it.
    private func scheduleHold() {
        holdWork?.cancel()
        holdWork = nil
        guard let deadline = arbiter?.holdDeadline else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = YapKeyboardTypingSession.now()
                self.run(self.arbiter?.tick(at: max(now, deadline)) ?? [], now: now)
            }
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - YapKeyboardTypingSession.now()), execute: work)
    }

    // MARK: What a Gesture Does

    private func run(_ effects: [YapReedEffect], now: TimeInterval) {
        guard !effects.isEmpty, let session else { return }
        let feedback = session.feedback
        for effect in effects {
            switch effect {
            case .tap(let point):
                feedback.keyDown(.character, x: across(point))
                view?.glow(at: point)
                add(YapReedTap(point))
            case .pin(let letter, let point):
                feedback.keyDown(.character, x: across(point))
                if let tap = YapReedTap(pinned: letter, at: point) { add(tap) }
            case .removeLastTap:
                feedback.keyDown(.delete, x: 1)
                decoder?.removeLast()
                preview()
            case .commitWord:
                commit(choosing: nil, now: now)
            case .commitCandidate(let place):
                commit(choosing: place, now: now)
            case .sweepComposition:
                swept = decoder
                decoder?.removeAll()
                feedback.sweepDeleted()
                preview()
            case .restoreComposition:
                if let swept { decoder = swept }
                swept = nil
                feedback.sweepRestored()
                preview()
            case .discardComposition:
                decoder?.removeAll()
                swept = nil
                preview()

            case .space:
                feedback.keyDown(.space)
                settleLearning()
                session.space(now: now)
            case .doubleSpacePeriod:
                feedback.keyDown(.space)
                session.reedPeriod(now: now)
            case .insertSymbol(let symbol):
                feedback.keyDown(.character)
                settleLearning()
                session.character(symbol, isShiftChord: false, now: now)
            case .deleteBackward:
                feedback.keyDown(.delete, x: 1)
                session.backspaceDown(now: now)
                session.backspaceUp(now: now)
            case .sweepBegan:
                sweepsText = true
                session.backspaceSweepBegan(now: now)
            case .sweepDelete:
                session.backspaceSweepDelete(now: now)
                feedback.sweepDeleted()
            case .sweepRestore:
                session.backspaceSweepRestore(now: now)
                feedback.sweepRestored()
            case .sweepEnded:
                swept = nil
                // A slide that only took back the taps under way never touched the text.
                if sweepsText { session.backspaceSweepEnded(now: now) }
                sweepsText = false
            case .shift:
                feedback.keyDown(.modifier)
                session.shiftTap(now: now)
            case .suggestion(let slot):
                session.suggestionTapped(slot: slot)

            case .loupeOpened(let opened):
                loupe = opened
                publishPosture()
                feedback.loupeOpened()
            case .loupeMoved(let moved):
                loupe = moved
                feedback.selectionChanged(now: now)
            case .loupeClosed:
                loupe = nil
                publishPosture()
            case .stripLayer:
                feedback.keyDown(.modifier)
            case .exactLamp:
                feedback.tap()
                publishPosture()
            case .posturePreview(let target, let progress):
                onPreview?(target, progress, posture)
            case .posturePreviewCancelled:
                onPreviewEnded?()
            case .heightTransition(let transition):
                onPreviewEnded?()
                carryOut(transition.to)
            }
        }
        view?.refresh()
    }

    private func carryOut(_ target: YapReedPosture) {
        guard target != .dismissed, let state = arbiter?.state else {
            onTransition?(target)
            return
        }
        wantsReed = state.prefersReed
        // A field that would not have Reed, or has it again, is no pull of the user's.
        if isTouching {
            settingWantsReed = state.prefersReed
            memory?.prefersReed = onPulled?(state.prefersReed) == true ? nil : state.prefersReed
        }
        publishPosture()
        onTransition?(target)
        onPostureChange?()
        if target == .reed { warm() }
    }

    private func across(_ point: CGPoint) -> Double {
        guard let width = layout?.size.width, width > 0 else { return 0 }
        return min(max(Double(point.x / width) * 2 - 1, -1), 1)
    }

    // MARK: The Word Under Way

    private func add(_ tap: YapReedTap) {
        if decoder == nil { decoder = makeDecoder() }
        if decoder?.isEmpty == true {
            // Asked once for a word, as it begins: none of it changes while it is tapped.
            decoder?.previousWord = session?.coordinator.previousWordHint
            decoder?.voice = voiceContext()
        }
        decoder?.append(tap)
        preview()
    }

    private func makeDecoder() -> YapReedDecoder? {
        guard let layout, let session else { return nil }
        return .personal(
            geometry: layout.geometry, terms: session.coordinator.corrector.vocabularyTerms,
            model: session.recentWriting, touchModel: touchModel
        )
    }

    private func preview() {
        guard let decoder, !decoder.isEmpty else {
            candidates = []
            return
        }
        candidates = decoder.preview(limit: layout?.candidateFrames.count ?? 3).candidates.map(\.word)
    }

    private func commit(choosing place: Int?, now: TimeInterval) {
        guard let session, let current = decoder, !current.isEmpty else { return }
        let read = current.finalize(limit: 3)
        var words = read.reedCommitCandidates
        // What is tapped is the word that was on the bar, wherever it has got to since.
        if let place, candidates.indices.contains(place) {
            let chosen = candidates[place]
            words.removeAll { $0 == chosen }
            words.insert(chosen, at: 0)
        }
        decoder?.removeAll()
        candidates = []
        settleLearning()
        let result = session.reedWord(Array(words.prefix(3)), now: now)
        guard result.contains(.glideInserted), let word = words.first else { return }
        unsettled = (current, word)
        if place == nil, read.shouldPlayConfidenceTick {
            session.feedback.confidenceTick()
        } else {
            session.feedback.keyDown(.space)
        }
    }

    /// Picks the word at `place` of the ones on offer, for a voice that said it.
    func choose(_ place: Int) {
        guard isComposing, candidates.indices.contains(place) else { return }
        commit(choosing: place, now: YapKeyboardTypingSession.now())
        arbiter?.compositionWasCleared()
        view?.refresh()
    }

    private func dropWord() {
        decoder?.removeAll()
        swept = nil
        candidates = []
        arbiter?.compositionWasCleared()
    }

    // MARK: Learning Where the Taps Land

    /// What became of the last word: another of the bar's in its place, or out again.
    func absorb(_ result: YapTypingResult) {
        if unsettled != nil {
            if result.contains(.glideReplaced) {
                let word = session?.coordinator.quickType.slots.lazy.compactMap { $0 }.first { $0.willAutoApply }?.text
                unsettled = word.flatMap { word in unsettled.map { ($0.decoder, word) } }
            } else if result.contains(.undidGlide) || result.events.contains(where: Self.takesTextOut) {
                unsettled = nil
            }
        }
        if isShown { view?.refresh() }
    }

    private static func takesTextOut(_ event: YapTypingResult.Event) -> Bool {
        switch event {
        case .deleted, .sweepDeleted, .wiped: return true
        default: return false
        }
    }

    /// Bounds in-memory pending Reed touches under the ~48 MB extension Jetsam budget.
    private static let maxUnsavedTouches = 512

    /// Something was typed after it, so the last word stood. Only then do its taps say
    /// anything about where this user's thumb lands.
    private func settleLearning() {
        guard let last = unsettled else { return }
        unsettled = nil
        guard let session, session.policy.allowsLearning, !session.isPrivacyLocked else { return }
        let touches = last.decoder.touches(for: last.word)
        guard !touches.isEmpty else { return }
        touchModel.record(touches)
        decoder?.touchModel = touchModel
        unsaved += touches
        if unsaved.count >= Self.maxUnsavedTouches {
            if let touchStore {
                let batch = unsaved
                unsaved = []
                queue.async { _ = try? touchStore.record(batch, profile: .thumb) }
            } else {
                unsaved = Array(unsaved.suffix(Self.maxUnsavedTouches))
            }
        }
    }

    func loadTouchModel() {
        guard let touchStore, session?.isPrivacyLocked == false, touchModel.isNeutral else { return }
        queue.async { [weak self] in
            guard let loaded = try? touchStore.load() else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.touchModel.isNeutral else { return }
                    self.touchModel = loaded
                    self.decoder?.touchModel = loaded
                }
            }
        }
    }

    /// The keyboard is going away: what was learned is kept, and nothing that was typed.
    func end() {
        holdWork?.cancel()
        holdWork = nil
        settleLearning()
        dropWord()
        loupe = nil
        publishPosture()
        sweepsText = false
        decoder = nil
        evidence = nil
        dictation = nil
        guard session?.isPrivacyLocked != true else {
            unsaved = []
            return
        }
        guard let touchStore, !unsaved.isEmpty else { return }
        let touches = unsaved
        unsaved = []
        // iOS ends a keyboard it suspends while it holds a lock in the App Group.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving Reed's touch model") { expired in
            if !expired { _ = try? touchStore.record(touches, profile: .thumb) }
        }
    }

    /// "Reset Keyboard Dictionary": Reed forgets where the thumb lands too.
    func forgetLearning() {
        unsettled = nil
        unsaved = []
        touchModel.reset()
        decoder = nil
        guard let touchStore else { return }
        queue.async { try? touchStore.reset() }
    }

    /// Memory is short. The word under way keeps what it reads with.
    func releaseMemory() {
        if !isComposing { decoder = nil }
    }

    // MARK: What Was Said

    /// A dictation went in: a word of it that is typed again was probably misheard.
    func noteDictation(_ text: String) {
        dictation = (text.split(whereSeparator: \.isWhitespace).map(String.init), Date())
        loadEvidence()
    }

    /// Privacy Lock went on: clear dictation evidence and any unsaved or in-memory Reed learning.
    func forgetWhatWasSaid() {
        dictation = nil
        evidence = nil
        unsettled = nil
        unsaved = []
        touchModel.reset()
        decoder?.voice = nil
        decoder?.touchModel = touchModel
    }

    private func loadEvidence() {
        guard let voiceStore, let session, !session.isPrivacyLocked else { return }
        queue.async { [weak self] in
            let loaded = voiceStore.load(isPrivacyLocked: false)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.evidence = loaded }
            }
        }
    }

    /// What the next word is read with, if something was dictated a moment ago. Only a word
    /// that was taken out again counts as misheard: whoever types on after a dictation is
    /// after a new word, and the last one said is no worse for it.
    private func voiceContext() -> YapReedVoiceFusionContext? {
        guard let session, !session.isPrivacyLocked, !session.policy.isRestricted else { return nil }
        let words: [String]
        if let dictation, Date().timeIntervalSince(dictation.at) < YapLastDictationEvidence.timeToLive {
            words = dictation.words
        } else if let evidence, !evidence.isExpired(now: Date()) {
            words = evidence.words.map(\.token.text)
        } else {
            return nil
        }
        let misheard = Self.missingWord(of: words, before: session.coordinator.typingContext.text)
        let heard = misheard.flatMap { word in evidence?.words.last { Self.bare($0.token.text) == Self.bare(word) } }
        let context = YapReedVoiceFusionContext(
            alternates: heard?.runnerUps ?? [], misheard: misheard, heardWords: words.reversed()
        )
        return context.isEmpty ? nil : context
    }

    /// The recognizer's other guesses for a word of the last dictation, the likeliest first.
    func alternates(for word: String) -> [String] {
        evidence?.words.last { Self.bare($0.token.text) == Self.bare(word) }?.runnerUps.map(\.text) ?? []
    }

    private static func bare(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    /// The dictated word that was deleted from the end of the text: the one after as much of
    /// the dictation as still stands before the cursor.
    static func missingWord(of words: [String], before text: String) -> String? {
        let standing = text.split(whereSeparator: \.isWhitespace).suffix(words.count).map(String.init)
        for count in stride(from: min(words.count, standing.count), to: 0, by: -1)
        where standing.suffix(count).elementsEqual(words.prefix(count)) {
            return count < words.count ? words[count] : nil
        }
        return nil
    }
}
