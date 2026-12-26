import CryptoKit
import Foundation
import Security
import YapCore

public enum YapPlaceAccess: Equatable, Sendable {
    case notAsked, denied, whileUsing, always
}

/// Where visits come from. `YapPlaceResolver` on an iPhone, and a stand-in in tests.
public protocol YapPlaceSource: AnyObject {
    var access: YapPlaceAccess { get }
    var anchors: () -> [String: [String]] { get set }
    var namesAreas: () -> Bool { get set }
    var onVisit: ((YapTraceVisit) -> Void)? { get set }
    var onAccessChange: (() -> Void)? { get set }
    func start()
    func stop()
    func requestAccess()
    func whereAmI(_ done: @escaping (YapTraceVisit?) -> Void)
}

/// Turns visits into stays: one event for each, with a name and two times.
///
/// Main thread only. Made at every launch while Places is on: iOS may have started Yap for nothing
/// but the visit it is about to hand over.
public final class YapPlacesMonitor {
    public static let unnamed = "Somewhere new"

    private let store: YapTraceStore
    private let source: YapPlaceSource
    private let identity: () -> YapTraceIdentity
    private let now: () -> Date
    private var isRunning = false
    /// The policy of the place this iPhone is at. Not kept: the next visit says it again.
    public private(set) var policy = YapTracePlaceName.Policy.record
    /// In-memory HMAC place tokens of the most recent active stay/check (cleared on departure and Privacy Lock).
    public private(set) var latestTokens: [String] = []
    public var onPolicy: ((YapTracePlaceName.Policy) -> Void)?
    public var onAccessChange: (() -> Void)?

    public init(
        store: YapTraceStore, source: YapPlaceSource, now: @escaping () -> Date = { Date() },
        identity: @escaping () -> YapTraceIdentity
    ) {
        self.store = store
        self.source = source
        self.identity = identity
        self.now = now
        source.anchors = { [store] in
            Dictionary(store.places.filter { !$0.tokens.isEmpty }.map { ($0.name.id, $0.tokens) }, uniquingKeysWith: { first, _ in first })
        }
        source.namesAreas = { [store] in store.settings.neighborhoodNames }
        source.onVisit = { [weak self] in self?.visited($0) }
        source.onAccessChange = { [weak self] in
            self?.apply()
            self?.onAccessChange?()
        }
    }

    public var access: YapPlaceAccess { source.access }
    public func requestAccess() { source.requestAccess() }

    /// Starts or stops as the settings and iOS allow.
    public func apply() {
        let settings = store.settings, isLocked = store.isPrivacyLocked
        // Started for a visit with the iPhone locked, nobody can say what the settings are. They were
        // on if visits were being listened to.
        let isOn = store.isReadable ? settings.isOn && settings.places : store.awaitsVisits
        let mayRun = !isLocked && isOn && (source.access == .always || source.access == .whileUsing)
        // In `session` nothing is to be found by another launch, so nothing waits for one either. What
        // waits already is not lost to Privacy Lock.
        if !isLocked, store.isReadable { store.setListensToVisits(mayRun && !settings.isSession) }
        guard mayRun != isRunning else { return }
        isRunning = mayRun
        if mayRun {
            source.start()
        } else {
            source.stop()
            latestTokens = []
            // The store has ended the stay. What kind of place this is still counts: nobody hears of
            // it being left.
            guard !isLocked else { return }
            end(at: now())
            store.setQuiet(until: now().timeIntervalSince1970)
            follow(.record)
        }
    }

    // MARK: - Visits

    /// The settings can be read by now: what could not be told before is.
    public func catchUp() {
        guard store.isReadable else { return }
        apply()
        guard isRunning else { return }
        // A stay ends when Privacy Lock comes on. All that is known is when it was last told of.
        var known: Date?
        func endAtTheLock() {
            if let last = known, let stay = store.currentStay, stay.start <= last.timeIntervalSince1970 { end(at: last) }
            known = nil
        }
        store.fileHeldVisits { held in
            if held.isFirstAfterLock || !held.isFromBeforeLock { endAtTheLock() }
            if held.isFromBeforeLock { known = held.at }
            var visit = held.visit
            if let id = YapPlaceAnchor.match(visit.tokens, in: source.anchors()) { visit.name = .named(id) }
            visited(visit, since: held.since, isOverAt: held.isFromBeforeLock ? held.at : nil)
        }
        endAtTheLock()
    }

