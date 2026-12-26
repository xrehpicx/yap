import Combine
import UIKit
import YapCore

/// Silent & Fast Typing on the keyboard: hands each action to the lane that knows it, puts what
/// the lane writes into the text, and has for the bar what a lane wants to show.
///
/// The keyboard only ever talks to this, and a lane only ever to this. It asks `YapSilentGate`
/// before anything: in a password, a code or a card no lane is asked, told or shown the text, and
/// when that or Privacy Lock comes on, whatever they hold is forgotten at once. With no lane that
/// answers to anything, every key costs one test.
@MainActor
public final class YapSilentTypingCoordinator: ObservableObject {
    /// Latched until the same gesture, a pause or another field ends it.
    public enum Mode: Equatable, Sendable {
        case burst
        case murmur
    }

    /// Over the keys, in their place.
    public enum Panel: Equatable, Sendable {
        case replyPad
        case pocket
    }

    /// Something to tap at the start of the bar.
    public struct Chip: Identifiable {
        public let id: String
        /// What it is about, and never the text it would put in.
        public var title: String
        public var symbol: String
        /// It is only shown while this may be done.
        public var action: YapGestureAction
        public var onTap: @MainActor () -> Void

        public init(id: String, title: String, symbol: String, action: YapGestureAction, onTap: @escaping @MainActor () -> Void) {
            self.id = id
            self.title = title
            self.symbol = symbol
            self.action = action
            self.onTap = onTap
        }
    }

    /// What went in last, until the next key: the bar shows which words are new.
    @Published public private(set) var receipt: YapSilentEdit?
    @Published public private(set) var chips: [Chip] = []
    @Published public private(set) var panel: Panel?
    @Published public private(set) var mode: Mode?
    /// The modules on the bar that have something behind them.
    @Published public private(set) var offered: Set<YapGestureAction> = []

    weak var session: YapKeyboardTypingSession? {
        didSet { gateMayHaveChanged() }
    }
    let store: YapSharedStore?
    /// The keyboard drawn in Yap, for trying things out. It is no keyboard: nothing listens for it,
    /// learns from it or is used up by it.
    let isSandbox: Bool
    /// Writes a message whole, knowing what Ambient heard that is about it: `YapSilentComposeService`,
    /// where there is a model. The keyboard extension carries none and leaves it out.
    var composer: (@MainActor (_ request: YapSilentComposeRequest, _ heard: [String]) async -> YapDraftResult)?
    /// The host opens a link in Yap, and says whether it did.
    public var onOpenYap: ((URL, @escaping @Sendable (Bool) -> Void) -> Void)?

    /// The three lanes. The tests put their own here.
    var lanes: [any YapSilentLane] = [] {
        didSet {
            gateMayHaveChanged(always: true)
            session?.silentLanesDidChange()
        }
    }

    private var lastGate = YapSilentGate.closed
    private var isApplying = false
    /// The fingers on Reed that the lanes saw land.
    private var shownTouches: Set<UInt64> = []

    init(store: YapSharedStore?, isSandbox: Bool = false) {
        self.store = store
        self.isSandbox = isSandbox
        lanes = [YapShorthandLane(host: self), YapEyesFreeLane(host: self), YapSensorLane(host: self)]
    }

    // MARK: - What May Be Done

    /// Whether the lanes may see anything of this field: a key, a finger or the text. A field that
    /// did not say what it is may be a password's, and the keys may be typing into the emoji search or
    /// a note. Asked for every touch, so it reads no file.
    private var isFieldOpen: Bool {
        guard let session else { return false }
        return session.isDeckActive && !session.isTypingElsewhere
            && session.field.sensitivity == .ordinary && !session.hidesFieldText && !session.policy.isRestricted
    }

    /// What the field, Privacy Lock and Full Access allow right now. The session only has the lock
    /// as it last heard of it, so what is saved is read again here: ask once for each thing done.
    var gate: YapSilentGate {
        guard let session else { return .closed }
        return YapSilentGate(
            config: session.settings.customization.silent, isSensitiveField: !isFieldOpen,
            isPrivacyLocked: session.isPrivacyLocked, hasFullAccess: session.drawers.hasStorage, confirmedBy: store
        )
    }

