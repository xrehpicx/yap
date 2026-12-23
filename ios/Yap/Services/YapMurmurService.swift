import AVFAudio
import CallKit
import Combine
import UIKit
import YapCore

/// Yap's side of the sensors the keyboard may not have: Murmur, which is here, and Backbeat, which
/// `YapBackbeatListener` reads.
///
/// Nothing is read until a keyboard asks for it (`YapSensorLease`), and only for as long as it goes
/// on asking. A Darwin notification is no proof of anything, so the keyboard's own word in the App
/// Group, that it is up in an ordinary field, is asked for as well, and the switch and Privacy Lock
/// as they are saved.
///
/// Murmur: lifted to the ear, Yap listens; lowered, the words go to the keyboard's bar and wait there
/// behind Insert and Discard. The microphone is the dictation's (`YapAppModel.startMurmur`), and is
/// let go of as any dictation lets go of it: this holds no audio session of its own.
@MainActor
final class YapMurmurService {
    static let shared = YapMurmurService()

    private weak var model: YapAppModel?
    private let id = UUID()
    private let calls = CXCallObserver()
    private let asked = YapSensorChannel(.lease)
    private let said = YapSensorChannel(.murmur)
    private var lease: YapSensorLease?
    private var pose = YapMurmurPose()
    private var session = YapMurmurSession()
    private var watching: YapPoseWatch?
    private var housekeeping: Task<Void, Never>?
    private var cleanUp: Task<Void, Never>?
    private var lock: AnyCancellable?
    private var following: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private var saidAt: TimeInterval = 0
    private var readAt: TimeInterval = 0
    /// Of what is being murmured now: the recognizer, or the detector of voices, had something.
    private var hasHeardSpeech = false
    /// By the notifications, and not asked: iOS still calls Yap active as it tells it that it is not.
    private var isInFront = UIApplication.shared.applicationState == .active

