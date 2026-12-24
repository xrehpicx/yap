import Foundation

// The transport of Ghost Mode over Bluetooth, but for Bluetooth itself: when to be on the air, what
// to look for, whom to read and how often. The app has the one file that talks to the system
// (`YapGhostBluetooth`), and does what it is told from here.
//
//   beacon   an advertisement with one service in it, which is the same for every device with Yap,
//            and nothing else: no name, no number, nothing that is about this one
//   frame    read from the beacon's one characteristic (`YapGhostFrame`). Made for that reading, and
//            never handed to anybody else. It does not fit in an advertisement, and an iPhone may put
//            nothing of its own in one
//   address  the system's, which changes it every quarter of an hour or so
//
// Privacy Lock is read anew before either half goes on the air, and one that cannot be read counts as
// on. While it is, nothing is kept of a device that has gone. It takes neither half off the air: that
// would have more recorded and not less, of the user, whom nobody would be asked to leave out, or of
// somebody nearby, whom this device would no longer notice.

// MARK: - The System's Side

/// What the user has said to Yap using Bluetooth.
public enum YapGhostRadioPermission: Equatable, Sendable, CaseIterable {
    case unasked, granted, refused
}

/// What the system says of its radio. The later one wins when its two halves differ.
public enum YapGhostRadioPower: Int, Equatable, Sendable, CaseIterable {
    case on, unknown, resetting, off, unauthorized, unsupported

    public static func both(_ a: Self, _ b: Self) -> Self { a.rawValue > b.rawValue ? a : b }
}

public enum YapGhostRadioEvent: Equatable, Sendable {
    case power(YapGhostRadioPower)
    /// Being on the air was asked for, and began or could not.
    case published(Bool)
    case sighted(UUID, rssi: Int)
    /// A beacon answered. Nil when it has no frame to read.
    case frame(UUID, Data?)
    /// It could not be reached, or was gone before it had answered.
    case lost(UUID)
}

/// Bluetooth, as far as Ghost Mode needs it. Does as it is told and decides nothing.
@MainActor
public protocol YapGhostRadioHardware: AnyObject {
    /// Known without asking the user.
    var permission: YapGhostRadioPermission { get }
    var onEvent: ((YapGhostRadioEvent) -> Void)? { get set }
    /// Somebody reads this device's frame, from the byte given on.
    var onRequest: ((_ reader: UUID, _ offset: Int) -> Data?)? { get set }
    /// Begins to use Bluetooth, for which the system asks the user when they have not been. Called
    /// again, it begins anew.
    func powerUp()
    func publish()
    func unpublish()
    /// Called again while it is scanning, it has every beacon reported once more.
    func scan()
    func stopScanning()
    func read(_ beacon: UUID)
    func cancel(_ beacon: UUID)
    /// Forgets every beacon but these.
    func keep(only beacons: Set<UUID>)
}

// MARK: - The Transport

@MainActor
public final class YapGhostRadio: YapGhostTransport {
    /// Often enough to hear that somebody's Ghost Mode is ending, which is said for
    /// `YapGhostSession.endingServe`.
    static let readAgainAfter: TimeInterval = 5
    /// One of the user's own.
    static let restFor: TimeInterval = 300
    /// A reading that takes longer comes to nothing.
    static let readLimit: TimeInterval = 4
    /// In the background a beacon is reported once and no more, however near it comes.
    static let scanAgainAfter: TimeInterval = 10
    /// How long somebody who has gone is looked for. Not under Privacy Lock: then it is no longer than
    /// what was heard of them counts (`YapGhostWindowEngine.sightingGrace`).
    static let memory: TimeInterval = 30
    static let readsAtOnce = 4
    static let beaconLimit = 64
    /// Going on the air takes the system a moment. Longer than this, it could not.
    static let publishLimit: TimeInterval = 10
    /// Whoever asks again sooner is given the one they have: making one takes work, and a stranger could
    /// have this device do nothing else.
    static let freshFrameAfter: TimeInterval = 0.25
    /// How long somebody may take over reading one frame, and how many may at once.
    private static let servingLimit: TimeInterval = 5
    private static let readerLimit = 16
    /// Failed that often in a row, a beacon has to wait for its next try.
    private static let triesInARow = 3

    private struct Beacon {
        var rssi: Int
        var lastSeen: TimeInterval
        /// When the reading under way began.
        var askedAt: TimeInterval?
        var readAt: TimeInterval?
        var notBefore: TimeInterval = 0
        var failures = 0
    }

    public private(set) var reach: YapGhostReach
    public var onAvailabilityChange: (() -> Void)?
    public var onSignal: ((YapGhostSignal) -> Void)?

    private let hardware: YapGhostRadioHardware
    private let isLocked: @MainActor () -> Bool
    private var memory = YapGhostRadio.memory
    /// Seconds that only ever go up.
    private let now: @MainActor () -> TimeInterval
    private var power = YapGhostRadioPower.unknown
    private var isPoweredUp = false
    private var serve: (@MainActor () -> Data)?
    private var isPublished = false
    private var couldNotPublish = false
    /// When the system was asked to go on the air, until it has answered.
    private var publishingSince: TimeInterval?
    /// How often in a row it could not, and when it is asked again.
    private var publishFailures = 0
    private var publishAgainAt: TimeInterval = 0
    private var isListening = false
    private var scannedAt: TimeInterval = 0
    private var beacons: [UUID: Beacon] = [:]
    private var served: [UUID: (frame: Data, at: TimeInterval)] = [:]
    private var clock: Task<Void, Never>?

