import CoreMotion
import Foundation
import YapCore

/// Two taps on the back of the iPhone keep the moment, in the meeting that is being recorded.
/// `YapKnockDetector` says what a knock is. Off until it is switched on in the meeting's menu,
/// and motion is only read while the meeting's page is up and the app is in front.
///
/// While the keyboard has the back of the iPhone for Space, two taps are two Spaces and no moment.
@MainActor
final class YapKnockToKeep {
    static let settingKey = "yap.knock-to-keep"

    private let motion = CMMotionManager()
    private let queue = OperationQueue.oneSampleAtATime()

    deinit { motion.stopDeviceMotionUpdates() }

    /// Starts, or stops when `isWanted` is false. `isLocked` is Privacy Lock as it is now: the
    /// detector hears nothing under it.
    func listen(_ isWanted: Bool, isLocked: Bool, onKnock: @escaping @MainActor () -> Void) {
        motion.stopDeviceMotionUpdates()
        guard isWanted, !isLocked, motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.01
        let locks = YapSeamlessPrivacyState(privacyLockEnabled: isLocked, vaultLocked: false)
        var detector = YapKnockDetector(tuning: .deviceTap)
        // The queue takes one sample at a time, so the detector is only ever used by one.
        motion.startDeviceMotionUpdates(to: queue) { sample, _ in
            guard let sample else { return }
            let push = sample.userAcceleration
            let strength = YapKnockDetector.magnitude(x: push.x, y: push.y, z: push.z)
            guard let knock = detector.ingest(strength: strength, at: sample.timestamp, locks: locks) else { return }
            Task { @MainActor in
                let isBackbeat = YapBackbeatListener.shared.wasListening(at: knock.firstKnockAt)
                guard YapBackTapOwner.owner(isBackbeatListening: isBackbeat, isKnockWanted: true) == .knockToKeep else { return }
                onKnock()
            }
        }
    }
}

private extension OperationQueue {
    static func oneSampleAtATime() -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }
}

/// Backbeat: hears single taps on the back of the iPhone for the keyboard, which has no motion
/// framework, and says when each one was. `YapBackbeatDetector` says what a tap is.
///
/// Motion is read while a keyboard asks for it (`YapMurmurService`), or while the grip is learned, and
/// for neither with Privacy Lock on.
@MainActor
final class YapBackbeatListener {
    static let shared = YapBackbeatListener()

    private static let gripKey = "yap.backbeat.grip"

    private let motion = CMMotionManager()
    private let queue = OperationQueue.oneSampleAtATime()
    private let channel = YapSensorChannel(.backbeat)
    /// What is read for the keyboard, and what for the page that learns the grip, which goes first.
    private var keyboardTuning: YapBackbeatDetector.Tuning?
    private var learning: (tuning: YapBackbeatDetector.Tuning, take: @MainActor (YapBackbeatTap) -> Void)?
    private var running: YapBackbeatDetector.Tuning?
    /// Goes up with every start and stop: a tap that was on its way then is not used.
    private var generation = 0
    private var stoppedAt: TimeInterval = -.infinity
    /// Whether Privacy Lock is known to be off. Until somebody says so, it is not.
    var isLockConfirmedOff: @MainActor () -> Bool = { false }

    private init() {}

    var isAvailable: Bool { motion.isDeviceMotionAvailable }

    /// How this iPhone is held, once it was learned. On this iPhone, and only Yap reads it.
    var grip: YapBackbeatGrip? {
        get {
            UserDefaults.standard.data(forKey: Self.gripKey).flatMap { try? JSONDecoder().decode(YapBackbeatGrip.self, from: $0) }
        }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.gripKey) }
    }

    func listen(_ isWanted: Bool, sensitivity: Double) {
        let next = isWanted ? YapBackbeatDetector.Tuning(sensitivity: sensitivity, grip: grip) : nil
        guard next != keyboardTuning else { return }
        if keyboardTuning != nil, next == nil { stoppedAt = ProcessInfo.processInfo.systemUptime }
        keyboardTuning = next
        settle()
    }

    /// For the page that learns the grip: `take` is told each tap, and the keyboard is told none.
    func learn(_ tuning: YapBackbeatDetector.Tuning, _ take: @escaping @MainActor (YapBackbeatTap) -> Void) {
        learning = (tuning, take)
        settle()
    }

    func stopLearning() {
        learning = nil
        settle()
    }

    /// Nothing is read for anybody any more, before this returns.
    func stop() {
        learning = nil
        listen(false, sensitivity: 0)
        settle()
    }

    /// Whether the taps at `time` were the keyboard's.
    func wasListening(at time: TimeInterval) -> Bool { keyboardTuning != nil || time <= stoppedAt }

    private func settle() {
        let wanted = learning?.tuning ?? keyboardTuning
        // The only place that starts motion here, and so the one that asks.
        let next = wanted != nil && isLockConfirmedOff() ? wanted : nil
        guard next != running else { return }
        generation += 1
        motion.stopDeviceMotionUpdates()
        running = nil
        guard let next, motion.isDeviceMotionAvailable else { return }
        running = next
        motion.deviceMotionUpdateInterval = 0.01
        var detector = YapBackbeatDetector(tuning: next)
        let started = generation
        // One sample at a time, as above.
        motion.startDeviceMotionUpdates(to: queue) { [weak self] sample, _ in
            guard let sample else { return }
            let push = sample.userAcceleration
            guard let tap = detector.ingest(x: push.x, y: push.y, z: push.z, at: sample.timestamp) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(tap, from: started) } }
        }
    }

    private func take(_ tap: YapBackbeatTap, from started: Int) {
        guard started == generation else { return }
        guard isLockConfirmedOff() else { return stop() }
        if let learning { learning.take(tap) } else { channel.post(tap.at.bitPattern) }
    }
}
