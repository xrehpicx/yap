import CoreMotion
import SwiftUI
import UIKit
import YapCore

/// Keeps the screen on while something is being recorded and read, and dark while the iPhone
/// lies on its screen. What to do is `YapScreenAwakePolicy`'s to say; this finds out what it
/// asks, and does it.
///
/// The only place in Yap that sets `isIdleTimerDisabled` and `isProximityMonitoringEnabled`.
/// Both belong to the whole app, so a screen does not set them: it holds a claim for as long
/// as it is up (`yapScreenAwake`), and with no claim left, or Yap anything but active, both are
/// off.
///
/// Motion is read twice a second, and only while a meeting is being recorded, with its page
/// or the viewfinder on screen, and no clip is.
@MainActor
final class YapScreenAwakeCoordinator {
    static let shared = YapScreenAwakeCoordinator()

    struct Claim: Equatable {
        /// A meeting or a clip is being recorded.
        var isRecording: Bool
        /// The claim is the viewfinder's.
        var isCamera = false
        /// A clip is.
        var isFilming = false
    }

    private var claims: [UUID: Claim] = [:]
    /// Kept by the notifications and not read again: iOS still calls Yap active while it
    /// tells it that it is about to stop being so.
    private var activity: YapAppActivity
    private var applied = YapScreenAwakeDecision.released
    private let motion = CMMotionManager()
    private var gravityZ: Double?
    private var tilt = YapSteadyTilt()
    private var observers: [NSObjectProtocol] = []

    private init() {
        switch UIApplication.shared.applicationState {
        case .active: activity = .active
        case .background: activity = .background
        default: activity = .inactive
        }
        observe(UIApplication.willResignActiveNotification) { $0.activity = .inactive }
        observe(UIApplication.didBecomeActiveNotification) { $0.activity = .active }
        observe(UIApplication.didEnterBackgroundNotification) { $0.activity = .background }
        observe(UIApplication.willEnterForegroundNotification) { $0.activity = .inactive }
        observe(UIDevice.batteryStateDidChangeNotification) { _ in }
    }

