import AVFoundation
import Combine
import CoreMotion
import UIKit
import YapCore

/// The head motion of AirPods, for "Nod to Keep". When Yap asks and what it asks about is
/// `YapNodToKeep`'s to say, and what a nod is `YapHeadGestureController`'s: this has the sensor.
///
/// The sensor is on while a question is on the screen and at no other time. It goes off, and the
/// question with it, the moment Privacy Lock comes on, the headphones are taken out, Yap leaves the
/// screen or nothing is being listened to any more. No reading is kept, logged or sent.
@MainActor
final class YapHeadphoneMotionService: NSObject, ObservableObject {
    static let shared = YapHeadphoneMotionService()

    /// What Yap is asking about, until it is answered or its time is up.
    @Published private(set) var offer: YapNodToKeep.Offer?
    /// Head motion is switched off for Yap in the iPhone's Settings.
    @Published private(set) var isDenied = false

    private weak var app: YapAppModel?
    /// Made when it is first needed. Somebody who never turns this on has no motion manager.
    private lazy var motion: CMHeadphoneMotionManager = {
        let motion = CMHeadphoneMotionManager()
        motion.delegate = self
        return motion
    }()
    private var gestures = YapHeadGestureController()
    /// The question is open for the sensor too. It opens on the first reading, by that reading's
    /// clock: headphones have one of their own.
    private var isReading = false
    private var asked: Set<UUID> = []
    private var lastAskedAt: Date?
    private var isSceneActive = false
    /// Until the settings have said otherwise.
    private var isLocked = true
    private var timeLimit: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()

    func attach(to app: YapAppModel) {
        self.app = app
        subscriptions.removeAll()
        // Told before the setting itself has changed, so it is what is passed here that counts.
        app.$settings.map(\.privacyLockEnabled).removeDuplicates()
            .sink { [weak self] locked in
                self?.isLocked = locked
                if locked { self?.close() }
            }
            .store(in: &subscriptions)
        app.$settings.map(\.nodToKeepEnabled).removeDuplicates()
            .sink { [weak self] isOn in if !isOn { self?.close() } }
            .store(in: &subscriptions)
        // A turn later, when whatever changed is done changing.
        app.$turns.map(\.last?.id).removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.considerAsking() }
            .store(in: &subscriptions)
        Publishers.CombineLatest4(app.$activeMeeting.map { $0?.id }, app.$isMeetingPaused, app.$isAmbientListening, app.$isDictating)
            .map { _ in () }.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.closeUnlessAllowed() }
            .store(in: &subscriptions)
        let center = NotificationCenter.default
        center.publisher(for: AVAudioSession.routeChangeNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.closeUnlessAllowed() }
            .store(in: &subscriptions)
        isSceneActive = UIApplication.shared.applicationState == .active
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.isSceneActive = true }
            .store(in: &subscriptions)
        center.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.isSceneActive = false
                self?.close()
            }
            .store(in: &subscriptions)
    }

    // MARK: - Asking

    private var isAllowed: Bool {
        guard let app, !isLocked else { return false }
        let isListening = !app.isDictating
            && (app.activeMeeting != nil ? !app.isMeetingPaused : app.isAmbientListening && !app.isAmbientPaused)
        // The route last: asking the audio session for it can take a moment.
        guard app.settings.nodToKeepEnabled, isListening, isSceneActive else { return false }
        return YapNodToKeep.isAllowed(.init(
            isSwitchedOn: true, isPrivacyLocked: false, route: route, isListening: true, isSceneActive: true
        ))
    }

    private var route: YapAudioOutputRoute {
        #if DEBUG && targetEnvironment(simulator)
        // There are no headphones here. `-YapSampleAirPods` is for looking at the question.
        if ProcessInfo.processInfo.arguments.contains("-YapSampleAirPods") { return .airPods }
        #endif
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return YapAudioOutputRoute(ports: outputs.map(\.portType.rawValue), names: outputs.map(\.portName))
    }

    private func considerAsking() {
        guard offer == nil, isAllowed, let app, let next = YapNodToKeep.offer(
            in: app.turns, meetingID: app.activeMeeting?.id, asked: asked, lastAskedAt: lastAskedAt, now: Date()
        ) else { return }
        asked.insert(next.id)
        lastAskedAt = Date()
        offer = next
        YapHaptics.light()
        startReading()
        timeLimit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(YapHeadGestureController.promptSeconds))
            if !Task.isCancelled { self?.close() }
        }
    }

    private func closeUnlessAllowed() {
        if offer != nil, !isAllowed || offer?.meetingID != app?.activeMeeting?.id { close() }
    }

    /// Kept or let go of, by a nod, a shake or a button.
    func answer(_ keep: Bool) {
        guard let offer else { return }
        close()
        guard keep, !isLocked else { return }
        if app?.keep(offer) != true { YapHaptics.warning() }
    }

    private func close() {
        timeLimit?.cancel()
        timeLimit = nil
        if isReading { motion.stopDeviceMotionUpdates() }
        isReading = false
        gestures.close()
        if offer != nil { offer = nil }
    }

    // MARK: - The Sensor

    private func startReading() {
        guard !isLocked, !isReading else { return }
        refreshPermission()
        guard !isDenied, motion.isDeviceMotionAvailable else { return }
        isReading = true
        let deadline = Date().addingTimeInterval(YapHeadGestureController.promptSeconds)
        // On the main queue: 25 readings a second for eight seconds, and the lock is known there.
        motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            guard let sample else { return }
            MainActor.assumeIsolated { self?.take(sample, until: deadline) }
        }
    }

    private func take(_ sample: CMDeviceMotion, until deadline: Date) {
        // One that was on its way as the question was closed.
        guard isReading, !isLocked, offer != nil else { return }
        if gestures.activePrompt == nil {
            gestures.open(.confirmOpenLoopReminder, at: sample.timestamp, for: deadline.timeIntervalSinceNow)
        }
        let turning = sample.rotationRate
        let event = gestures.process(YapHeadMotionSample(
            pitchRadPerSec: turning.x, yawRadPerSec: turning.z, timestamp: sample.timestamp
        ))
        if let event { answer(event.answer == .yes) }
    }

    // MARK: - Permission

    func refreshPermission() {
        let status = CMHeadphoneMotionManager.authorizationStatus()
        let denied = status == .denied || status == .restricted
        if isDenied != denied { isDenied = denied }
    }

    /// Asked for as the switch is turned on, and not in the middle of a meeting. iOS asks when the
    /// sensor is first started, so it is, and stopped as soon as there is an answer.
    func askForPermission() {
        refreshPermission()
        guard !isLocked, CMHeadphoneMotionManager.authorizationStatus() == .notDetermined, motion.isDeviceMotionAvailable else { return }
        motion.startDeviceMotionUpdates()
        Task { [weak self] in
            for _ in 0..<120 where CMHeadphoneMotionManager.authorizationStatus() == .notDetermined {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard let self else { return }
            if !self.isReading { self.motion.stopDeviceMotionUpdates() }
            self.refreshPermission()
        }
    }
}

extension YapHeadphoneMotionService: CMHeadphoneMotionManagerDelegate {
    nonisolated func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        Task { @MainActor in self.close() }
    }
}
