import CoreGraphics
import Foundation

/// Which device a press came from. Two pedals of the same make are two devices.
enum TriggerDevice: Hashable, Sendable {
    case keyboard
    case hid(UInt64)
    case midi(Int32)
}

enum TriggerEvent: Equatable, Sendable {
    case down, up
    /// A dial was turned by this many steps.
    case turn(Int)
}

/// Lets what a dial does through ten times a second at most, with every step in it.
struct JogLimiter {
    static let interval: TimeInterval = 0.1
    /// The most one move of the playhead may be, in seconds.
    static let largest: Double = 30

    private var pending = 0.0
    private var last = -Double.infinity

    /// How long until what is waiting may go, or nil when nothing waits.
    func wait(at now: TimeInterval) -> TimeInterval? { pending == 0 ? nil : max(0, Self.interval - (now - last)) }

    /// The seconds to move by now, or nil when it is too early.
    mutating func add(_ seconds: Double, at now: TimeInterval) -> Double? {
        pending = min(Self.largest, max(-Self.largest, pending + seconds))
        guard pending != 0, now - last >= Self.interval - 0.001 else { return nil }
        defer { pending = 0 }
        last = now
        return pending
    }

    mutating func reset() { pending = 0 }
}

/// Turns presses into what they are bound to. Main thread. It logs nothing: what somebody presses,
/// and on what, is theirs.
final class TriggerEngine {
    private let actions: MacSystemActions
    private let now: () -> TimeInterval
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private(set) var bindings: [TriggerBinding] = []
    private var isPaused = false

    private struct Press: Hashable {
        let control: TriggerControl
        let device: TriggerDevice
    }
    private var pressed: Set<Press> = []
    /// What is being talked through. One at a time.
    private var talking: Press?
    private var jog = JogLimiter()
    private var isJogWaiting = false

    init(
        _ actions: MacSystemActions, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.actions = actions
        self.now = now
        self.after = after
    }

    var isTalking: Bool { talking != nil }

    func update(_ bindings: [TriggerBinding], isPaused: Bool) {
        self.bindings = bindings
        self.isPaused = isPaused
        if let talking, isPaused || action(of: talking.control) != .pushToTalk { release() }
        pressed = pressed.filter { action(of: $0.control) != nil }
        if isPaused { jog.reset() }
    }

    private func action(of control: TriggerControl) -> TriggerAction? { bindings.first { $0.control == control }?.action }

    func handle(_ event: TriggerEvent, _ control: TriggerControl, on device: TriggerDevice) {
        let press = Press(control: control, device: device)
        switch event {
        case .up:
            pressed.remove(press)
            if talking == press { release() }
        case .down:
            // A device may say again and again that a pedal is down.
            guard let action = action(of: control), pressed.insert(press).inserted else { return }
            perform(action, press)
        case .turn(let steps):
            guard let action = action(of: control), action.reading != .press, mayAct else { return }
            move(by: Double(steps))
        }
    }

    /// A lock screen's keyboard does nothing in Yap, and neither does a pedal, but for going quiet.
    private var mayAct: Bool { !isPaused && !actions.privacy().macLocked }

    private func perform(_ action: TriggerAction, _ press: Press) {
        // Going quiet always works. Listening again is not a shortcut's to decide in Yap, and a pedal
        // stepped on by accident is no better: it is done in the menu or the window.
        if action == .privacyMute { return actions.setPrivacyMute(true) }
        guard mayAct else { return }
        switch action {
        case .pushToTalk:
            guard talking == nil else { return }
            talking = press
            actions.pushToTalkDown()
        case .meeting:
            if actions.isRecordingMeeting() { actions.stopMeeting() } else { _ = actions.startMeeting() }
        case .mark: _ = actions.markMoment()
        case .catchUp: actions.openQuickCatchUp()
        case .back: move(by: -5)
        case .forward: move(by: 5)
        case .privacyMute, .jog, .scrub: break
        }
    }

    private func move(by seconds: Double) {
        if let step = jog.add(seconds, at: now()) { _ = actions.jogPlayback(step) }
        guard !isJogWaiting, let wait = jog.wait(at: now()) else { return }
        isJogWaiting = true
        after(max(wait, 0.01)) { [weak self] in
            guard let self else { return }
            self.isJogWaiting = false
            if self.mayAct { self.move(by: 0) } else { self.jog.reset() }
        }
    }

    /// Unplugged, switched off or out of range: a pedal that was down is not any more.
    func deviceGone(_ device: TriggerDevice) {
        pressed = pressed.filter { $0.device != device }
        if talking?.device == device { release() }
    }

    func releaseAll() {
        pressed.removeAll()
        jog.reset()
        release()
    }

    private func release() {
        guard talking != nil else { return }
        talking = nil
        actions.pushToTalkUp()
    }
}

/// The keys of pedals that type, as `HotkeyMonitor` sees them go by. Main thread, inside the event
/// tap: what a key does is done after it returns.
final class HotkeyTriggerKeys {
    static let shared = HotkeyTriggerKeys()

    private var specs: [(control: TriggerControl, spec: HotkeySpec)] = []
    private var held: (control: TriggerControl, keyCode: Int64)?
    private var wasSeenDown = false
    private var timer: Timer?
    var onEvent: ((TriggerEvent, TriggerControl) -> Void)?
    /// Whether the key is down on any keyboard now.
    var isDown: (Int64) -> Bool = { code in
        let key = CGKeyCode(code)
        return CGEventSource.keyState(.hidSystemState, key: key) || CGEventSource.keyState(.combinedSessionState, key: key)
    }

    func update(_ bindings: [TriggerBinding]) {
        specs = bindings.compactMap { binding in
            guard case .key(let text) = binding.control else { return nil }
            return TriggerControl.usableKey(text).map { (binding.control, $0) }
        }
        if let held, !specs.contains(where: { $0.control == held.control }) { releaseHeld() }
    }

    /// True when the key is a trigger's and goes no further.
    /// `taken` is only asked for when it is one: this sees every key that is pressed.
    func handle(
        isDown: Bool, keyCode: Int64, flags: CGEventFlags, isRepeat: Bool, taken: @autoclosure () -> [HotkeySpec]
    ) -> Bool {
        if let held, held.keyCode == keyCode {
            if !isDown { releaseHeld() }
            return true
        }
        guard isDown, !specs.isEmpty,
              let match = specs.first(where: { $0.spec.keyCode == keyCode && $0.spec.modifiersMatch(flags) }),
              !taken().contains(where: { $0.samePhysicalKeys(as: match.spec) })
        else { return false }
        guard !isRepeat else { return true }
        releaseHeld()
        held = (match.control, keyCode)
        send(.down, match.control)
        watch()
        return true
    }

    /// A pedal pulled out while it is down may never say that it came up.
    private func watch() {
        wasSeenDown = false
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkHeld() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Only believed of a key that was once seen down: one another program types never is.
    func checkHeld() {
        guard let held else { return }
        if isDown(held.keyCode) { wasSeenDown = true } else if wasSeenDown { releaseHeld() }
    }

    func releaseWhatIsUp() {
        if let held, !isDown(held.keyCode) { releaseHeld() }
    }

    func releaseHeld() {
        timer?.invalidate()
        timer = nil
        guard let held else { return }
        self.held = nil
        send(.up, held.control)
    }

    private func send(_ event: TriggerEvent, _ control: TriggerControl) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event, control) }
    }
}
