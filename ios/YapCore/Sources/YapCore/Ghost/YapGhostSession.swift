import Foundation

// Both halves of Ghost Mode with everything around them left out: a sender that announces it, a
// receiver that stops recording for it, and the transport between the two, which is Bluetooth in
// the app and `YapGhostFakeTransport` in a test. Neither writes to a log: what happened nearby
// is not to be found in one.

// MARK: - What Is Kept

/// How long Ghost Mode stays on.
public enum YapGhostDuration: String, CaseIterable, Identifiable, Sendable {
    case oneHour
    case twoHours
    case untilOff

    public var id: String { rawValue }

    public var seconds: TimeInterval? {
        switch self {
        case .oneHour: return 60 * 60
        case .twoHours: return 2 * 60 * 60
        case .untilOff: return nil
        }
    }

    public var label: String {
        switch self {
        case .oneHour: return "1 hr"
        case .twoHours: return "2 hrs"
        case .untilOff: return "Until off"
        }
    }
}

/// All that is ever saved of Ghost Mode. No key, no frame, and nothing about anybody nearby.
public struct YapGhostState: Codable, Equatable, Sendable {
    public var active: Bool
    /// Nil is until it is turned off.
    public var expiresAt: Date?

    public init(active: Bool = false, expiresAt: Date? = nil) {
        self.active = active
        self.expiresAt = expiresAt
    }

    public func isOn(at now: Date) -> Bool {
        active && (expiresAt.map { $0 > now } ?? true)
    }
}

/// What Ghost Mode says. Never who, and never how many.
public enum YapGhostCopy {
    public static let title = "Ghost Mode"
    public static let announcing = "Announcing to nearby Yap devices"
    public static let lockedReach = "Reach is reduced while this iPhone is locked."
    public static let explanation = "Nearby Yap devices that notice it stop recording Ambient and meetings while you are around, and drop their last 20 seconds. Other recorders and older versions of Yap don’t. Your own paired devices carry on."
    public static let ambientPaused = "Ambient paused — Ghost Mode active nearby"
    public static let meetingPaused = "Meeting paused — Ghost Mode active nearby"

    public static func status(_ state: YapGhostState, at now: Date, time: (Date) -> String) -> String {
        guard state.isOn(at: now) else { return "Off" }
        return state.expiresAt.map { "\(announcing) until \(time($0))" } ?? announcing
    }
}

// MARK: - The Transport

public enum YapGhostSignal: Equatable, Sendable {
    case sighted(UUID, rssi: Int)
    /// The frame a beacon served, or nil when it could not be read.
    case read(UUID, Data?)
}

@MainActor
public protocol YapGhostTransport: AnyObject {
    /// Whether anybody can be reached at all: there is a radio, it is on, and Yap may use it.
    /// Ghost Mode is only offered, and only says that it is announcing, while this holds.
    var isAvailable: Bool { get }
    /// `isAvailable` may be another now.
    var onAvailabilityChange: (() -> Void)? { get set }
    var onSignal: ((YapGhostSignal) -> Void)? { get set }
    /// `serve` makes one frame, and is called again for every one that is read or written: none
    /// is ever used twice. Nil stops announcing.
    func announce(_ serve: (@MainActor () -> Data)?)
    func listen(_ isListening: Bool)
}

/// A transport that reaches as far as the test it is in, or the other fake ones it is told of.
@MainActor
public final class YapGhostFakeTransport: YapGhostTransport {
    public var isAvailable = true { didSet { onAvailabilityChange?() } }
    public var onAvailabilityChange: (() -> Void)?
    public var onSignal: ((YapGhostSignal) -> Void)?
    public private(set) var isListening = false
    public private(set) var serve: (@MainActor () -> Data)?
    /// What this device is called by the ones it comes near.
    public let address = UUID()

    public init() {}

    public var isAnnouncing: Bool { serve != nil }

    public func announce(_ serve: (@MainActor () -> Data)?) { self.serve = serve }
    public func listen(_ isListening: Bool) { self.isListening = isListening }

    /// `other` comes near, and its frame is read if `reads`.
    public func meet(_ other: YapGhostFakeTransport, rssi: Int = -50, reads: Bool = true) {
        guard isListening, let serve = other.serve else { return }
        onSignal?(.sighted(other.address, rssi: rssi))
        if reads { onSignal?(.read(other.address, serve())) }
    }
}

// MARK: - The Sender

/// Ghost Mode on this device: on, off, and off by itself.
@MainActor
public final class YapGhostSession {
    /// Frames that say "ending" are served this long after it was turned off, so that whoever is
    /// near hears of it and need not wait until it has not been seen for a while.
    public static let endingServe: TimeInterval = 12

    public private(set) var state: YapGhostState
    public var onChange: (() -> Void)?
    private var endsServingAt: Date?
    private let transport: YapGhostTransport?
    private let keyring: @MainActor () -> YapGhostKeyring
    private let save: @MainActor (YapGhostState) -> Void
    private let now: @MainActor () -> Date