    /// `gate` for what the keys do as they are typed on. It reads no file, and so has Privacy Lock
    /// on: nothing that the lock hides may be done by it.
    var keyGate: YapSilentGate {
        guard let session else { return .closed }
        return YapSilentGate(
            config: session.settings.customization.silent, isSensitiveField: !isFieldOpen,
            isPrivacyLocked: true, hasFullAccess: session.drawers.hasStorage
        )
    }

    /// `gate`, for something that is about to be done. When it is no longer what the lanes were
    /// last told, as when the lock went on and the keyboard has not heard, what they hold goes first.
    private func gateForUse() -> YapSilentGate {
        let gate = gate
        gateDidChange(to: gate)
        return gate
    }

    /// Whether a lane may change the text for `feature`, asked right before it does.
    ///
    /// `followsPrivacyLock` leaves out what hides nothing, so that the gesture that ends Burst still
    /// gets to its lane under the lock. What any of them writes goes by what is saved all the same: only
    /// a lock that every copy says is off is off. `keyGate` cannot say, for there the lock is always on.
    private func mayChange(for feature: YapSilentFeature) -> Bool { Self.mayWrite(feature, under: gateForUse()) }

    private static func mayWrite(_ feature: YapSilentFeature, under gate: YapSilentGate) -> Bool {
        gate.allows(feature) && !gate.isPrivacyLocked
    }

    private func lane(for action: YapGestureAction) -> (any YapSilentLane)? {
        lanes.first { $0.actions.contains(action) }
    }

    /// What each gesture on the deck is for in this field. One of the suite's that no lane answers
    /// to, or that may not be done here, is the key's own.
    func gestureOwners(map: YapGestureMapConfig) -> [YapKeyboardGesture: YapGestureAction] {
        let gate = gate
        var owners: [YapKeyboardGesture: YapGestureAction] = [:]
        for gesture in YapKeyboardGesture.allCases {
            let action = YapGestureResolver.owner(of: gesture, map: map, silent: gate.config)
            if action == .none || (action.silentFeature != nil && (!gate.allows(action) || lane(for: action) == nil)) { continue }
            owners[gesture] = action
        }
        return owners
    }

    /// A module, by the action behind it.
    public func offers(_ action: YapGestureAction) -> Bool { offered.contains(action) }

    /// The field, a setting, Privacy Lock or Full Access may have changed.
    func gateMayHaveChanged(always: Bool = false) {
        gateDidChange(to: gate, always: always)
    }

    private func gateDidChange(to gate: YapSilentGate, always: Bool = false) {
        // What waits on the bar was handed over, and is no longer a lane's to forget. Whether or not
        // anything is new, it is only there while it could be put there now.
        session?.studio.dropProof { Self.mayWrite($0, under: gate) }
        guard always || gate != lastGate else { return }
        let hasClosed = YapSilentFeature.allCases.contains { lastGate.allows($0) && !gate.allows($0) }
        lastGate = gate
        if hasClosed || always { forget() }
        syncTokenGuard(gate)
        syncOffers(gate)
    }

    /// A lane knows other words now.
    func syncTokenGuard() { syncTokenGuard(gateForUse()) }

    private func syncTokenGuard(_ gate: YapSilentGate) {
        guard let session else { return }
        let guards = gate.isSensitiveField ? [] : lanes.compactMap { $0.tokenGuard(for: gate) }
        guard !guards.isEmpty || session.coordinator.tokenGuard != nil else { return }
        session.coordinator.tokenGuard = guards.isEmpty ? nil : YapSilentTokenGuards(guards: guards)
    }

    /// A lane has something to offer that it had not, or no longer has.
    func syncOffers() { syncOffers(gateForUse()) }

