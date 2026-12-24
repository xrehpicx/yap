import Foundation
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
    /// Somebody could hear it. Without a transport Ghost Mode is not offered anywhere: a switch
    /// that nobody around is told of would be a promise that is not kept.
    @Published private(set) var isAvailable = false
    /// Somebody could be noticed. Without a transport nobody ever is, and nothing that is recorded
    /// has to wait for it: not on its way to a file, nor to a Mac.
    let isWatching: Bool

    private let session: YapGhostSession
    private let receiver: YapGhostReceiver
    private let store: YapSharedStore
    private var timer: Timer?
    #if DEBUG
    private var visitor: YapGhostFakeTransport?
    #endif

    init(store: YapSharedStore, keyring: @escaping @MainActor () -> YapGhostKeyring, capture: YapGhostCapture) {
        self.store = store
        let transport = Self.makeTransport()
        isWatching = transport != nil
        session = YapGhostSession(
            stored: store.loadGhostState(), transport: transport, keyring: keyring,
            save: { store.saveGhostState($0) })
        receiver = YapGhostReceiver(transport: transport, keyring: keyring, capture: capture)
        state = session.state
        isAvailable = session.isAvailable
        session.onChange = { [weak self] in self?.sessionChanged() }
        receiver.onHeard = { [weak self] in self?.schedule() }
        schedule()
    }

    deinit { timer?.invalidate() }

    /// Bluetooth, once it is built. Until then only a debug build that asks for it has a transport,
    /// which reaches nobody: `-YapGhostRehearsal YES` shows the switch, and `-YapGhostVisitor YES`
    /// has somebody in Ghost Mode come by ten seconds into every recording.
    private static func makeTransport() -> YapGhostTransport? {
        #if DEBUG
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "YapGhostRehearsal") || defaults.bool(forKey: "YapGhostVisitor") {
            return YapGhostFakeTransport()
        }
        #endif
        return nil
    }

    // MARK: - The Switch

    /// Allowed while Privacy Lock is on: it says nothing about anybody, and asks for less to be
    /// recorded, not more. Returns whether it is on now.
    @discardableResult
    func set(_ isOn: Bool, for duration: YapGhostDuration = .oneHour) -> Bool {
        if isOn { session.turnOn(for: duration) } else { session.turnOff() }
        schedule()
        reloadControl()
        return session.isOn
    }

    var isOn: Bool { state.isOn(at: Date()) }

    private func sessionChanged() {
        state = session.state
        if isAvailable != session.isAvailable { isAvailable = session.isAvailable }
        schedule()
        reloadControl()
    }

    private func reloadControl() {
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: YapControlKind.ghost)
        }
    }

    // MARK: - The Recording

    func setCapturing(_ isCapturing: Bool) {
        receiver.setCapturing(isCapturing)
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