    /// - Parameter stored: what was saved last. One that has run out meanwhile is not on.
    public init(
        stored: YapGhostState?, transport: YapGhostTransport?,
        keyring: @escaping @MainActor () -> YapGhostKeyring,
        save: @escaping @MainActor (YapGhostState) -> Void,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.transport = transport
        self.keyring = keyring
        self.save = save
        self.now = now
        state = YapGhostState()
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
    public var isAvailable: Bool { transport?.isAvailable == true }
    public var isOn: Bool { state.isOn(at: now()) }
    public var isAnnouncing: Bool { isOn && isAvailable }

    /// Returns whether it is on. It is not without a transport: that would be a promise nobody
    /// around was told of.
    @discardableResult
    public func turnOn(for duration: YapGhostDuration) -> Bool {
        guard isAvailable else { return false }
        let start = now()
        change(to: YapGhostState(active: true, expiresAt: duration.seconds.map(start.addingTimeInterval)))
        endsServingAt = nil
        announce()
        return true
    }

    public func turnOff() {
        guard state.active else { return }
        endsServingAt = now().addingTimeInterval(Self.endingServe)
        change(to: YapGhostState())
    }

    /// Called whenever `nextDeadline` has come.
    public func tick() {
        let now = now()
        if state.active, !state.isOn(at: now) { turnOff() }
        if let ends = endsServingAt, ends <= now {
            endsServingAt = nil
            transport?.announce(nil)
        }
    }

    public var nextDeadline: Date? {
        [state.active ? state.expiresAt : nil, endsServingAt].compactMap { $0 }.min()
    }

    private func change(to next: YapGhostState) {
        state = next
        save(next)
        onChange?()
    }

    private func announce() {
        transport?.announce { [weak self] in
            // Asked of the clock every time: it is over when it is, tick or no tick.
            guard let self else { return YapGhostKeyring(roots: []).frame(isActive: false).data }
            return self.keyring().frame(isActive: self.isOn).data
        }
    }
}

// MARK: - The Receiver

/// Shut while it is being found out whose beacon is near. What would read, send or keep something
/// that was heard waits here first, and then asks whether it still may.
@MainActor
public final class YapGhostGate {
    public private(set) var isHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func set(_ isHeld: Bool) {
        self.isHeld = isHeld
        guard !isHeld else { return }
        let resumed = waiting
        waiting = []
        for one in resumed { one.resume() }
    }

    /// Returns once nothing is held. That takes `YapGhostWindowEngine.holdLimit` at most, each time.
    public func settled() async {
        while isHeld { await withCheckedContinuation { waiting.append($0) } }
    }
}

/// What this device is recording, as far as Ghost Mode has a hand in it. `dropWindow` is the
/// only thing here that takes anything away, and it takes it from this device's own recording:
/// nothing about a person can be reached from here.
@MainActor
public protocol YapGhostCapture: AnyObject {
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
public final class YapGhostReceiver {
    /// Nothing is being recorded because of it. Only ever for the screen, and never kept.
    public private(set) var isPaused = false
    public var onChange: (() -> Void)?
    /// `nextDeadline` may be another one now.
    public var onHeard: (() -> Void)?
    private var engine = YapGhostWindowEngine()
    private weak var capture: YapGhostCapture?
    private let transport: YapGhostTransport?
    private let keyring: @MainActor () -> YapGhostKeyring
    private let now: @MainActor () -> Date
    private var isListening = false

    public init(
        transport: YapGhostTransport?, keyring: @escaping @MainActor () -> YapGhostKeyring,
        capture: YapGhostCapture, now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.transport = transport
        self.keyring = keyring
        self.capture = capture
        self.now = now
        transport?.onSignal = { [weak self] in self?.hear($0) }
    }

    public var phase: YapGhostWindowEngine.Phase { engine.phase }
    public var nextDeadline: Date? { engine.nextDeadline }

    /// Something is being recorded, or was to be if nobody were around. Nothing is listened for
    /// the rest of the time.
    public func setCapturing(_ isCapturing: Bool) {
        guard isCapturing != isListening else { return }
        if !isCapturing { settleHold() }
        isListening = isCapturing
        transport?.listen(isCapturing)
        if !isCapturing { apply(engine.stop()) }
    }

    public func hear(_ signal: YapGhostSignal) {
        guard isListening else { return }
        switch signal {
        case .sighted(let source, let rssi):
            apply(engine.sighted(source, rssi: rssi, at: now()))
        case .read(let source, let data):
            apply(engine.read(source, reading(data), at: now()))
        }
        onHeard?()
    }

    public func tick() {
        apply(engine.tick(at: now()))
    }

    /// The recording is about to end and be saved: what is held is decided now.
    public func settleHold() {
        apply(engine.settleHold(at: now()))
    }

    private func reading(_ data: Data?) -> YapGhostWindowEngine.Reading {
        guard let data, let frame = YapGhostFrame(data) else { return .unreadable }
        return keyring().recognises(frame) ? .own : .other(isActive: frame.isActive)
    }

    private func apply(_ effects: [YapGhostWindowEngine.Effect]) {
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
