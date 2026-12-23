import CryptoKit
import Foundation
import Network

/// Where a MacBook is, as arrivals and departures. A Mac without a battery never moves: it makes no
/// location calls at all, and `AmbientTracePlaces` never makes a resolver for it.
///
/// One question when the Mac wakes and one when its network changes, no sooner than 90 seconds after
/// the last change. Main thread only.
final class AmbientTracePlaces {
    static let debounce: TimeInterval = 90
    /// Awake again at the same place within this is still the same stay.
    static let resume: TimeInterval = 30 * 60
    /// How long an answer is good for naming the place, or for taking over a paired iPhone's name.
    static let fresh: TimeInterval = 10 * 60

    struct Environment {
        var now: () -> Date = { Date() }
        var isPortable: () -> Bool
        /// Where this Mac is. Called only on one that moves, with Places on.
        var whereAmI: (
            _ anchors: [String: [String]], _ namesAreas: Bool, _ done: @escaping (YapPlaceResolver.Answer?) -> Void) -> Void
        var after: (_ seconds: TimeInterval, _ body: @escaping () -> Void) -> () -> Void
        /// Tells of a change of network until called off.
        var observeNetwork: (_ changed: @escaping () -> Void) -> () -> Void
    }

    private struct Stay {
        var event: AmbientTraceEvent
        var closedAt: Date?
    }

    private let environment: Environment
    private let store: AmbientTraceStore
    private let identity: AmbientTraceEngine.Identity
    private var config = Config()
    private var stay: Stay?
    /// What this spot is recognised by, for as long as it is fresh. Never written unless named.
    private var here: (tokens: [String], at: Date, isNamed: Bool)?
    private var stopDebounce: (() -> Void)?
    private var stopNetwork: (() -> Void)?
    private var generation = 0
    /// It could not be told where nothing may be noted.
    private var isBlind = false
    /// A place with another policy was arrived at. At one that is never recorded Trace notes nothing
    /// at all, work included, and one that pauses does the same to Ambient.
    var onPolicy: ((AmbientTracePlaceName.Policy) -> Void)?
    private var policy = AmbientTracePlaceName.Policy.record

    init(environment: Environment, store: AmbientTraceStore, identity: AmbientTraceEngine.Identity) {
        self.environment = environment
        self.store = store
        self.identity = identity
    }

    private var isOn: Bool { config.traceEnabled && config.tracePlaces && environment.isPortable() }

    func apply(_ next: Config) {
        let was = isOn
        config = next
        if isOn, !was {
            stopNetwork = environment.observeNetwork { [weak self] in self?.askSoon() }
            ask()
        } else if !isOn, was {
            close()
            stopNetwork?()
            stopDebounce?()
            (stopNetwork, stopDebounce, here, stay) = (nil, nil, nil, nil)
            generation &+= 1
            follow(.record)
        }
    }

    func willSleep() {
        guard isOn else { return }
        stopDebounce?()
        generation &+= 1
        close()
    }

    func didWake() { if isOn { askSoon(after: 5) } }

    /// The named places were unlocked, and with them what to recognise them by.
    func placesWereOpened() { if isBlind { ask() } }

    /// Something was forgotten. If it was this stay, it is not written again: what goes on is new.
    func forgetIfForgotten() {
        guard let event = stay?.event, store.isForgotten(id: event.id, start: event.start, end: event.end) else { return }
        stay = nil
        ask()
    }

    private func askSoon(after seconds: TimeInterval = debounce) {
        guard isOn else { return }
        stopDebounce?()
        stopDebounce = environment.after(seconds) { [weak self] in self?.ask() }
    }

    private func ask() {
        guard isOn else { return }
        // Nobody knows where nothing may be noted, so nothing is.
        isBlind = anchors == nil
        guard let anchors else {
            close()
            stay = nil
            return follow(.never)
        }
        generation &+= 1
        let mine = generation
        environment.whereAmI(anchors, config.traceNeighborhoodNames) { [weak self] answer in
            guard let self, self.isOn, self.generation == mine, let answer else { return }
            self.arrived(answer)
        }
    }

    private var anchors: [String: [String]]? { store.recognised?.mapValues(\.tokens) }

    private func arrived(_ answer: YapPlaceResolver.Answer) {
        var place: AmbientTraceEvent.Place
        var policy = AmbientTracePlaceName.Policy.record
        var isNamed = false
        switch answer.name {
        case .named(let id):
            guard let rule = store.recognised?[id] else { return }
            policy = rule.policy
            isNamed = true
            let label = store.places.first { $0.name.id == id }?.name.label ?? Self.locked
            place = .init(placeId: id, label: label, precision: .named, devices: [identity.id])
        case .area(let label, let isCity):
            place = .init(label: label, precision: isCity ? .city : .neighborhood, devices: [identity.id])
        case .unnamed:
            place = .init(label: AmbientTracePlaces.unnamed, precision: .neighborhood, devices: [identity.id])
        }
        here = (answer.tokens, environment.now(), isNamed)
        // Pausing first: nothing may be noted between arriving and that.
        follow(policy)
        guard policy == .record else {
            close()
            stay = nil
            return
        }
        let now = environment.now()
        if var last = stay, last.event.place?.placeId == place.placeId,
           last.event.place?.label == place.label || place.label == Self.locked || last.event.place?.label == Self.locked,
           last.closedAt.map({ now.timeIntervalSince($0) <= Self.resume }) ?? true
        {
            guard last.closedAt != nil else { return }
            last.event.end = nil
            last.closedAt = nil
            stay = last
            write()
            return
        }
        close()
        let start = now.timeIntervalSince1970.rounded(.down)
        let days = config.traceRetentionDays == 0 ? 1 : config.traceRetentionDays
        stay = Stay(event: AmbientTraceEvent(
            kind: .place, start: start, rev: start, expires: start + Double(days) * 86_400, deviceId: identity.id,
            deviceName: identity.name, deviceClass: identity.deviceClass, place: place))
        write()
    }