    private func syncOffers(_ gate: YapSilentGate) {
        let now = Set(YapGestureAction.allCases.filter { action in
            gate.allows(action) && lane(for: action)?.offers(action, gate: gate) == true
        })
        if offered != now { offered = now }
    }

    // MARK: - Doing It

    private func context(_ gate: YapSilentGate, useCachedSelection: Bool = false) -> YapSilentContext? {
        guard let session, !gate.isSensitiveField else { return nil }
        let typed = session.coordinator.typingContext
        let field = session.field
        let hasSelection = useCachedSelection
            ? session.coordinator.selectedText?.isEmpty == false
            : session.bridge.selectedText?.isEmpty == false
        return YapSilentContext(
            before: typed.text, startsAtFieldStart: typed.startsAtFieldStart,
            hasSelection: hasSelection,
            returnActs: YapReturnSlide.newline(returnKeyType: field.returnKeyType, keyboardType: field.keyboardType) != "\n",
            gate: gate
        )
    }

    /// What there is to do for an action, before any finger is taken from the keys for it.
    func answer(to action: YapGestureAction) -> YapSilentAnswer {
        let gate = gateForUse()
        guard gate.allows(action), let lane = lane(for: action), let context = context(gate) else { return .pass }
        return lane.answer(to: action, in: context)
    }

    func carryOut(_ action: YapGestureAction, _ answer: YapSilentAnswer) {
        switch answer {
        case .pass: break
        case .edit(let edit): apply(edit)
        case .start:
            let gate = gateForUse()
            guard gate.allows(action), let context = context(gate) else { return }
            lane(for: action)?.start(action, in: context)
        }
    }

    /// Asked for with a tap, and not a gesture on a key that has something else to do.
    public func perform(_ action: YapGestureAction) {
        let answer = answer(to: action)
        guard answer != .pass else {
            session?.feedback.refused()
            return
        }
        carryOut(action, answer)
    }

    /// A chip on the bar was tapped. It may have been there for longer than it is allowed.
    func tap(_ chip: Chip) {
        guard gateForUse().allows(chip.action) else {
            session?.feedback.refused()
            return
        }
        chip.onTap()
    }

    // MARK: - For the Lanes

    /// Puts an edit in, or has it wait on the bar when it was heard and not typed. It may come late:
    /// it only goes in while the text it replaces is still right before the cursor. A lane that is
    /// told to `forget()` has to let go of one it was still working on.
    ///
    /// - Returns: whether it was taken.
    @discardableResult
    func apply(_ edit: YapSilentEdit) -> Bool {
        guard let session, edit.changesText, mayChange(for: edit.source) else { return false }
        guard edit.commit == .atOnce else {
            session.studio.hold(edit.inserted, from: edit.source)
            return true
        }
        isApplying = true
        let isIn = session.silentEdit(edit).contains(.suggestionAccepted)
        isApplying = false
        guard isIn else {
            session.feedback.refused()
            return false
        }
        receipt = edit
        return true
    }

    /// Exactly what a tap on Space does: a lane that has the keys gets this one too.
    func typeSpace() {
        guard isFieldOpen, let session else { return }
        let now = YapKeyboardTypingSession.now()
        if !takes(.space, at: .zero, now: now) { session.space(now: now) }
    }

    func show(_ panel: Panel?) {
        let allowed: Bool
        switch panel {
        case .replyPad?: allowed = gateForUse().allows(YapSilentFeature.replyPad)
        case .pocket?: allowed = gateForUse().allows(YapSilentFeature.pocket)
        case nil: allowed = true
        }
        guard allowed, self.panel != panel else { return }
        // One thing in the keys' place at a time.
        if panel != nil { session?.drawers.close() }
        self.panel = panel
    }

