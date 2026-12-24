import UIKit
import YapCore

/// Lane C, Sensors: Murmur and Backbeat, as far as the keyboard goes.
///
/// The keyboard has neither the microphone nor the motion sensors. While it is up in a field where
/// one of the two may be used it asks Yap to listen, every other second, and stops asking when the
/// field, the keyboard or Privacy Lock says so. Yap then stops by itself, also when this keyboard is
/// ended without a word (`YapSensorLease`).
@MainActor
final class YapSensorLane: YapSilentLane {
    private unowned let host: YapSilentTypingCoordinator
    private let backbeat = YapBackbeatSensor()
    private let lease = YapSensorChannel(.lease)
    private var murmur: YapSensorChannel?

    /// A number for the field, made up anew for each: words for another are not taken.
    private var field = UInt32.random(in: 1...UInt32.max)
    private var asked: YapSensorLease.Wants = []
    /// Goes on while the keyboard is up in this field, also when nothing may be asked for just now:
    /// Privacy Lock may go off, or on, without a word to the keyboard.
    private var renewal: Task<Void, Never>?
    /// Until when the iPhone is at the ear, unless Yap says so again.
    private var atEarUntil: TimeInterval?
    private var touchedAt: TimeInterval = -.infinity
    /// A finger was on the keys in this field, so this is the keyboard that is up. iOS keeps one that
    /// went for a while, and its settings are still read: it must not take the taps as well.
    private var wasTouched = false
    /// A finger was typing when the iPhone was taken for being at the ear: not before this again.
    private var murmurRefusedUntil: TimeInterval = -.infinity

    /// Typed on this shortly before, the iPhone is in front of the user and not at the ear.
    private static let typingEvidence: TimeInterval = 0.6

    let actions: Set<YapGestureAction> = []

    init(host: YapSilentTypingCoordinator) {
        self.host = host
        backbeat.onTap = { [weak self] in
            guard let self, !self.isAtEar, self.host.session?.voicePhase.isCapturing != true,
                  YapSensorLease.wants(allowedBy: self.host.gate).contains(.backbeat) else { return }
            self.host.typeSpace()
        }
    }

    deinit { renewal?.cancel() }

    private var isAtEar: Bool { atEarUntil.map { YapKeyboardTypingSession.now() < $0 } ?? false }

    // MARK: - From the Keyboard