    /// - Parameter isLocked: Privacy Lock as it is saved, and true when that cannot be read.
    public init(
        hardware: YapGhostRadioHardware, isLocked: @escaping @MainActor () -> Bool,
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.hardware = hardware
        self.isLocked = isLocked
        self.now = now
        reach = Self.reach(permission: hardware.permission, power: .unknown, couldNotPublish: false)
        hardware.onEvent = { [weak self] in self?.handle($0) }
        hardware.onRequest = { [weak self] in self?.answer($0, from: $1) }
        prepare(isAsking: false)
    }

    deinit { clock?.cancel() }

    static func reach(
        permission: YapGhostRadioPermission, power: YapGhostRadioPower, couldNotPublish: Bool
    ) -> YapGhostReach {
        switch (power, permission) {
        case (.unsupported, _): return .unsupported
        case (_, .refused): return .denied
        case (_, .unasked): return .unknown
        case (.unauthorized, .granted): return .denied
        case (.off, .granted): return .off
        case (.unknown, .granted), (.resetting, .granted): return .unknown
        case (.on, .granted): return couldNotPublish ? .unknown : .ready
        }
    }

    // MARK: What Is Asked Of It

    public var needsAsking: Bool { hardware.permission == .unasked && power != .unsupported }

    public func prepare(isAsking: Bool) {
        guard !isPoweredUp, hardware.permission == .granted || (isAsking && needsAsking) else { return }
        isPoweredUp = true
        hardware.powerUp()
    }

    public func refresh() {
        if isPoweredUp, power == .unauthorized, hardware.permission == .granted { isPoweredUp = false }
        prepare(isAsking: false)
        heedLock()
        updateReach()
    }

    /// Reads Privacy Lock anew. Who is near is still noted, or nothing would stop for them.
    private func heedLock() {
        memory = isLocked() ? 0 : Self.memory
        if memory == 0 { served = [:] }
        clearWhoeverHasGone()
    }

    private func clearWhoeverHasGone() {
        let now = now()
        beacons = beacons.filter {
            $0.value.askedAt != nil || now - $0.value.lastSeen < max(YapGhostWindowEngine.sightingGrace, memory)
        }
        hardware.keep(only: Set(beacons.keys))
    }

    public func announce(_ serve: (@MainActor () -> Data)?) {
        self.serve = serve
        served = [:]
        heedLock()
        publishOrNot()
        updateReach()
        updateClock()
    }

    public func listen(_ isListening: Bool) {
        guard isListening != self.isListening else { return }
        heedLock()
        self.isListening = isListening
        if !isListening { clearBeacons() }
        if power == .on { if isListening { scan() } else { hardware.stopScanning() } }
        updateClock()
    }

    public func rest(_ source: UUID) {
        beacons[source]?.notBefore = now() + Self.restFor
    }

    // MARK: What Comes Of It

    private func handle(_ event: YapGhostRadioEvent) {
        switch event {
        case .power(let next): powerChanged(to: next)
        case .published(let isOnTheAir):
            guard serve != nil, power == .on else { return }
            published(isOnTheAir)
        case .sighted(let beacon, let rssi): sighted(beacon, rssi: rssi)
        case .frame(let beacon, let data): answered(beacon, data)
        case .lost(let beacon): lost(beacon)
        }
    }

    private func powerChanged(to next: YapGhostRadioPower) {
        let wasOn = power == .on
        power = next
        if next == .on {
            guard !wasOn else { return }
            heedLock()
            // Also when there is nothing to announce: the system may have gone on with what a Yap that
            // is no longer running had begun.
            publishOrNot(isAnew: true)
            if isListening { scan() }
        } else {
            // All of it ended with the radio.
            clearPublishing()
            served = [:]
            clearBeacons()
        }
        updateReach()
        updateClock()
    }

    private func publishOrNot(isAnew: Bool = false) {
        guard power == .on else { return }
        if serve != nil {
            if isAnew || (!isPublished && publishingSince == nil) { publish() }
        } else {
            if isPublished || couldNotPublish || publishingSince != nil || isAnew { hardware.unpublish() }
            clearPublishing()
        }
    }

    /// The system may answer before this returns: what it had kept going is on the air already.
    private func publish() {
        isPublished = false
        publishingSince = now()
        hardware.publish()
    }

    private func published(_ isOnTheAir: Bool) {
        // It took too long, and was given up on already.
        guard isOnTheAir || publishingSince != nil || isPublished else { return }
        publishingSince = nil
        isPublished = isOnTheAir
        couldNotPublish = !isOnTheAir
        publishFailures = isOnTheAir ? 0 : publishFailures + 1
        publishAgainAt = now() + Self.publishAgain(after: publishFailures)
        updateReach()
        updateClock()
    }