    /// One mode at a time: the one that is on has to end before another begins, or its lane would go on
    /// with nothing to show for it. Whoever asks looks at `mode` for whether it was.
    func latch(_ mode: Mode?) {
        switch mode {
        case .burst? where !keyGate.allows(YapSilentFeature.burst), .murmur? where !keyGate.allows(YapSilentFeature.murmur): return
        default: break
        }
        guard self.mode != mode, self.mode == nil || mode == nil else { return }
        self.mode = mode
        // Letters are tapped while a lane has them, and not swiped.
        session?.silentLanesDidChange()
        // Withdraw or restore the Murmur sensor lease immediately when Burst begins or ends.
        for case let sensor as YapSensorLane in lanes { sensor.reload() }
    }

    /// Each lane has chips of its own, told apart by their IDs' first part: `pocket.…`.
    func setChips(_ chips: [Chip], of prefix: String) {
        let gate = gateForUse()
        let others = self.chips.filter { !$0.id.hasPrefix(prefix + ".") }
        let next = others + chips.filter { gate.allows($0.action) }
        if !next.isEmpty || !self.chips.isEmpty { self.chips = next }
    }

    public func closeReceipt() {
        if receipt != nil { receipt = nil }
    }

    // MARK: - From the Keyboard

    /// What touches the keys is no finger. In a private field every touch is one: no lane has a say
    /// in what is typed there.
    var ignoresTouches: Bool { lanes.contains { $0.ignoresTouches } && isFieldOpen }
    var capturesKeys: Bool { lanes.contains { $0.capturesKeys } && isFieldOpen }

    /// Whether a lane keeps a key that was pressed, while a mode of its has them all.
    func takes(_ key: YapSilentKeystroke.Key, at point: CGPoint, now: TimeInterval) -> Bool {
        guard capturesKeys else { return false }
        let stroke = YapSilentKeystroke(key: key, point: point, time: now)
        return lanes.contains { $0.capturesKeys && $0.keyTyped(stroke) }
    }

    /// Whether a lane keeps a finger on Reed. In a private field no lane is told of it, and one that
    /// was already down when the field opened to them, or closed, stays Reed's.
    func takes(_ touch: YapSilentTouch) -> Bool {
        guard isFieldOpen, touch.phase == .began || shownTouches.contains(touch.id) else {
            shownTouches.remove(touch.id)
            return false
        }
        switch touch.phase {
        case .began: shownTouches.insert(touch.id)
        case .moved: break
        case .ended, .cancelled: shownTouches.remove(touch.id)
        }
        return lanes.contains { !$0.actions.isEmpty && $0.reedTouched(touch) }
    }

    /// The deck let go of the fingers that are down, and tells of none of them again.
    func touchesWereDropped() {
        shownTouches = []
        lanes.forEach { $0.touchesWereDropped() }
    }

    func textDidChange(_ result: YapTypingResult, isLocalEdit: Bool) {
        if !isApplying, let edit = receipt, isLocalEdit, !result.contains(.ignored), !result.events.isEmpty {
            receipt = nil
            if result.contains(.undidReplacement) { lanes.forEach { $0.editWasUndone(edit) } }
        }
        guard lanes.contains(where: { $0.watchesText }) else { return }
        let gate = gateForUse()
        // Runs after every local keystroke: read the coordinator's cached selection instead of
        // issuing a synchronous `UITextDocumentProxy.selectedText` XPC read on the touch path.
        guard let context = context(gate, useCachedSelection: isLocalEdit) else { return }
        for lane in lanes where lane.watchesText { lane.textDidChange(in: context) }
        syncOffers(gate)
    }

    /// What is saved may be other than it was. What may no longer be shown goes before any lane
    /// reads again.
    func reload() {
        gateMayHaveChanged()
        lanes.forEach { $0.reload() }
        syncOffers()
    }

    /// Another field, or the keyboard is going: nothing any lane holds outlives this one.
    func forget() {
        lanes.forEach { $0.forget() }
        shownTouches = []
        closeReceipt()
        if !chips.isEmpty { chips = [] }
        if panel != nil { panel = nil }
        if mode != nil { mode = nil }
    }
}

private struct YapSilentTokenGuards: YapSilentTokenGuard {
    let guards: [any YapSilentTokenGuard]

    func protects(_ word: String) -> Bool { guards.contains { $0.protects(word) } }
}
