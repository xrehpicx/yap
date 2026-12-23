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
/// off. Playback asks for the proximity sensor alone (`watchForEar`), and has it until it says
/// otherwise.
///
/// Motion is read twice a second, and only while a meeting is being recorded, with its page
/// or the viewfinder on screen, and no clip is. Raise to Talk and Flip to Pause, both off unless
/// they were switched on, are told how the iPhone is held from the same readings (`watchPose`),
/// which then come more often.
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
    /// Motion is read for the screen, and not only for somebody else.
    private var readsForScreen = false
    /// When the screen last took a reading, by the clock of the readings.
    private var screenReadAt: TimeInterval?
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
    /// Held to the ear now, the iPhone is to be listened to and not spoken into.
    var isEarForListening: Bool { isPlaybackAsking || !earWaits.isEmpty }

    func waitForEar(_ id: UUID, _ isWaiting: Bool) {
        if isWaiting { earWaits.insert(id) } else { earWaits.remove(id) }
        refresh()
    }

    /// The player asks for the sensor here (`YapProximitySensor.device`), where everybody
    /// else's wish for it is known: letting go of it, the player would otherwise switch it off
    /// under them.
    func watchForEar(_ isWatching: Bool) {
        isPlaybackAsking = isWatching
        refresh()
    }

    // MARK: How It Is Held

    /// One reading of how the iPhone is held.
    struct Pose {
        /// In g, on Core Motion's axes.
        var gravity: (x: Double, y: Double, z: Double)
        /// Something covers the sensor. `nil` while a sensor that was only just switched on has
        /// not said so either way.
        var isNear: Bool?
        /// By the clock of `ProcessInfo.systemUptime`.
        var uptime: TimeInterval
    }

    private var poseWatchers: [UUID: (watch: YapPoseWatch, take: @MainActor (Pose) -> Void)] = [:]
    /// A dictation is going on with the iPhone at the ear. It is not to lock itself there.
    private var isHeldAtEar = false
    /// When the proximity sensor was switched on; `nil` while it is off.
    private var sensorOnSince: TimeInterval?

    /// Tells `take` how the iPhone is held, for as long as `YapScreenAwakePolicy.serves` says.
    func watchPose(_ id: UUID, _ watch: YapPoseWatch, _ take: @escaping @MainActor (Pose) -> Void) {
        poseWatchers[id] = (watch, take)
        refresh()
    }

    func stopWatchingPose(_ id: UUID) {
        guard poseWatchers.removeValue(forKey: id) != nil else { return }
        refresh()
    }

    func holdAtEar(_ isHeld: Bool) {
        guard isHeldAtEar != isHeld else { return }
        isHeldAtEar = isHeld
        refresh()
    }

    private func isServed(_ watch: YapPoseWatch) -> Bool {
        // With a meeting playing, or a quote waiting to be heard, the ear is for listening.
        let isClaimed = !claims.isEmpty || isPlaybackAsking || !earWaits.isEmpty
        return YapScreenAwakePolicy.serves(watch, isClaimed: isClaimed, appActivity: activity)
    }

    private var servedWatches: [YapPoseWatch] {
        poseWatchers.values.map(\.watch).filter(isServed)
    }

    private var isNear: Bool? {
        guard isSensorOn, let sensorOnSince else { return false }
        if UIDevice.current.proximityState { return true }
        return ProcessInfo.processInfo.systemUptime - sensorOnSince < YapRaisePoseEngine.sensorWarmUp ? nil : false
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
            isRecording: isRecording, appActivity: activity, isRaiseServed: servedWatches.contains(.raise)
        )
        if isHeldAtEar, servedWatches.contains(.raise) { decision.keepAwake = true }
        apply(decision)
    }

    private func apply(_ decision: YapScreenAwakeDecision) {
        // Letting go is always done, whatever this believes it had set.
        guard decision != applied || decision == .released else { return }
        applied = decision
        Self.setScreen(decision)
        sensorOnSince = isSensorOn ? sensorOnSince ?? ProcessInfo.processInfo.systemUptime : nil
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

    /// - Parameter isForScreen: the screen wants it. The others are asked for here.
    private func readMotion(_ isForScreen: Bool) {
        readsForScreen = isForScreen
        if !isForScreen {
            // An old reading says nothing about how the iPhone lies the next time.
            gravityZ = nil
            tilt.reset()
            screenReadAt = nil
        }
        guard let interval = YapScreenAwakePolicy.motionInterval(
            readsForScreen: isForScreen, serving: servedWatches
        ) else {
            if motion.isDeviceMotionActive {
                motion.stopDeviceMotionUpdates()
            }
            return
        }
        guard motion.isDeviceMotionAvailable else { return }
        if motion.deviceMotionUpdateInterval != interval {
            motion.deviceMotionUpdateInterval = interval
        }
        guard !motion.isDeviceMotionActive else { return }
        motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            MainActor.assumeIsolated {
                // One that was on its way when motion was stopped is not used.
                guard let self, self.motion.isDeviceMotionActive, let sample else { return }
                self.take(sample)
            }
        }
    }

    private func take(_ sample: CMDeviceMotion) {
        let gravity = sample.gravity
        // The screen goes by two readings a second, however many there are for somebody else:
        // how long the iPhone has been steady is counted in them.
        let taken = servedWatches.isEmpty
            ? sample.timestamp : YapScreenAwakePolicy.screenReading(at: sample.timestamp, last: screenReadAt)
        if readsForScreen, let taken {
            screenReadAt = taken
            gravityZ = gravity.z
            tilt.add(x: gravity.x, y: gravity.y, z: gravity.z)
            refresh()
        }
        guard !poseWatchers.isEmpty else { return }
        let pose = Pose(gravity: (gravity.x, gravity.y, gravity.z), isNear: isNear, uptime: sample.timestamp)
        // A copy: whoever is told may stop watching.
        for watcher in Array(poseWatchers.values) where isServed(watcher.watch) {
            watcher.take(pose)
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