    private func visited(_ visit: YapTraceVisit, since: Date? = nil, isOverAt: Date? = nil) {
        guard isRunning else { return }
        // However it came on, and also when this is the first to hear of it.
        guard !store.isPrivacyLocked else { return apply() }
        if visit.left == nil, !visit.tokens.isEmpty {
            latestTokens = visit.tokens
        } else if visit.left != nil {
            latestTokens = []
        }
        guard store.isReadable else { return store.hold(visit) }
        let settings = store.settings
        guard settings.isOn, settings.places else { return }
        // `session` has nothing to lose with Yap.
        if since == nil, !settings.isSession {
            guard !store.isClosed else {
                store.hold(visit)
                // What may not go on here does not wait.
                if visit.left != nil { return follow(.record) }
                guard case .named(let id) = visit.name, let name = store.places.first(where: { $0.name.id == id })?.name
                else { return follow(.record) }
                return follow(name.policy)
            }
            // The ones that waited came first.
            if store.hasHeldVisits {
                catchUp()
                guard isRunning, !store.isPrivacyLocked else { return }
            }
        }
        var place: YapTraceEvent.Place
        var policy = YapTracePlaceName.Policy.record
        let me = identity()
        switch visit.name {
        case .named(let id):
            guard let name = store.places.first(where: { $0.name.id == id })?.name else { return }
            policy = name.policy
            place = .init(placeId: id, label: name.label, precision: .named, devices: [me.id])
        case .area(let label, let isCity):
            place = .init(label: label, precision: isCity ? .city : .neighborhood, devices: [me.id])
        case .unnamed:
            place = .init(label: Self.unnamed, precision: .neighborhood, devices: [me.id])
        }
        let start = max(visit.arrived ?? visit.left ?? now(), since ?? Date(timeIntervalSince1970: settings.since))
        guard policy == .record else {
            // Not a word about it. What came before it ended when this began.
            end(at: start)
            store.setQuiet(from: start.timeIntervalSince1970)
            if let left = visit.left { store.setQuiet(until: left.timeIntervalSince1970) }
            follow(visit.left == nil ? policy : .record)
            return
        }
        store.setQuiet(until: start.timeIntervalSince1970)
        follow(.record)
        if var current = store.currentStay {
            let isSame = current.place?.placeId == place.placeId && current.place?.label == place.label
                && current.place?.precision == place.precision
            if isSame {
                guard let left = visit.left else { return }
                current.end = max(current.start, left.timeIntervalSince1970)
                note(current)
                store.setCurrentStay(nil)
                return
            }
            // Told of late: it was over before the stay that goes on now began.
            if let left = visit.left, left.timeIntervalSince1970 <= current.start + YapTraceCoalescer.placeGap {
                guard visit.arrived != nil, left > start else { return }
                return note(event(place, from: start, to: left, me: me, lifetime: settings.lifetime))
            }
            end(at: start)
        }
        // Left without having been told of the arrival, or when that was.
        if visit.left != nil, visit.arrived == nil { return }
        if let left = visit.left, left <= start { return }
        // Nothing is left of it: a lock came before it was told of, and one after.
        if let isOverAt, isOverAt <= start, let arrived = visit.arrived, arrived < start { return }
        let stay = event(place, from: start, to: visit.left, me: me, lifetime: settings.lifetime)
        // First, or Privacy Lock coming on in between would leave a stay that nobody ends.
        store.setCurrentStay(visit.left == nil ? stay : nil, isOverAt: visit.left == nil ? isOverAt : nil)
        note(stay)
    }