    static let unnamed = "Somewhere new"
    /// A named place while the vault keeps the names. The store puts the name in once it may.
    static let locked = "Named place"

    private func follow(_ next: AmbientTracePlaceName.Policy) {
        guard next != policy else { return }
        policy = next
        onPolicy?(next)
    }

    private func close() {
        guard var last = stay, last.closedAt == nil else { return }
        let now = environment.now()
        last.closedAt = now
        last.event.end = max(last.event.start, now.timeIntervalSince1970.rounded(.down))
        stay = last
        write()
    }

    private func write() {
        guard var event = stay?.event else { return }
        event.rev = environment.now().timeIntervalSince1970
        stay?.event = event
        store.write([event])
    }

    // MARK: - Names

    /// Names the spot this Mac is at, or moves a place here. `done` gets false when this Mac cannot
    /// say where it is.
    func nameHere(_ name: AmbientTracePlaceName, done: @escaping (Bool) -> Void) {
        guard isOn, let anchors else { return done(false) }
        environment.whereAmI(anchors, false) { [weak self] answer in
            guard let self, self.isOn, let answer else { return done(false) }
            self.store.savePlace(name, tokens: answer.tokens)
            self.arrived(YapPlaceResolver.Answer(name: .named(name.id), tokens: answer.tokens))
            done(true)
        }
    }

    /// A paired iPhone on this network is at a place with a name, and this Mac is at a spot without
    /// one: it is the same place, and from now on this Mac knows it by itself.
    func adopt(from phone: [AmbientTraceEvent]) {
        let now = environment.now()
        guard isOn, let here, !here.isNamed, now.timeIntervalSince(here.at) <= Self.fresh,
              let place = phone.filter({ $0.end == nil && $0.place?.precision == .named }).max(by: { $0.start < $1.start })?.place,
              let id = place.placeId, let known = store.places.first(where: { $0.name.id == id }), !known.name.deleted,
              known.tokens.isEmpty
        else { return }
        store.savePlace(known.name, tokens: here.tokens)
        arrived(YapPlaceResolver.Answer(name: .named(id), tokens: here.tokens))
    }
}

extension AmbientTracePlaces.Environment {
    static func live(keys: AmbientTraceKeyProvider = KeychainTraceKey.shared) -> AmbientTracePlaces.Environment {
        // Made at the first question, which a Mac that never moves is not asked.
        var resolver: YapPlaceResolver?
        return AmbientTracePlaces.Environment(
            isPortable: { MacBattery.level != nil },
            whereAmI: { anchors, namesAreas, done in
                if resolver == nil {
                    do { resolver = YapPlaceResolver(key: try keys.key()) } catch {
                        Log.info("trace: no key for places")
                    }
                }
                guard let resolver else { return done(nil) }
                resolver.whereAmI(anchors: anchors, namesAreas: namesAreas, done: done)
            },
            after: { seconds, body in
                let item = DispatchWorkItem(block: body)
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
                return { item.cancel() }
            },
            observeNetwork: { changed in
                let monitor = NWPathMonitor()
                var isFirst = true
                monitor.pathUpdateHandler = { path in
                    // The first one only says how things are.
                    if isFirst { isFirst = false } else if path.status == .satisfied { changed() }
                }
                monitor.start(queue: .main)
                return { monitor.cancel() }
            })
    }
}

// MARK: - The key

protocol AmbientTraceKeyProvider: Sendable {
    func key() throws -> SymmetricKey
}

/// What the tokens of a place are made with. In the Keychain of this Mac only: not in iCloud, not
/// in a backup that is restored to another.
final class KeychainTraceKey: AmbientTraceKeyProvider, @unchecked Sendable {
    static let shared = KeychainTraceKey()

    struct Failure: Error { let status: OSStatus }

    private let lock = NSLock()
    private var cached: SymmetricKey?

    func key() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.yap-dictate.app.trace",
            kSecAttrAccount as String: "place-key",
        ]
        var query = base
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            cached = SymmetricKey(data: data)
            return SymmetricKey(data: data)
        }
        // Not made again when there may be one: every place would stop being recognised.
        guard status == errSecItemNotFound else { throw Failure(status: status) }
        let new = SymmetricKey(size: .bits256)
        var add = base
        add[kSecValueData as String] = new.withUnsafeBytes { Data($0) }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw Failure(status: added) }
        cached = new
        return new
    }
}