    /// 2, 4 and 8 seconds, and 15 from then on.
    static func publishAgain(after failures: Int) -> TimeInterval {
        failures < 1 ? 0 : min(15, pow(2, Double(min(failures, 4))))
    }

    private func clearPublishing() {
        (isPublished, couldNotPublish) = (false, false)
        (publishingSince, publishFailures, publishAgainAt) = (nil, 0, 0)
    }

    private func publishIfDue(at now: TimeInterval) {
        guard serve != nil, power == .on, !isPublished else { return }
        if let since = publishingSince {
            if now - since >= Self.publishLimit { published(false) }
        } else if now >= publishAgainAt {
            publish()
        }
    }

    private func updateReach() {
        let next = Self.reach(permission: hardware.permission, power: power, couldNotPublish: couldNotPublish)
        guard next != reach else { return }
        reach = next
        onAvailabilityChange?()
    }

    /// A frame is read in one go or in a few: whoever began one gets the rest of the same.
    private func answer(_ reader: UUID, from offset: Int) -> Data? {
        let now = now()
        served = served.filter { now - $0.value.at < Self.servingLimit }
        guard offset > 0 else {
            guard offset == 0, let serve else { return nil }
            if let last = served[reader], now - last.at < Self.freshFrameAfter { return last.frame }
            let frame = serve()
            if served[reader] == nil, served.count >= Self.readerLimit,
               let oldest = served.min(by: { $0.value.at < $1.value.at }) { served[oldest.key] = nil }
            served[reader] = (frame, now)
            return frame
        }
        guard let frame = served[reader]?.frame, offset <= frame.count else { return nil }
        return Data(frame.dropFirst(offset))
    }

    // MARK: Looking

    private func scan() {
        scannedAt = now()
        hardware.scan()
    }

    private func clearBeacons() {
        for (id, beacon) in beacons where beacon.askedAt != nil { hardware.cancel(id) }
        beacons = [:]
        hardware.keep(only: [])
    }

    private func sighted(_ id: UUID, rssi: Int) {
        guard isListening else { return }
        // Bluetooth says 127 when it does not know.
        let isHeard = rssi < 20
        if isHeard, beacons[id] != nil {
            beacons[id]?.rssi = rssi
            if rssi >= YapGhostWindowEngine.exitRSSI { beacons[id]?.lastSeen = now() }
        } else if isHeard, rssi >= YapGhostWindowEngine.enterRSSI, beacons.count < Self.beaconLimit {
            beacons[id] = Beacon(rssi: rssi, lastSeen: now())
        }
        onSignal?(.sighted(id, rssi: rssi))
        readWhatIsDue()
    }

    private func answered(_ id: UUID, _ data: Data?) {
        guard isListening, var beacon = beacons[id], beacon.askedAt != nil else { return }
        let isFirst = beacon.readAt == nil
        beacon.askedAt = nil
        beacon.readAt = now()
        beacon.failures = 0
        beacon.notBefore = now() + Self.readAgainAfter
        beacons[id] = beacon
        // Somebody who has walked away can be read for a good while longer, and is not near for that.
        if isFirst || beacon.rssi >= YapGhostWindowEngine.exitRSSI { onSignal?(.read(id, data)) }
        readWhatIsDue()
    }

    /// Nobody is told: one that cannot be read in time is taken for a stranger's (`YapGhostWindowEngine`).
    private func lost(_ id: UUID) {
        guard var beacon = beacons[id], beacon.askedAt != nil else { return }
        beacon.askedAt = nil
        beacon.failures += 1
        if beacon.failures >= Self.triesInARow {
            beacon.failures = 0
            beacon.notBefore = now() + Self.readAgainAfter
        }
        beacons[id] = beacon
        readWhatIsDue()
    }

    /// The ones nobody knows anything of yet go first.
    private func readWhatIsDue() {
        guard isListening, power == .on else { return }
        let now = now()
        let free = Self.readsAtOnce - beacons.values.filter { $0.askedAt != nil }.count
        guard free > 0 else { return }
        let due = beacons.filter { $0.value.askedAt == nil && $0.value.notBefore <= now }
            .sorted { ($0.value.readAt ?? -1, $0.value.lastSeen) < ($1.value.readAt ?? -1, $1.value.lastSeen) }
        for (id, _) in due.prefix(free) {
            beacons[id]?.askedAt = now
            hardware.read(id)
        }
    }

    // MARK: The Clock

    /// Once a second while something is looked for, or is to go on the air and has not.
    func tick() {
        let now = now()
        publishIfDue(at: now)
        guard isListening, power == .on else { return }
        for (id, beacon) in beacons {
            guard let asked = beacon.askedAt, now - asked >= Self.readLimit else { continue }
            hardware.cancel(id)
            lost(id)
        }
        clearWhoeverHasGone()
        readWhatIsDue()
        if now - scannedAt >= Self.scanAgainAfter { scan() }
    }

    private func updateClock() {
        guard power == .on, isListening || (serve != nil && !isPublished) else {
            clock?.cancel()
            clock = nil
            return
        }
        guard clock == nil else { return }
        clock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }
}