    private init() {}

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func attach(to model: YapAppModel) {
        self.model = model
        handoff?.remove()
        asked.observe { [weak self] in self?.keyboardAsked($0) }
        // In the turn the lock goes on in, before the setting itself has changed.
        lock = model.$settings.map(\.privacyLockEnabled).removeDuplicates().sink { [weak self] isLocked in
            guard isLocked, let self else { return }
            self.end()
            self.watch(nil)
        }
        guard observers.isEmpty else { return }
        for (name, isInFront) in [
            (UIApplication.didBecomeActiveNotification, true), (UIApplication.didEnterBackgroundNotification, false)
        ] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isInFront != isInFront else { return }
                    // Another app is in front now, and with it another field.
                    self.isInFront = isInFront
                    self.end()
                    self.settle()
                }
            })
        }
    }

    private var handoff: YapMurmurHandoff? { model.map { YapMurmurHandoff(directory: $0.store.containerURL) } }

    // MARK: - What the Keyboard Asks

    private func keyboardAsked(_ rawValue: UInt64) {
        lease = YapSensorLease(rawValue, now: Self.now())
        settle()
        guard lease != nil, housekeeping == nil else { return }
        housekeeping = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self?.session.phase == .idle ? 1 : 0.25))
                guard !Task.isCancelled, let self, self.keepHouse() else { return }
            }
        }
    }

    /// Returns whether there is still something to look after.
    private func keepHouse() -> Bool {
        let now = Self.now()
        if session.phase != .idle, YapScreenAwakeCoordinator.shared.isEarForListening { end() }
        // Nobody would notice it being lowered any more. What was said is kept.
        if now - readAt > 2 { carryOut(session.lower(at: now)) }
        carryOut(session.tick(at: now, hasHeardSpeech: hasHeardSpeech))
        if session.phase == .listening, now - saidAt >= YapMurmurSignal.renewal { say(.listening) }
        settle()
        guard lease == nil else { return true }
        housekeeping = nil
        return false
    }

    /// Reads what is asked for and may be read, and nothing else.
    private func settle() {
        if let held = lease, Self.now() >= held.until { lease = nil }
        let silent = model?.keyboardPreferences.customization.silent ?? .default
        let isKeyboardUp = lease != nil && model?.store.loadActiveKeyboardPresence()?.canReceive() == true
        let wants = isKeyboardUp ? lease?.wants ?? [] : []

        let hearsTaps = wants.contains(.backbeat) && silent.isOn(.backbeat)
        YapBackbeatListener.shared.listen(hearsTaps, sensitivity: silent.backbeatSensitivity)

        let murmurs = wants.contains(.murmur) && silent.isOn(.murmur) && isLockOff
        if !murmurs || session.phase != .idle && session.field != lease?.field { end() }
        // In front the proximity sensor is there to be asked. Behind another app iOS does not run it.
        watch(murmurs ? (isInFront ? .raise : .flip) : nil)
    }

    private var isLockOff: Bool {
        guard let model else { return false }
        return !model.settings.privacyLockEnabled && model.store.isPrivacyLockConfirmedOff()
    }

    private func watch(_ next: YapPoseWatch?) {
        guard next != watching else { return }
        watching = next
        pose = YapMurmurPose()
        // `YapEarTape` goes first: with a turn picked, the coordinator tells no raise.
        if let next {
            YapScreenAwakeCoordinator.shared.watchPose(id, next) { [weak self] in self?.take($0) }
        } else {
            YapScreenAwakeCoordinator.shared.stopWatchingPose(id)
        }
    }

    // MARK: - At the Ear

    private func take(_ reading: YapScreenAwakeCoordinator.Pose) {
        readAt = Self.now()
        let gravity = reading.gravity
        switch pose.reading(
            x: gravity.x, y: gravity.y, z: gravity.z, usesProximity: watching == .raise, isNear: reading.isNear, uptime: reading.uptime
        ) {
        case .raised: raised()
        case .lowered: carryOut(session.lower(at: Self.now()))
        case nil: break
        }
    }

    private func raised() {
        guard let model, let lease, lease.wants.contains(.murmur) else { return }
        let silent = model.keyboardPreferences.customization.silent
        let circumstances = YapMurmurCircumstances(
            isSwitchedOn: silent.isOn(.murmur), isPrivacyLockConfirmedOff: isLockOff,
            // Never asked for from here: a prompt is no use to someone with the iPhone at the ear.
            isMicrophoneAllowed: AVAudioApplication.shared.recordPermission == .granted,
            canStartMicrophone: isInFront || model.speechService.isEngineHot,
            isOnCall: calls.calls.contains { !$0.hasEnded },
            isAudioPlaying: YapAudiblePlayback.shared.isPlaying || AVAudioSession.sharedInstance().isOtherAudioPlaying,
            isDictating: model.isDictating || model.isPolishingDictation, isRecordingMeeting: model.activeMeeting != nil,
            isEarForListening: YapScreenAwakeCoordinator.shared.isEarForListening
        )
        guard session.raise(
            field: lease.field, isSure: watching == .raise, profile: .chosen(in: silent), at: Self.now(), in: circumstances
        ) else { return }
        hasHeardSpeech = false
        model.startMurmur { [weak self] in self?.wordsArrived($0) }
        guard model.isDictating, session.phase == .listening else {
            end()
            return
        }
        yapLog(.app, "murmur.started", ["front": isInFront])
        if isInFront { YapScreenAwakeCoordinator.shared.holdAtEar(true) }
        say(.listening)
        model.$audioLevel.sink { [weak self] in self?.session.level($0, at: Self.now()) }.store(in: &following)
        model.dictationMoments.sink { [weak self] moment in
            guard let self else { return }
            switch moment {
            case .heardSpeech: self.hasHeardSpeech = true
            case .recordingEnded:
                self.session.recordingEnded(at: Self.now())
                self.letGoOfEar()
            }
        }.store(in: &following)
    }

    private func carryOut(_ command: YapMurmurSession.Command?) {
        switch command {
        case .finish:
            letGoOfEar()
            yapLog(.app, "murmur.lowered")
            model?.stopDictation()
        case .discard:
            letGoOfEar()
            yapLog(.app, "murmur.discarded")
            model?.cancelDictation()
        case nil: break
        }
    }

    /// The keys are keys again.
    private func letGoOfEar() {
        guard !following.isEmpty else { return }
        following = []
        YapScreenAwakeCoordinator.shared.holdAtEar(false)
        say(.none)
    }

    /// Whatever is going on is over, and nothing of it is kept.
    private func end() {
        carryOut(session.end())
        letGoOfEar()
        cleanUp?.cancel()
        cleanUp = nil
        handoff?.remove()
    }

    private func wordsArrived(_ text: String?) {
        letGoOfEar()
        guard let field = session.wordsArrived(isEmpty: text?.isEmpty ?? true), let text, field == lease?.field,
              handoff?.leave(text, for: field, isPrivacyLocked: !isLockOff) == true else { return }
        say(.ready, field: field)
        // A keyboard that did not fetch them will not.
        cleanUp?.cancel()
        cleanUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(YapMurmurHandoff.lifetime))
            if !Task.isCancelled { self?.handoff?.remove() }
        }
    }

    private func say(_ phase: YapMurmurSignal.Phase, field: UInt32? = nil) {
        guard let field = field ?? lease?.field else { return }
        saidAt = Self.now()
        said.post(YapMurmurSignal(field: field, phase: phase, until: saidAt + YapMurmurSignal.duration).rawValue)
    }
}
