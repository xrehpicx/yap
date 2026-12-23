import Combine
import Foundation
import UIKit
import YapCore
import YapTrace

/// Ambient Trace in the app: the store, the places, what this iPhone made, and the pages about it.
///
/// Made at launch, also at one iOS makes only to hand over a visit, with no window and maybe with
/// the iPhone locked. Then nothing is read but the settings and the places.
@MainActor
final class YapTraceService: ObservableObject {
    static let shared = YapTraceService()

    @Published private(set) var settings: YapTraceSettings
    /// Everything there is, earliest first. The pages get it through `YapAmbientTimeline.traceByDay`,
    /// which gives them none of it under Privacy Lock.
    @Published private(set) var events: [YapTraceEvent] = []
    @Published private(set) var places: [YapTracePlaceName] = []
    @Published private(set) var access: YapPlaceAccess = .notAsked
    /// The Mac's vault is on, so it does not say what was worked on there.
    @Published private(set) var isMacLocked = false
    @Published private(set) var isNaming = false
    @Published var message: String?

    let store: YapTraceStore
    private let client = YapTraceSyncClient()
    private var monitor: YapPlacesMonitor?
    private var subscriptions = Set<AnyCancellable>()
    private weak var app: YapAppModel?
    /// Macs that have no `/v1/trace`, until Yap is started again.
    private var withoutTrace: Set<UUID> = []
    /// Ambient Listening ended because of where this iPhone is.
    private var endedByPlace = false

    private init(store: YapTraceStore = YapTraceStore()) {
        self.store = store
        settings = store.settings
        places = store.places.map(\.name)
        store.onChange = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
    }

    // MARK: - Running

    /// At launch, before iOS hands over what it started Yap for.
    func start(app: YapAppModel) {
        self.app = app
        startPlacesIfOn()
        app.sync.onSynced = { [weak self] route in await self?.sync(route) }
        app.sync.onUnpaired = { [weak self] macs in self?.macsWereUnpaired(macs) }

        let made = Publishers.CombineLatest4(
            app.$history, YapVisualCaptureService.shared.$moments, app.$turns, app.$meetings)
        made.combineLatest($settings.map { $0.isOn && $0.deviceEvents }.removeDuplicates())
            // Turns come one at a time while somebody speaks. What they add up to can wait.
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] made, isOn in
                guard let self, isOn, UIApplication.shared.applicationState == .active else { return }
                self.store.reconcile(
                    YapTraceDeviceEvents.made(history: made.0, visuals: made.1, turns: made.2, meetings: made.3),
                    identity: self.identity)
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [store] _ in store.prune() }
            .store(in: &subscriptions)
    }

    /// Yap came forward, so the iPhone is unlocked and the days can be read.
    func becameActive() {
        store.open()
        if endedByPlace, monitor?.policy ?? .record != .pause {
            endedByPlace = false
            // iOS does not let an app in the background take the microphone, so leaving could not.
            if app?.isAmbientListening == false { app?.toggleAmbientListening() }
        }
    }

    private var identity: YapTraceIdentity {
        YapTraceIdentity(
            id: app?.sync.state.deviceId ?? "", name: UIDevice.current.name,
            deviceClass: UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone)
    }

    private func reload() {
        let next = store.settings
        if settings != next { settings = next }
        let names = store.places.map(\.name)
        if places != names { places = names }
        let all = store.allEvents
        if events != all { events = all }
    }

    func update(_ change: (inout YapTraceSettings) -> Void) {
        store.update(change)
        settings = store.settings
        store.open()
        startPlacesIfOn()
        monitor?.apply()
        app?.sync.requestAutoSync()
    }

    // MARK: - Places

    /// No location manager is ever made while Places is off.
    private func startPlacesIfOn() {
        guard settings.isOn, settings.places, monitor == nil else { return }
        let monitor = YapPlacesMonitor(store: store, source: YapPlaceResolver()) { [weak self] in
            self?.identity ?? YapTraceIdentity(id: "", name: "iPhone", deviceClass: .iphone)
        }
        monitor.onAccessChange = { [weak self, weak monitor] in self?.access = monitor?.access ?? .notAsked }
        monitor.onPolicy = { [weak self] in self?.follow($0) }
        self.monitor = monitor
        access = monitor.access
        monitor.apply()
    }

    func setPlaces(_ isOn: Bool) {
        update { $0.places = isOn }
        if isOn { monitor?.requestAccess() }
    }

    func requestAccess() { monitor?.requestAccess() }

    private func follow(_ policy: YapTracePlaceName.Policy) {
        guard policy == .pause, let app, app.isAmbientListening else { return }
        endedByPlace = true
        app.toggleAmbientListening()
    }

    func nameHere(_ name: YapTracePlaceName) {
        guard let monitor, !isNaming else { return }
        isNaming = true
        message = nil
        monitor.nameHere(name) { [weak self] worked in
            self?.isNaming = false
            if !worked { self?.message = "This iPhone can’t tell where it is right now. Try again in a moment, or nearer a window." }
            self?.app?.sync.requestAutoSync()
        }
    }

    func savePlace(_ name: YapTracePlaceName) {
        store.savePlace(name)
        app?.sync.requestAutoSync()
    }

    func deletePlace(_ name: YapTracePlaceName, forgettingStays: Bool) {
        if forgettingStays { store.forgetStays(at: name.id) }
        var gone = name
        gone.deleted = true
        savePlace(gone)
    }

    // MARK: - Forgetting

    func forget(_ event: YapTraceEvent) {
        store.forget(ids: [event.id])
        app?.sync.requestAutoSync()
    }

    /// The hour on the clock an event began in.
    func forgetHour(of event: YapTraceEvent) {
        guard let hour = Calendar.current.dateInterval(of: .hour, for: Date(timeIntervalSince1970: event.start)) else { return }
        store.forget(YapTraceRange(from: hour.start.timeIntervalSince1970, to: hour.end.timeIntervalSince1970))
        app?.sync.requestAutoSync()
    }

    func forgetAll() {
        store.forgetAll()
        app?.sync.requestAutoSync()
    }

    // MARK: - Sync

    private func sync(_ route: YapSyncManager.SyncedRoute) async {
        guard settings.isOn, !withoutTrace.contains(route.macID) else { return }
        let outcome = await client.exchange(
            store: store, mac: route.macID.uuidString, endpoint: route.endpoint, token: route.token, identity: identity)
        switch outcome {
        case .notSupported:
            withoutTrace.insert(route.macID)
            yapLog(.sync, "trace.not_supported")
        case .failed(let error):
            yapLog(.sync, "trace.failed", ["code": error.diagnosticCode])
        case .done(let sent, let received, let isLocked):
            isMacLocked = isLocked
            yapLog(.sync, "trace.ok", ["sent": sent, "got": received, "locked": isLocked])
        case .nothingToDo:
            break
        }
    }

    private func macsWereUnpaired(_ macs: Set<UUID>) {
        store.open()
        for mac in macs { store.forgetMac(mac.uuidString) }
        withoutTrace.subtract(macs)
        isMacLocked = false
    }
}
