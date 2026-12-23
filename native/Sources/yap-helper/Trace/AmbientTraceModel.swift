import AppKit
import SwiftUI

/// Ambient Trace as the window and the menu bar see it. Main thread only; the store does its work
/// on a queue of its own.
final class AmbientTraceModel: ObservableObject {
    @Published private(set) var snapshot = AmbientTraceStore.Snapshot() {
        didSet { byDay = [:] }
    }
    /// A day's events, found once for each change: every card on the page asks.
    private var byDay: [Date: [AmbientTraceEvent]] = [:]
    @Published private(set) var currentApp: String?
    @Published private(set) var isPaused = false
    @Published private(set) var isUnlocking = false
    /// Why the last thing asked for did not work.
    @Published var message: String?

    private let store: AmbientTraceStore
    private(set) var engine: AmbientTraceEngine?
    private(set) var places: AmbientTracePlaces?
    private var observer: NSObjectProtocol?
    private var generation = 0
    /// Changes the settings. Set by the app.
    var update: (((inout Config) -> Void) -> Void)?
    private(set) var config = Config()
    private(set) var identity: AmbientTraceEngine.Identity?

    init(store: AmbientTraceStore = .shared) {
        self.store = store
        observer = NotificationCenter.default.addObserver(
            forName: AmbientTraceStore.didChange, object: store, queue: .main
        ) { [weak self] _ in self?.reload() }
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    // MARK: - Running

    func start(engine: AmbientTraceEngine, places: AmbientTracePlaces, identity: AmbientTraceEngine.Identity, config: Config) {
        self.engine = engine
        self.places = places
        self.identity = identity
        engine.onChange = { [weak self] in self?.showState() }
        apply(config)
    }

    func apply(_ next: Config) {
        config = next
        store.configure(vaultOn: next.ambientEncryptWithSecureEnclave, retentionDays: next.traceRetentionDays)
        // The vault coming on takes what was readable off the screen now, not when files are done.
        if next.ambientEncryptWithSecureEnclave { clearIfReadable() }
        engine?.apply(next)
        places?.apply(next)
        showState()
    }

    private func showState() {
        guard let engine else { return }
        if currentApp != engine.currentApp { currentApp = engine.currentApp }
        if isPaused != engine.isPaused { isPaused = engine.isPaused }
    }

    /// Reads off the main thread: with the vault on, counting what is locked looks at every day.
    private func reload(clearing: Bool = false) {
        generation &+= 1
        let mine = generation
        if clearing { (snapshot.events, snapshot.places) = ([], []) }
        DispatchQueue.global(qos: .userInitiated).async { [store, weak self] in
            let next = store.snapshot()
            DispatchQueue.main.async {
                guard let self, self.generation == mine, next != self.snapshot else { return }
                self.snapshot = next
            }
        }
    }

    private func clearIfReadable() {
        if !snapshot.events.isEmpty || !snapshot.places.isEmpty { reload(clearing: true) }
    }

    /// For previews: this instead of what is kept.
    func showPreview(_ preview: AmbientTraceStore.Snapshot, currentApp: String?, identity: AmbientTraceEngine.Identity) {
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        generation &+= 1
        snapshot = preview
        self.currentApp = currentApp
        self.identity = identity
    }

    // MARK: - Reading

    func events(on day: Date, calendar: Calendar = .current) -> [AmbientTraceEvent] {
        let day = calendar.startOfDay(for: day)
        if let known = byDay[day] { return known }
        let found = AmbientTraceLedger.events(on: day, in: snapshot.events, calendar: calendar)
        byDay[day] = found
        return found
    }

    /// The days there is something from, locked or not.
    func days(calendar: Calendar = .current) -> [Date] {
        snapshot.days.compactMap(store.date(of:)).map(calendar.startOfDay)
    }

    /// How many of a day's events are locked away.
    func lockedCount(on day: Date) -> Int { snapshot.locked[store.dayName(day)] ?? 0 }

    /// `While at Office · Xcode · MediaViewer.swift`.
    func context(from start: Date, to end: Date) -> String? {
        let (from, to) = (start.timeIntervalSince1970, end.timeIntervalSince1970)
        let line = AmbientTraceCoalescer.context(from: from, to: to, deviceId: identity?.id, in: events(on: start))
        // A Mac that never moves is at its desk, whatever it was doing.
        guard let line, !line.hasPrefix("While at "), identity?.deviceClass == .mac,
              let desk = AmbientTraceSanitizer.label(config.traceDeskLabel)
        else { return line }
        return "While at \(desk) · \(line)"
    }

    // MARK: - Forgetting

    func forget(_ event: AmbientTraceEvent) { forgetting { $0.forget(ids: [event.id]) } }

    /// The hour on the clock an event began in, as far as it has gone.
    func forgetHour(of event: AmbientTraceEvent, calendar: Calendar = .current) {
        guard let hour = calendar.dateInterval(of: .hour, for: Date(timeIntervalSince1970: event.start)) else { return }
        let range = AmbientTraceRange(from: hour.start.timeIntervalSince1970, to: hour.end.timeIntervalSince1970)
        forgetting { $0.forget(range) }
    }

    func forgetLast(_ seconds: TimeInterval) {
        let now = Date().timeIntervalSince1970
        forgetting { $0.forget(AmbientTraceRange(from: now - seconds, to: now)) }
    }

    func forgetAll() { forgetting { $0.forgetAll() } }

    /// What is in front stops being written first, or it would come back with its next line.
    private func forgetting(_ body: (AmbientTraceStore) -> Void) {
        store.flush()
        body(store)
        somethingWasForgotten()
        reload()
    }

    func somethingWasForgotten() {
        engine?.forgetIfForgotten()
        places?.forgetIfForgotten()
    }

    // MARK: - Controls

    func excludeApp(_ bundleID: String) {
        update? { if !$0.traceExcludedApps.contains(bundleID) { $0.traceExcludedApps.append(bundleID) } }
    }

    func excludeHost(_ host: String) {
        update? { if !$0.traceExcludedHosts.contains(host) { $0.traceExcludedHosts.append(host) } }
    }

    func pause(for seconds: TimeInterval) {
        update? { $0.tracePausedUntil = Date().addingTimeInterval(seconds).timeIntervalSince1970 }
    }

    func pauseUntilTomorrow(calendar: Calendar = .current) {
        guard let tomorrow = calendar.dateInterval(of: .day, for: Date())?.end else { return }
        update? { $0.tracePausedUntil = tomorrow.timeIntervalSince1970 }
    }

    func resume() { update? { $0.tracePausedUntil = 0 } }

    /// `Activity on · Xcode`.
    var statusLine: String {
        if snapshot.cannotLock { return "Activity stopped: it can’t be locked" }
        if isPaused {
            let until = config.tracePausedUntil
            guard until > Date().timeIntervalSince1970 else { return "Activity paused" }
            return "Activity paused until \(AmbientFormat.time.string(from: Date(timeIntervalSince1970: until)))"
        }
        return currentApp.map { "Activity on · \($0)" } ?? "Activity on"
    }

    // MARK: - The vault

    /// Opens one day with Touch ID, until `relock`.
    func unlock(_ day: Date) {
        let name = store.dayName(day)
        unlock { try $0.unlock(day: name, reason: "Show the activity of this day") }
    }

    /// Opens the named places with Touch ID, until `relock`.
    func unlockPlaces() { unlock { try $0.unlockPlaces(reason: "Show your named places") } }

    /// Seals what could not be sealed when the vault came on, and says why when it still cannot be.
    func lockAgain() { unlock { try $0.encryptAll() } }

    private func unlock(_ body: @escaping (AmbientTraceStore) throws -> Void) {
        guard !isUnlocking else { return }
        isUnlocking = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async { [store, weak self] in
            var problem: String?
            do { try body(store) } catch {
                if error as? AmbientVaultError != .authenticationCanceled { problem = error.localizedDescription }
            }
            DispatchQueue.main.async {
                self?.isUnlocking = false
                self?.places?.placesWereOpened()
                self?.message = problem
            }
        }
    }

    func relock() {
        store.relock()
        if config.ambientEncryptWithSecureEnclave { clearIfReadable() }
    }

    // MARK: - Places

    func savePlace(_ name: AmbientTracePlaceName) { store.savePlace(name) }

    func deletePlace(_ name: AmbientTracePlaceName, forgettingStays: Bool) {
        if forgettingStays { forgetting { $0.forgetStays(at: name.id) } }
        var gone = name
        gone.deleted = true
        store.savePlace(gone)
    }

    func nameHere(_ name: AmbientTracePlaceName) {
        message = nil
        places?.nameHere(name) { [weak self] worked in
            if !worked {
                self?.message = "This Mac can’t tell where it is right now. Check Location Services in System Settings."
            }
        }
    }
}