    private func event(
        _ place: YapTraceEvent.Place, from start: Date, to end: Date?, me: YapTraceIdentity, lifetime: Double
    ) -> YapTraceEvent {
        let from = start.timeIntervalSince1970.rounded(.down)
        var event = YapTraceEvent(
            kind: .place, start: from, end: end?.timeIntervalSince1970, rev: now().timeIntervalSince1970, expires: from + lifetime,
            deviceId: me.id, deviceName: me.name, deviceClass: me.deviceClass, place: place)
        if let id = store.idOfStay(like: event) { event.id = id }
        return event
    }

    private func end(at time: Date) {
        guard var current = store.currentStay else { return }
        current.end = max(current.start, time.timeIntervalSince1970)
        note(current)
        store.setCurrentStay(nil)
    }

    private func note(_ event: YapTraceEvent) {
        var event = event
        event.rev = now().timeIntervalSince1970
        store.write([event])
    }

    private func follow(_ next: YapTracePlaceName.Policy) {
        guard next != policy else { return }
        policy = next
        onPolicy?(next)
    }

    // MARK: - Names

    /// Names the spot this iPhone is at, or moves a place here. `done` gets false when it cannot say
    /// where it is.
    public func nameHere(_ name: YapTracePlaceName, done: @escaping (Bool) -> Void) {
        guard !store.isPrivacyLocked else { return done(false) }
        source.whereAmI { [weak self] visit in
            guard let self, let visit, !self.store.isPrivacyLocked else { return done(false) }
            if !visit.tokens.isEmpty { self.latestTokens = visit.tokens }
            self.store.savePlace(name, tokens: visit.tokens)
            if self.isRunning {
                // From now on. How long it was here before is not known by that name.
                self.visited(YapTraceVisit(name: .named(name.id), tokens: visit.tokens, arrived: self.now()))
            }
            done(true)
        }
    }

    /// Reads the current opaque HMAC place tokens if already authorized (never triggers a permission prompt).
    public func currentTokens(_ done: @escaping ([String]?) -> Void) {
        guard !store.isPrivacyLocked else {
            latestTokens = []
            return done(nil)
        }
        if !latestTokens.isEmpty { return done(latestTokens) }
        guard source.access == .always || source.access == .whileUsing else { return done(nil) }
        source.whereAmI { [weak self] visit in
            guard let self, !self.store.isPrivacyLocked, let tokens = visit?.tokens, !tokens.isEmpty else {
                return done(nil)
            }
            self.latestTokens = tokens
            done(tokens)
        }
    }
}

// MARK: - Pausing Ambient

/// Ambient Listening that ended because of where this iPhone is, until it may go on again.
public struct YapPlacePause: Equatable, Sendable {
    /// Arriving ended it, and it has not gone on yet.
    public private(set) var isPending = false

    public init() {}

    /// Whether Ambient Listening has to end now.
    public mutating func arrived(at policy: YapTracePlaceName.Policy, isListening: Bool) -> Bool {
        guard policy == .pause, isListening else { return false }
        isPending = true
        return true
    }

    /// Whether it is to go on now that Yap is open. Never under Privacy Lock, which it waits out: the
    /// microphone does not come on by itself while somebody has everything hidden.
    public mutating func opened(at policy: YapTracePlaceName.Policy, isPrivacyLocked: Bool, isListening: Bool) -> Bool {
        guard isPending, !isPrivacyLocked, policy != .pause else { return false }
        isPending = false
        return !isListening
    }
}

// MARK: - The key

/// What the tokens of a place are made with: in the Keychain of this iPhone only, not in iCloud and
/// not in a backup restored to another. Readable while the iPhone is locked, for a visit that wakes
/// Yap then.
public final class YapPlaceKey: @unchecked Sendable {
    public static let shared = YapPlaceKey()

    struct Failure: Error { let status: OSStatus }

    private let lock = NSLock()
    private var cached: SymmetricKey?

    public func key() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.yap-dictate.ios.trace",
            kSecAttrAccount as String: "place-key",
        ]
        var query = base
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            let key = SymmetricKey(data: data)
            cached = key
            return key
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
