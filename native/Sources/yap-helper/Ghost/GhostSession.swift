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
    static let explanation = "Nearby Yap devices that notice it stop recording Ambient and meetings while you are around, and drop their last 20 seconds. They learn that somebody nearby asked, not who. Other recorders and older versions of Yap don’t. Your own paired devices carry on."
    static let ambientPaused = "Ambient paused — Ghost Mode active nearby"
    static let meetingPaused = "Meeting paused — Ghost Mode active nearby"

    static let waiting = "Waiting for Bluetooth"
    static let unheard = "On, but nobody nearby is told"

    /// Only says that it is announcing while it is.
    static func status(
        _ state: GhostState, reach: GhostReach = .ready, at now: Date, time: (Date) -> String
    ) -> String {
        guard state.isOn(at: now) else { return "Off" }
        switch reach {
        case .ready: return state.expiresAt.map { "\(announcing) until \(time($0))" } ?? announcing
        case .unknown: return waiting
        case .off, .denied, .unsupported: return unheard
        }
    }

    /// What is in the way, for the line under the switch. Nil when nothing is.
    static func obstacle(_ reach: GhostReach) -> String? {
        switch reach {
        case .off: return "Bluetooth is off. Turn it on so that nearby Yap devices and this one notice each other."
        case .denied: return "Yap can’t use Bluetooth. Allow it so that nearby Yap devices and this one notice each other."
        case .unknown, .ready, .unsupported: return nil
        }
    }
}

// MARK: - The Transport

enum GhostSignal: Equatable, Sendable {
    case sighted(UUID, rssi: Int)
    /// The frame a beacon served, or nil when it could not be read.
    case read(UUID, Data?)
}

/// Whether anybody can be reached.
enum GhostReach: Equatable, Sendable, CaseIterable {
    /// Not known yet: the user has not been asked, or Bluetooth has not said.
    case unknown
    case ready
    /// Bluetooth is turned off.
    case off
    /// Yap may not use it.
    case denied
    /// There is no radio at all, and Ghost Mode is not offered.
    case unsupported

    /// Somebody could still be noticed while something is being recorded: Bluetooth may be turned on
    /// at any moment.
    var mayNotice: Bool { self != .denied && self != .unsupported }
}

@MainActor
protocol GhostTransport: AnyObject {
    /// Ghost Mode can only be turned on, and only says that it is announcing, while this is `.ready`.
    var reach: GhostReach { get }
    /// `reach` may be another now.
    var onAvailabilityChange: (() -> Void)? { get set }
    var onSignal: ((GhostSignal) -> Void)? { get set }
    /// `serve` makes one frame, and is called again for every one that is read or written: no
    /// two readers get the same. Nil stops announcing.
    func announce(_ serve: (@MainActor () -> Data)?)
    func listen(_ isListening: Bool)
    /// The user has yet to be asked whether Yap may use Bluetooth. The system can only do that while
    /// Yap is in front.
    var needsAsking: Bool { get }
    /// Find out what `reach` is. Unless `isAsking`, the user is not asked for anything.
    func prepare(isAsking: Bool)
    /// This beacon is the user's own: it need not be read again for a while.
    func rest(_ source: UUID)
    /// The app came to the front, or Privacy Lock was switched: look again at what may be done.
    func refresh()
}

extension GhostTransport {
    var isAvailable: Bool { reach == .ready }
}

/// A transport that reaches as far as the test it is in, or the other fake ones it is told of.
@MainActor
final class GhostFakeTransport: GhostTransport {
    var reach = GhostReach.ready { didSet { onAvailabilityChange?() } }
    var isAvailable: Bool {
        get { reach == .ready }
        set { reach = newValue ? .ready : .off }
    }
    var onAvailabilityChange: (() -> Void)?
    var onSignal: ((GhostSignal) -> Void)?
    private(set) var isListening = false
    private(set) var serve: (@MainActor () -> Data)?
    var needsAsking = false
    /// Whether the user was to be asked, each time somebody wanted to know.
    private(set) var asked: [Bool] = []
    private(set) var rested: [UUID] = []
    private(set) var refreshes = 0
    /// What this device is called by the ones it comes near.
    let address = UUID()

