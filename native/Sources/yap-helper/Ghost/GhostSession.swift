import Foundation

// Both halves of Ghost Mode with everything around them left out: a sender that announces it, a
// receiver that stops recording for it, and the transport between the two, which is Bluetooth in
// the app and `GhostFakeTransport` in a test. Neither writes to a log: what happened nearby
// is not to be found in one.

// MARK: - What Is Kept

/// How long Ghost Mode stays on.
enum GhostDuration: String, CaseIterable, Identifiable, Sendable {
    case oneHour
    case twoHours
    case untilOff

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .oneHour: return 60 * 60
        case .twoHours: return 2 * 60 * 60
        case .untilOff: return nil
        }
    }

    var label: String {
        switch self {
        case .oneHour: return "1 hr"
        case .twoHours: return "2 hrs"
        case .untilOff: return "Until off"
        }
    }
}

/// All that is ever saved of Ghost Mode. No key, no frame, and nothing about anybody nearby.
struct GhostState: Codable, Equatable, Sendable {
    var active: Bool
    /// Nil is until it is turned off.
    var expiresAt: Date?

    init(active: Bool = false, expiresAt: Date? = nil) {
        self.active = active
        self.expiresAt = expiresAt
    }

    func isOn(at now: Date) -> Bool {
        active && (expiresAt.map { $0 > now } ?? true)
    }
}

/// What Ghost Mode says. Never who, and never how many.
enum GhostCopy {
    static let title = "Ghost Mode"
    static let announcing = "Announcing to nearby Yap devices"
    static let lockedReach = "Reach is reduced while this iPhone is locked."
    static let explanation = "Nearby Yap devices that notice it stop recording Ambient and meetings while you are around, and drop their last 20 seconds. Other recorders and older versions of Yap don’t. Your own paired devices carry on."
    static let ambientPaused = "Ambient paused — Ghost Mode active nearby"
    static let meetingPaused = "Meeting paused — Ghost Mode active nearby"

    static func status(_ state: GhostState, at now: Date, time: (Date) -> String) -> String {
        guard state.isOn(at: now) else { return "Off" }
        return state.expiresAt.map { "\(announcing) until \(time($0))" } ?? announcing
    }
}

// MARK: - The Transport

enum GhostSignal: Equatable, Sendable {
    case sighted(UUID, rssi: Int)
    /// The frame a beacon served, or nil when it could not be read.
    case read(UUID, Data?)
}

@MainActor
protocol GhostTransport: AnyObject {
    /// Whether anybody can be reached at all: there is a radio, it is on, and Yap may use it.
    /// Ghost Mode is only offered, and only says that it is announcing, while this holds.
    var isAvailable: Bool { get }
    /// `isAvailable` may be another now.
    var onAvailabilityChange: (() -> Void)? { get set }
    var onSignal: ((GhostSignal) -> Void)? { get set }
    /// `serve` makes one frame, and is called again for every one that is read or written: none
    /// is ever used twice. Nil stops announcing.
    func announce(_ serve: (@MainActor () -> Data)?)
    func listen(_ isListening: Bool)
}

/// A transport that reaches as far as the test it is in, or the other fake ones it is told of.
@MainActor
final class GhostFakeTransport: GhostTransport {
    var isAvailable = true { didSet { onAvailabilityChange?() } }
    var onAvailabilityChange: (() -> Void)?
    var onSignal: ((GhostSignal) -> Void)?
    private(set) var isListening = false
    private(set) var serve: (@MainActor () -> Data)?
    /// What this device is called by the ones it comes near.
    let address = UUID()

    init() {}

    var isAnnouncing: Bool { serve != nil }

    func announce(_ serve: (@MainActor () -> Data)?) { self.serve = serve }
    func listen(_ isListening: Bool) { self.isListening = isListening }

    /// `other` comes near, and its frame is read if `reads`.
    func meet(_ other: GhostFakeTransport, rssi: Int = -50, reads: Bool = true) {
        guard isListening, let serve = other.serve else { return }
        onSignal?(.sighted(other.address, rssi: rssi))
        if reads { onSignal?(.read(other.address, serve())) }
    }
}

// MARK: - The Sender

/// Ghost Mode on this device: on, off, and off by itself.
@MainActor
final class GhostSession {
    /// Frames that say "ending" are served this long after it was turned off, so that whoever is
    /// near hears of it and need not wait until it has not been seen for a while.
    static let endingServe: TimeInterval = 12

    private(set) var state: GhostState
    var onChange: (() -> Void)?
    private var endsServingAt: Date?
    private let transport: GhostTransport?
    private let keyring: @MainActor () -> GhostKeyring
    private let save: @MainActor (GhostState) -> Void
    private let now: @MainActor () -> Date

    /// - Parameter stored: what was saved last. One that has run out meanwhile is not on.
    init(
        stored: GhostState?, transport: GhostTransport?,
        keyring: @escaping @MainActor () -> GhostKeyring,
        save: @escaping @MainActor (GhostState) -> Void,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.transport = transport
        self.keyring = keyring
        self.save = save
        self.now = now
        state = GhostState()
        transport?.onAvailabilityChange = { [weak self] in self?.onChange?() }
        guard let stored, stored.active else { return }
        if stored.isOn(at: now()) {
            state = stored
            announce()
        } else {
            save(state)
        }
    }

