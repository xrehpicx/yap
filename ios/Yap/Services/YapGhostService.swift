import Foundation
import UIKit
import WidgetKit
import YapCore

/// Ghost Mode in the app: the switch, and what stops the recording while somebody nearby is in it.
///
/// What it does is decided in YapCore (`YapGhostSession`, `YapGhostReceiver`), where it is unit
/// tested. This gives it a clock, the store and a transport. Nothing here is logged: the
/// diagnostic log goes to a paired Mac, and that somebody in Ghost Mode was near is nobody's to
/// know.
@MainActor
final class YapGhostService: ObservableObject {
    /// This iPhone is asking not to be recorded.
    @Published private(set) var state = YapGhostState()
    /// Whether somebody could hear it. Without a radio Ghost Mode is not offered anywhere: a switch
    /// that nobody around is told of would be a promise that is not kept.
    @Published private(set) var reach = YapGhostReach.unsupported
    /// It was turned on, and iOS or Bluetooth has yet to answer.
    @Published private(set) var isTurningOn = false
    /// Somebody could be noticed. While nobody ever can be, nothing that is recorded has to wait for
    /// it: not on its way to a file, nor to a Mac.
    @Published private(set) var isWatching = false

    private let transport: YapGhostTransport?
    private let session: YapGhostSession
    private let receiver: YapGhostReceiver
    private let store: YapSharedStore
    private var timer: Timer?
    private var isCapturing = false
    private var protectedData: NSObjectProtocol?
    #if DEBUG
    private var visitor: YapGhostFakeTransport?
    #endif

    init(store: YapSharedStore, keyring: @escaping @MainActor () -> YapGhostKeyring, capture: YapGhostCapture) {
        self.store = store
        let transport = Self.makeTransport(store: store)
        self.transport = transport
        session = YapGhostSession(
            stored: store.loadGhostState(), transport: transport, keyring: keyring,
            save: { store.saveGhostState($0) })
        receiver = YapGhostReceiver(transport: transport, keyring: keyring, capture: capture)
        state = session.state
        reach = session.reach
        isWatching = session.reach.mayNotice
        session.onChange = { [weak self] in self?.sessionChanged() }
        receiver.onHeard = { [weak self] in self?.schedule() }
        // iOS may start Yap for a beacon before this iPhone was unlocked for the first time, and then
        // it cannot be read that Ghost Mode is on.
        protectedData = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.session.restore(self.store.loadGhostState())
                self.schedule()
            }
        }
        schedule()
    }

    deinit {
        timer?.invalidate()
        if let protectedData { NotificationCenter.default.removeObserver(protectedData) }
    }

    /// Bluetooth. A debug build can be asked for a transport that reaches nobody, for the Simulator,
    /// which has none: `-YapGhostRehearsal YES` shows the switch, `off` or `denied` instead of `YES`
    /// what it says then, and `-YapGhostVisitor YES` has somebody in Ghost Mode come by ten seconds
    /// into every recording.
    private static func makeTransport(store: YapSharedStore) -> YapGhostTransport? {
        #if DEBUG
        let defaults = UserDefaults.standard
        let rehearsal = defaults.string(forKey: "YapGhostRehearsal")
        if rehearsal != nil || defaults.bool(forKey: "YapGhostVisitor") {
            let transport = YapGhostFakeTransport()
            transport.reach = rehearsal == "off" ? .off : rehearsal == "denied" ? .denied : .ready
            return transport
        }
        #endif
        guard Bundle.main.object(forInfoDictionaryKey: YapGhostBluetooth.usageKey) != nil else { return nil }
        return YapGhostRadio(hardware: YapGhostBluetooth(), isLocked: { store.loadPrivacyLockEnabled() })
    }

    // MARK: - The Switch

    /// Allowed while Privacy Lock is on: it says nothing about anybody, and asks for less to be
    /// recorded, not more. Returns whether it is on now. The first time, iOS asks the user whether
    /// Yap may use Bluetooth, and it is on once they have said yes (`isTurningOn`).
    @discardableResult
    func set(_ isOn: Bool, for duration: YapGhostDuration = .oneHour) -> Bool {
        if isOn { session.turnOn(for: duration) } else { session.turnOff() }
        schedule()
        reloadControl()
        return session.isOn
    }

    /// For the control, which may have started Yap only now: waits a moment for Bluetooth. Returns
    /// whether Yap has to come to the front first, where iOS can ask the user.
    func setFromControl(_ isOn: Bool) async -> Bool {
        if isOn, transport?.needsAsking == true, !Self.isInFront {
            reloadControl()
            return true
        }
        set(isOn)
        for _ in 0..<40 where session.isTurningOn {
            guard await YapPolling.pause(0.05) else { break }
        }
        return false
    }

    var isOn: Bool { state.isOn(at: Date()) }
    /// There is a switch at all.
    var isOffered: Bool { reach != .unsupported }
    /// It can be switched. Off always can.
    var canSwitch: Bool { isOn || isTurningOn || reach == .ready || reach == .unknown }

    private static var isInFront: Bool { UIApplication.shared.applicationState != .background }

    private func sessionChanged() {
        state = session.state
        if reach != session.reach { reach = session.reach }
        if isTurningOn != session.isTurningOn { isTurningOn = session.isTurningOn }
        if isWatching != session.reach.mayNotice { isWatching = session.reach.mayNotice }
        schedule()
        reloadControl()
    }

    /// Yap came to the front, or Privacy Lock was switched.
    func refresh() {
        transport?.refresh()
        askIfNeeded()
    }

    /// Once, and not before there is a reason: something is being recorded, and somebody nearby may be
    /// asking not to be. Or Ghost Mode came on this iPhone with a backup.
    private func askIfNeeded() {
        guard isCapturing || isOn, transport?.needsAsking == true, Self.isInFront else { return }
        transport?.prepare(isAsking: true)
    }

    private func reloadControl() {
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: YapControlKind.ghost)
        }
    }

    // MARK: - The Recording

    func setCapturing(_ isCapturing: Bool) {
        self.isCapturing = isCapturing
        receiver.setCapturing(isCapturing)
        askIfNeeded()
        schedule()
        #if DEBUG
        if isCapturing, UserDefaults.standard.bool(forKey: "YapGhostVisitor") { rehearseVisit() }
        #endif
    }

    /// The recording is about to be saved.
    func settleHold() {
        receiver.settleHold()
        schedule()
    }

    #if DEBUG
    private func rehearseVisit() {
        let visitor = YapGhostFakeTransport()
        visitor.announce { YapGhostKeyring(roots: []).frame(isActive: true).data }
        self.visitor = visitor
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, self.visitor === visitor else { return }
            self.receiver.hear(.sighted(visitor.address, rssi: -50))
            self.receiver.hear(.read(visitor.address, visitor.serve?()))
        }
    }
    #endif

    // MARK: - The Clock

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard let next = [session.nextDeadline, receiver.nextDeadline].compactMap({ $0 }).min() else { return }
        let timer = Timer(timeInterval: max(0.05, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.session.tick()
                self?.receiver.tick()
                self?.schedule()
            }
        }
        // While a list is being scrolled too.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
