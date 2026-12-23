import Foundation

/// Pedals, clickers, decks and MIDI controllers: what is bound, and who listens for it. Main thread.
///
/// Nobody listens until something is bound. A control is chosen by pressing it, and only then, for
/// as long as `learningTime`, is a device read that nothing is bound on yet.
final class HardwareTriggers: ObservableObject {
    static let shared = HardwareTriggers()

    enum Kind: Equatable, Sendable { case hid, midi }

    static let learningTime: TimeInterval = 15

    @Published private(set) var learning: Kind?

    let hid = HIDTriggerSource()
    let midi = MIDITriggerSource()
    private let keys = HotkeyTriggerKeys.shared
    private(set) var engine: TriggerEngine?
    private var settings = MacCaptureHardwareConfig()
    private var isPaused = false
    private var learner = TriggerLearner()
    private var learned: ((TriggerControl, String) -> Void)?
    private var learningEnd: DispatchWorkItem?

    /// Who has to listen for these settings.
    struct Listeners: Equatable {
        var hid: [TriggerControl.HIDControl: TriggerReading] = [:]
        var midi: [TriggerControl.MIDIControl: TriggerReading] = [:]

        init(_ settings: MacCaptureHardwareConfig, isPaused: Bool) {
            guard !isPaused else { return }
            for binding in settings.triggers {
                switch binding.control {
                case .key: break
                case .hid(let control): if settings.hidDevices { hid[control] = binding.action.reading }
                case .midi(let control): midi[control] = binding.action.reading
                }
            }
        }
    }

    func start(_ actions: MacSystemActions) {
        let engine = TriggerEngine(actions)
        self.engine = engine
        let heard: (TriggerEvent, TriggerControl, TriggerDevice, String) -> Void = { [weak self] event, control, device, name in
            self?.heard(event, control, on: device, named: name)
        }
        hid.onEvent = heard
        midi.onEvent = heard
        hid.onGone = { [weak engine] in engine?.deviceGone($0) }
        midi.onGone = { [weak engine] in engine?.deviceGone($0) }
        keys.onEvent = { [weak engine] event, control in engine?.handle(event, control, on: .keyboard) }
    }

    func apply(_ settings: MacCaptureHardwareConfig, isPaused: Bool) {
        self.settings = settings
        self.isPaused = isPaused
        guard let engine else { return }
        engine.update(settings.triggers, isPaused: isPaused)
        keys.update(isPaused ? [] : settings.triggers)
        if isPaused || (learning == .hid && !settings.hidDevices) { return endLearning() }
        listen()
    }

    private func listen() {
        guard engine != nil else { return }
        let listeners = Listeners(settings, isPaused: isPaused)
        // Made anew for a change: whatever was held on it is let go of.
        let isLearningHID = learning == .hid && settings.hidDevices
        if isLearningHID || !listeners.hid.isEmpty {
            hid.run(listeners.hid, keyboards: settings.hidKeyboards, learning: isLearningHID)
        } else {
            hid.stop()
        }
        midi.run(listeners.midi, learning: learning == .midi)
    }

    private func heard(_ event: TriggerEvent, _ control: TriggerControl, on device: TriggerDevice, named name: String) {
        guard learning != nil else {
            engine?.handle(event, control, on: device)
            return
        }
        guard let chosen = learner.heard(event, control) else { return }
        let then = learned
        endLearning()
        then?(chosen, name)
    }

    /// The next control pressed and let go of on such a device is handed to `then`.
    func learn(_ kind: Kind, then: @escaping (TriggerControl, _ device: String) -> Void) {
        guard engine != nil, !isPaused, kind == .midi || settings.hidDevices else { return }
        endLearning()
        engine?.releaseAll()
        learner = TriggerLearner()
        learned = then
        learning = kind
        listen()
        let end = DispatchWorkItem { [weak self] in self?.endLearning() }
        learningEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.learningTime, execute: end)
    }

    func endLearning() {
        learningEnd?.cancel()
        learningEnd = nil
        learned = nil
        if learning != nil { learning = nil }
        listen()
    }

    /// The screen is locked, or asleep: nobody is at the pedal.
    func letGo() {
        keys.releaseHeld()
        engine?.releaseAll()
        if learning != nil { endLearning() }
    }

    func shutdown() {
        keys.update([])
        endLearning()
        hid.stop()
        midi.stop()
        engine?.releaseAll()
        engine = nil
        keys.onEvent = nil
    }
}