    /// It can be turned on: somebody could hear it.
    var isAvailable: Bool { transport?.isAvailable == true }
    var isOn: Bool { state.isOn(at: now()) }
    var isAnnouncing: Bool { isOn && isAvailable }

    /// Returns whether it is on. It is not without a transport: that would be a promise nobody
    /// around was told of.
    @discardableResult
    func turnOn(for duration: GhostDuration) -> Bool {
        guard isAvailable else { return false }
        let start = now()
        change(to: GhostState(active: true, expiresAt: duration.seconds.map(start.addingTimeInterval)))
        endsServingAt = nil
        announce()
        return true
    }

    func turnOff() {
        guard state.active else { return }
        endsServingAt = now().addingTimeInterval(Self.endingServe)
        change(to: GhostState())
    }

    /// Called whenever `nextDeadline` has come.
    func tick() {
        let now = now()
        if state.active, !state.isOn(at: now) { turnOff() }
        if let ends = endsServingAt, ends <= now {
            endsServingAt = nil
            transport?.announce(nil)
        }
    }

    var nextDeadline: Date? {
        [state.active ? state.expiresAt : nil, endsServingAt].compactMap { $0 }.min()
    }

    private func change(to next: GhostState) {
        state = next
        save(next)
        onChange?()
    }

    private func announce() {
        transport?.announce { [weak self] in
            // Asked of the clock every time: it is over when it is, tick or no tick.
            guard let self else { return GhostKeyring(roots: []).frame(isActive: false).data }
            return self.keyring().frame(isActive: self.isOn).data
        }
    }
}

// MARK: - The Receiver

/// Shut while it is being found out whose beacon is near. What would read, send or keep something
/// that was heard waits here first, and then asks whether it still may.
@MainActor
final class GhostGate {
    private(set) var isHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {}

    func set(_ isHeld: Bool) {
        self.isHeld = isHeld
        guard !isHeld else { return }
        let resumed = waiting
        waiting = []
        for one in resumed { one.resume() }
    }

    /// Returns once nothing is held. That takes `GhostWindowEngine.holdLimit` at most, each time.
    func settled() async {
        while isHeld { await withCheckedContinuation { waiting.append($0) } }
    }
}

/// What this device is recording, as far as Ghost Mode has a hand in it. `dropWindow` is the
/// only thing here that takes anything away, and it takes it from this device's own recording:
/// nothing about a person can be reached from here.
@MainActor
protocol GhostCapture: AnyObject {
    /// Go on, in memory only: nothing is saved, shown or sent until one of the other three.
    func holdWindow()
    /// It was nothing. What was held goes on its way.
    func releaseWindow()
    /// Whatever was recorded from `cutoff` on goes, and nothing more is recorded.
    func dropWindow(from cutoff: Date)
    func endWindow()
}

/// Stops the recording while somebody nearby is in Ghost Mode.
@MainActor
final class GhostReceiver {
    /// Nothing is being recorded because of it. Only ever for the screen, and never kept.
    private(set) var isPaused = false
    var onChange: (() -> Void)?
    /// `nextDeadline` may be another one now.
    var onHeard: (() -> Void)?
    private var engine = GhostWindowEngine()
    private weak var capture: GhostCapture?
    private let transport: GhostTransport?
    private let keyring: @MainActor () -> GhostKeyring
    private let now: @MainActor () -> Date
    private var isListening = false

    init(
        transport: GhostTransport?, keyring: @escaping @MainActor () -> GhostKeyring,
        capture: GhostCapture, now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.transport = transport
        self.keyring = keyring
        self.capture = capture
        self.now = now
        transport?.onSignal = { [weak self] in self?.hear($0) }
    }

    var phase: GhostWindowEngine.Phase { engine.phase }
    var nextDeadline: Date? { engine.nextDeadline }

    /// Something is being recorded, or was to be if nobody were around. Nothing is listened for
    /// the rest of the time.
    func setCapturing(_ isCapturing: Bool) {
        guard isCapturing != isListening else { return }
        if !isCapturing { settleHold() }
        isListening = isCapturing
        transport?.listen(isCapturing)
        if !isCapturing { apply(engine.stop()) }
    }

    func hear(_ signal: GhostSignal) {
        guard isListening else { return }
        switch signal {
        case .sighted(let source, let rssi):
            apply(engine.sighted(source, rssi: rssi, at: now()))
        case .read(let source, let data):
            apply(engine.read(source, reading(data), at: now()))
        }
        onHeard?()
    }

    func tick() {
        apply(engine.tick(at: now()))
    }

    /// The recording is about to end and be saved: what is held is decided now.
    func settleHold() {
        apply(engine.settleHold(at: now()))
    }

    private func reading(_ data: Data?) -> GhostWindowEngine.Reading {
        guard let data, let frame = GhostFrame(data) else { return .unreadable }
        return keyring().recognises(frame) ? .own : .other(isActive: frame.isActive)
    }

    private func apply(_ effects: [GhostWindowEngine.Effect]) {
        for effect in effects {
            switch effect {
            case .hold:
                capture?.holdWindow()
            case .release:
                capture?.releaseWindow()
            case .open(let cutoff):
                isPaused = true
                capture?.dropWindow(from: cutoff)
                onChange?()
            case .close:
                isPaused = false
                capture?.endWindow()
                onChange?()
            }
        }
    }
}