    /// The deck asks for each finger that lands, before it does anything with it, and at no other
    /// time. That is also how Backbeat knows of the finger. Nothing is noted in a field that is
    /// closed to the lane: `forget()` was called for it.
    var ignoresTouches: Bool {
        guard renewal != nil else { return false }
        if isAtEar { return true }
        // Yap went without a word. The keys are the user's again, and so is Burst.
        if atEarUntil != nil { lowered() }
        touchedAt = YapKeyboardTypingSession.now()
        backbeat.touched(at: touchedAt)
        if !wasTouched {
            wasTouched = true
            // After the key: what may be asked for is read from a file.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wasTouched, self.renewal != nil else { return }
                self.ask(under: self.host.gate)
            }
        }
        return false
    }

    /// Not for the text, which is not looked at: this is the first word of a field that is open to the
    /// lane, and one that does not come once the keyboard is gone.
    var watchesText: Bool {
        guard renewal == nil, let silent = host.session?.settings.customization.silent else { return false }
        return silent.backbeat || silent.murmur
    }

    func textDidChange(in context: YapSilentContext) {
        // The sandbox in Yap shows a keyboard, and is none.
        guard renewal == nil, !host.isSandbox, host.store != nil else { return }
        renewal = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(YapSensorLease.renewal))
                guard !Task.isCancelled else { return }
                self?.renew()
            }
        }
        ask(under: context.gate)
    }

    /// Asked for whenever what may be done has changed. There are no words to protect.
    func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)? {
        if renewal != nil { ask(under: gate) }
        return nil
    }

    func reload() {
        if renewal != nil { ask(under: host.gate) }
    }

    func forget() {
        renewal?.cancel()
        renewal = nil
        if !asked.isEmpty { stopAsking() }
        field = UInt32.random(in: 1...UInt32.max)
        murmurRefusedUntil = -.infinity
        touchedAt = -.infinity
        wasTouched = false
    }

    // MARK: - Asking Yap

    private func ask(under gate: YapSilentGate) {
        var wants = YapSensorLease.wants(allowedBy: gate)
        if !wasTouched { wants.remove(.backbeat) }
        // With Burst on, the user is typing. Yap does not listen then, and is asked again after it.
        if YapKeyboardTypingSession.now() < murmurRefusedUntil || host.mode == .burst { wants.remove(.murmur) }
        guard !wants.isEmpty else {
            if !asked.isEmpty { stopAsking() }
            return
        }
        // Said again every other second by itself, and not for every letter.
        guard wants != asked else { return }
        asked = wants
        wants.contains(.backbeat) ? backbeat.start() : backbeat.stop()
        if wants.contains(.murmur) { listenForMurmur() } else { leaveMurmur() }
        say()
    }

    private func renew() {
        ask(under: host.gate)
        if !asked.isEmpty { say() }
    }

    private func say() {
        lease.post(YapSensorLease(field: field, wants: asked, until: YapKeyboardTypingSession.now() + YapSensorLease.duration).rawValue)
    }

    private func stopAsking() {
        asked = []
        backbeat.stop()
        leaveMurmur()
        lease.post(0)
    }

    // MARK: - Murmur

    private func listenForMurmur() {
        guard murmur == nil else { return }
        // Words that are there already are for a field that is gone.
        handoff?.remove()
        let channel = YapSensorChannel(.murmur)
        channel.observe { [weak self] in self?.take(YapMurmurSignal($0, now: YapKeyboardTypingSession.now())) }
        murmur = channel
    }

    /// The field, the keyboard or Privacy Lock says so. Words that were not fetched stay nowhere.
    private func leaveMurmur() {
        if murmur != nil { handoff?.remove() }
        murmur = nil
        lowered()
    }

    private var handoff: YapMurmurHandoff? { host.store.map { YapMurmurHandoff(directory: $0.containerURL) } }

    private func lowered() {
        atEarUntil = nil
        if host.mode == .murmur { host.latch(nil) }
    }

    private func take(_ signal: YapMurmurSignal) {
        guard murmur != nil, signal.field == field else { return }
        // Burst was begun since Yap was asked. It is asked no more, and what it has or left goes.
        guard host.mode != .burst else { return ask(under: host.gate) }
        switch signal.phase {
        case .listening:
            let isNew = !isAtEar
            if isNew, YapKeyboardTypingSession.now() - touchedAt < Self.typingEvidence {
                // Asked for no more, Yap throws away what it has. It is asked again before long.
                murmurRefusedUntil = YapKeyboardTypingSession.now() + YapSensorLease.renewal
                ask(under: host.gate)
                return
            }
            atEarUntil = signal.until
            guard isNew else { return }
            host.latch(.murmur)
            host.session?.feedback.holdBegan()
        case .ready:
            lowered()
            fetch()
        case .none:
            lowered()
        }
    }

    /// The words wait behind Insert and Discard: they were heard, and not typed.
    private func fetch() {
        let gate = host.gate
        let isAllowed = YapSensorLease.wants(allowedBy: gate).contains(.murmur)
        // Taken away also when they may not be read. What was whispered before goes with them, if that is
        // for a lock that the keyboard had not heard of.
        guard let words = handoff?.take(for: field, isPrivacyLocked: !isAllowed) else { return host.gateMayHaveChanged() }
        // Reading them took a while: this asks for the lock once more.
        host.apply(YapSilentEdit(source: .murmur, with: words, commit: .staged))
    }
}
