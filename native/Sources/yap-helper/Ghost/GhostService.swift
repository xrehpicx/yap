import AppKit
import Foundation

/// Ghost Mode in the Mac app: the switch, and what stops Ambient and meetings while somebody
/// nearby is in it.
///
/// What it does is decided by `GhostSession` and `GhostReceiver`. This gives them a clock, a file
/// and a transport, and hands what they decide to the two that record. Nothing here is logged.
@MainActor
final class GhostService: ObservableObject {
    /// This Mac is asking not to be recorded.
    @Published private(set) var state = GhostState()
    /// Nothing is being recorded here because of somebody nearby. Only for the screen.
    @Published private(set) var isPausedNearby = false
    @Published private(set) var isMeetingPaused = false
    /// Whether somebody could hear it. Without a radio Ghost Mode is not offered anywhere.
    @Published private(set) var reach = GhostReach.unsupported
    /// It was turned on, and macOS or Bluetooth has yet to answer.
    @Published private(set) var isTurningOn = false

    /// A table at this Mac goes on while somebody nearby is in Ghost Mode, and is told, so that it is more careful
    /// whose words it takes. With the moment from which on that counts, or nil once nobody is any more.
    var onTable: (Date?) -> Void = { _ in } { didSet { capture.onTable = onTable } }

    private let transport: GhostTransport?
    private let session: GhostSession
    private let receiver: GhostReceiver
    private let capture: Capture
    private var timer: Timer?
    private var isCapturing = false
    private var isPrivacyMuted: Bool
    private var frontObserver: NSObjectProtocol?

    /// Bluetooth. Not in a test, and not where using it would have macOS end Yap: it looks for the
    /// reason Yap gives in the app that started it, and a terminal may not have one.
    ///
    /// - Parameter isLocked: Ambient's Privacy Mute, which is this Mac's Privacy Lock.
    static func makeTransport(isLocked: @escaping @MainActor () -> Bool) -> GhostTransport? {
        guard !TestDataGuard.isRunningUnderXCTest,
              Bundle.main.object(forInfoDictionaryKey: GhostBluetooth.usageKey) != nil else { return nil }
        let hardware = GhostBluetooth()
        guard getppid() == 1 || hardware.permission != .unasked else { return nil }
        return GhostRadio(hardware: hardware, isLocked: isLocked)
    }

    init(
        ambient: AmbientRecordingController, meeting: MeetingController, transport: GhostTransport?,
        tokenHashes: @escaping @MainActor () -> [String], file: URL = Paths.support.appendingPathComponent("ghost.json")
    ) {
        let capture = Capture(ambient: ambient, meeting: meeting)
        self.capture = capture
        isPrivacyMuted = ambient.snapshot.isPrivacyMuted
        self.transport = transport
        let keyring = { @MainActor in GhostKeyring(tokenHashes: tokenHashes()) }
        session = GhostSession(
            stored: (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(GhostState.self, from: $0) },
            transport: transport, keyring: keyring,
            save: { state in
                guard let data = try? JSONEncoder().encode(state) else { return }
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            })
        receiver = GhostReceiver(transport: transport, keyring: keyring, capture: capture)
        reach = session.reach
        state = session.state
        ambient.setGhostWatched(session.reach.mayNotice)
        session.onChange = { [weak self] in
            guard let self else { return }
            self.state = self.session.state
            if self.isTurningOn != self.session.isTurningOn { self.isTurningOn = self.session.isTurningOn }
            if self.reach != self.session.reach {
                self.reach = self.session.reach
                self.capture.ambient.setGhostWatched(self.reach.mayNotice)
            }
            self.schedule()
        }
        receiver.onChange = { [weak self] in self?.publishPause() }
        receiver.onHeard = { [weak self] in self?.schedule() }
        frontObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        schedule()
    }

    deinit {
        timer?.invalidate()
        if let frontObserver { NotificationCenter.default.removeObserver(frontObserver) }
    }

    // MARK: - The Switch

    var isOn: Bool { state.isOn(at: Date()) }
    /// There is a switch at all.
    var isOffered: Bool { reach != .unsupported }
    /// It can be switched. Off always can.
    var canSwitch: Bool { isOn || isTurningOn || reach == .ready || reach == .unknown }

    func set(_ isOn: Bool, for duration: GhostDuration = .oneHour) {
        if isOn { session.turnOn(for: duration) } else { session.turnOff() }
        schedule()
    }

    /// Yap came to the front, or something was locked or unlocked: Privacy Mute is read anew, and with
    /// it on, what is kept of who was near goes before this returns.
    func refresh() { transport?.refresh() }

    // MARK: - The Recording

    /// What is being recorded on this Mac changed. Beacons are only looked for while something is.
    func recordingChanged(ambient: AmbientRecordingController.Snapshot, isMeetingRecording: Bool, isAtTable: Bool = false) {
        // Also when it goes off by itself.
        if ambient.isPrivacyMuted != isPrivacyMuted {
            isPrivacyMuted = ambient.isPrivacyMuted
            refresh()
        }
        let isAmbientOn = ambient.isEnabled && !ambient.isPrivacyMuted && ambient.phase != .sleeping
        let isCapturing = isAmbientOn || isMeetingRecording || isAtTable
        if isCapturing != self.isCapturing {
            self.isCapturing = isCapturing
            receiver.setCapturing(isCapturing)
            // Once, and not before there is a reason: somebody nearby may be asking not to be recorded.
            if isCapturing, transport?.needsAsking == true { transport?.prepare(isAsking: true) }
        }
        // A meeting that begins while somebody is near begins paused.
        if receiver.isPaused, isMeetingRecording, !capture.meeting.isGhostPaused {
            capture.meeting.dropWindow(from: Date())
        }
        if receiver.isPaused, isAtTable { onTable(Date()) }
        publishPause()
        schedule()
    }

    /// A meeting is about to be stopped and saved.
    func settleHold() {
        receiver.settleHold()
        schedule()
    }

    private func publishPause() {
        if isPausedNearby != receiver.isPaused { isPausedNearby = receiver.isPaused }
        let isMeeting = capture.meeting.isGhostPaused
        if isMeetingPaused != isMeeting { isMeetingPaused = isMeeting }
    }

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
        // While a menu is open too.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The two that record. Dictation is neither: it is what the user says to their own Mac.
    @MainActor
    private final class Capture: GhostCapture {
        let ambient: AmbientRecordingController
        let meeting: MeetingController
        var onTable: (Date?) -> Void = { _ in }

        init(ambient: AmbientRecordingController, meeting: MeetingController) {
            self.ambient = ambient
            self.meeting = meeting
        }

        func holdWindow() {
            ambient.holdWindow()
            meeting.holdWindow()
        }

        func releaseWindow() {
            ambient.releaseWindow()
            meeting.releaseWindow()
        }

        func dropWindow(from cutoff: Date) {
            ambient.dropWindow(from: cutoff)
            meeting.dropWindow(from: cutoff)
            onTable(cutoff)
        }

        func endWindow() {
            ambient.endWindow()
            meeting.endWindow()
            onTable(nil)
        }
    }
}