    /// `shared` never gets here. One that does leaves nothing on behind it.
    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        motion.stopDeviceMotionUpdates()
        guard applied != .released else { return }
        // The last reference may be let go of on any thread; the screen is the main one's.
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.setScreen(.released) }
        } else {
            DispatchQueue.main.async { Self.setScreen(.released) }
        }
    }

    private func observe(
        _ name: Notification.Name,
        _ change: @escaping @MainActor (YapScreenAwakeCoordinator) -> Void
    ) {
        observers.append(NotificationCenter.default.addObserver(
            forName: name, object: nil, queue: .main
        ) { [weak self] _ in
            // Now and not in a task: Yap may be suspended before a task gets to run.
            MainActor.assumeIsolated {
                guard let self else { return }
                change(self)
                self.refresh()
            }
        })
    }

    // MARK: Claims

    /// The screen that holds `id` is up.
    func hold(_ id: UUID, _ claim: Claim) {
        claims[id] = claim
        refresh()
    }

    /// What the screen is doing changed. Nothing for one that is not up.
    func update(_ id: UUID, _ claim: Claim) {
        guard claims[id] != nil else { return }
        claims[id] = claim
        refresh()
    }

    /// The screen that held `id` is gone.
    func release(_ id: UUID) {
        guard claims.removeValue(forKey: id) != nil else { return }
        refresh()
    }

    // MARK: At the Ear

    /// The meeting being played wants the sensor (`YapMeetingPlayback`).
    private var isPlaybackAsking = false
    /// Pages with a quote that is waiting to be held to the ear (`YapEarTape`).
    private var earWaits: Set<UUID> = []

    var isSensorOn: Bool { UIDevice.current.isProximityMonitoringEnabled }

    func waitForEar(_ id: UUID, _ isWaiting: Bool) {
        if isWaiting { earWaits.insert(id) } else { earWaits.remove(id) }
        refresh()
    }

    /// From here on the player asks for the sensor here, where everybody else's wish for it is
    /// known: letting go of it, the player would otherwise switch it off under them.
    ///
    /// Called as Yap launches, before there is a `UIApplication`: `shared` is only made when a
    /// meeting first plays.
    static func answerForPlayback() {
        YapMeetingPlayback.sensor = YapProximitySensor(
            setEnabled: { isWanted in
                YapScreenAwakeCoordinator.shared.isPlaybackAsking = isWanted
                YapScreenAwakeCoordinator.shared.refresh()
            },
            isNear: { UIDevice.current.proximityState }
        )
    }

    // MARK: Deciding

    private var isRecording: Bool { claims.values.contains(where: \.isRecording) }
    private var isCameraActive: Bool { claims.values.contains(where: \.isCamera) }

    private func refresh() {
        let isRecording = isRecording
        let isFilming = claims.values.contains(where: \.isFilming)
        readMotion(YapScreenAwakePolicy.readsMotion(
            isRecording: isRecording, isFilming: isFilming, appActivity: activity
        ))
        if isRecording, !UIDevice.current.isBatteryMonitoringEnabled {
            // `YapResourceMonitor` has it on from launch and reads it too: never switched off.
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let power = UIDevice.current.batteryState
        var decision = YapScreenAwakePolicy.decide(
            isRecordingMeetingOrVideo: isRecording,
            isCharging: power == .charging || power == .full,
            gravityZ: gravityZ,
            isTiltedSteady: tilt.isSteady,
            isCameraActive: isCameraActive,
            isFilming: isFilming,
            appActivity: activity
        )
        decision.enableProximityDimming = YapScreenAwakePolicy.usesSensor(
            decision: decision, isPlaybackAsking: isPlaybackAsking, isTapeWaiting: !earWaits.isEmpty,
            isRecording: isRecording, appActivity: activity
        )
        apply(decision)
    }

    private func apply(_ decision: YapScreenAwakeDecision) {
        // Letting go is always done, whatever this believes it had set.
        guard decision != applied || decision == .released else { return }
        applied = decision
        Self.setScreen(decision)
    }

    private static func setScreen(_ decision: YapScreenAwakeDecision) {
        if UIApplication.shared.isIdleTimerDisabled != decision.keepAwake {
            UIApplication.shared.isIdleTimerDisabled = decision.keepAwake
        }
        if UIDevice.current.isProximityMonitoringEnabled != decision.enableProximityDimming {
            UIDevice.current.isProximityMonitoringEnabled = decision.enableProximityDimming
        }
    }

    // MARK: Motion

    private func readMotion(_ wanted: Bool) {
        guard wanted else {
            if motion.isDeviceMotionActive {
                motion.stopDeviceMotionUpdates()
            }
            // An old reading says nothing about how the iPhone lies the next time.
            gravityZ = nil
            tilt.reset()
            return
        }
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 0.5
        motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            MainActor.assumeIsolated {
                // One that was on its way when motion was stopped is not used.
                guard let self, self.motion.isDeviceMotionActive, let gravity = sample?.gravity else { return }
                self.gravityZ = gravity.z
                self.tilt.add(x: gravity.x, y: gravity.y, z: gravity.z)
                self.refresh()
            }
        }
    }
}

// MARK: - Claiming

private struct YapScreenAwakeClaim: ViewModifier {
    let claim: YapScreenAwakeCoordinator.Claim
    /// This view's own: a page that is replaced by another of its kind lets go of its own
    /// claim, whichever of the two iOS tells first.
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { YapScreenAwakeCoordinator.shared.hold(id, claim) }
            .onChange(of: claim) { _, claim in YapScreenAwakeCoordinator.shared.update(id, claim) }
            .onDisappear { YapScreenAwakeCoordinator.shared.release(id) }
    }
}

extension View {
    /// While this view is up and something is being recorded, the screen follows
    /// `YapScreenAwakePolicy`.
    func yapScreenAwake(_ claim: YapScreenAwakeCoordinator.Claim) -> some View {
        modifier(YapScreenAwakeClaim(claim: claim))
    }
}