    init() {}

    var isAnnouncing: Bool { serve != nil }

    func announce(_ serve: (@MainActor () -> Data)?) { self.serve = serve }
    func listen(_ isListening: Bool) { self.isListening = isListening }
    func prepare(isAsking: Bool) { asked.append(isAsking) }
    func rest(_ source: UUID) { rested.append(source) }
    func refresh() { refreshes += 1 }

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
    /// How long it may take the user, and Bluetooth, to answer. After that it is not turned on any more.
    static let askLimit: TimeInterval = 60

    private(set) var state: GhostState
    var onChange: (() -> Void)?
    private var endsServingAt: Date?
    /// It was turned on before it was known whether anybody can be reached.
    private var wanted: (duration: GhostDuration, until: Date)?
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
        transport?.onAvailabilityChange = { [weak self] in self?.reachChanged() }
        restore(stored)
    }

    /// Goes on with what was saved, unless it is on already. Also called when that could not be read
    /// at first.
    func restore(_ stored: GhostState?) {
        guard !state.active, let stored, stored.active else { return }
        if stored.isOn(at: now()) {
            state = stored
            announce()
            onChange?()
        } else {
            save(state)
        }
    }

    var reach: GhostReach { transport?.reach ?? .unsupported }
    /// It can be turned on: somebody could hear it.
    var isAvailable: Bool { reach == .ready }
    /// It was turned on, and goes on once Bluetooth has said that it can.
    var isTurningOn: Bool { wanted != nil }
    var isOn: Bool { state.isOn(at: now()) }
    var isAnnouncing: Bool { isOn && isAvailable }

    /// Returns whether it is on. It is not without a transport: that would be a promise nobody
    /// around was told of. While it is not known yet, that is found out first (`isTurningOn`).
    @discardableResult
    func turnOn(for duration: GhostDuration) -> Bool {
        wanted = nil
        // On already, it only ends at another time, whether or not anybody can be reached right now.
        guard isAvailable || isOn else {
            guard reach == .unknown else { return false }
            wanted = (duration, now().addingTimeInterval(Self.askLimit))
            transport?.prepare(isAsking: true)
            if isTurningOn { onChange?() }
            return isOn
        }
        let start = now()
        endsServingAt = nil
        change(to: GhostState(active: true, expiresAt: duration.seconds.map(start.addingTimeInterval)))
        announce()
        return true
    }

    func turnOff() {
        let wasTurningOn = isTurningOn
        wanted = nil
        guard state.active else {
            if wasTurningOn { onChange?() }
            return
        }
        endsServingAt = now().addingTimeInterval(Self.endingServe)
        change(to: GhostState())
    }

    /// Called whenever `nextDeadline` has come.
    func tick() {
        let now = now()
        if let wanted, wanted.until <= now {
            self.wanted = nil
            onChange?()
        }
        if state.active, !state.isOn(at: now) { turnOff() }
        if let ends = endsServingAt, ends <= now {
            endsServingAt = nil
            transport?.announce(nil)
        }
    }

    var nextDeadline: Date? {
        [state.active ? state.expiresAt : nil, endsServingAt, wanted?.until].compactMap { $0 }.min()
    }

    private func reachChanged() {
        if let wanted, reach != .unknown {
            self.wanted = nil
            // Not one that was given up on, or that Bluetooth cannot do.
            if wanted.until > now(), turnOn(for: wanted.duration) { return }
        }
        onChange?()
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
            // An iPhone that was asleep had no tick, and is only woken for this.
            self.tick()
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
            let reading = reading(data)
            if reading == .own { transport?.rest(source) }
            apply(engine.read(source, reading, at: now()))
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
