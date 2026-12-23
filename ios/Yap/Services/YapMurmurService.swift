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
/// as they are saved. `YapSensorHost` puts all of that together.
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
    private var pose = YapMurmurPose()
    private var session = YapMurmurSession()
    private var watching: YapPoseWatch?
    private var housekeeping: Task<Void, Never>?
    private var cleanUp: Task<Void, Never>?
    private var lock: AnyCancellable?
    private var voice: AnyCancellable?
    private var following: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private var saidAt: TimeInterval = 0
    /// The field that was told last. It is told of the end too, when nobody asks for it any more.
    private var toldField: UInt32?
    private var readAt: TimeInterval = 0
    /// Of what is being murmured now: the recognizer, or the detector of voices, had something.
    private var hasHeardSpeech = false
    /// In front by the notifications, and not asked: iOS still calls Yap active as it tells it that it
    /// is not.
    private var host = YapSensorHost(isInFront: UIApplication.shared.applicationState == .active)

    private init() {}

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func attach(to model: YapAppModel) {
        self.model = model
        // What a Yap that was ended left on its way to the keyboard.
        handoff?.remove()
        YapBackbeatListener.shared.isLockConfirmedOff = { [weak self] in self?.isLockOff ?? false }
        asked.observe { [weak self] in self?.keyboardAsked($0) }
        // In the turn the lock goes on in, before the setting itself has changed: so all of it is
        // stopped here, and nothing is asked again.
        lock = model.$settings.map(\.privacyLockEnabled).removeDuplicates().sink { [weak self] isLocked in
            guard isLocked, let self else { return }
            self.host.locked()
            self.stopEverything()
        }
        // Behind another app nothing outlives what it was allowed by.
        voice = Publishers.Merge3(
            model.$isAmbientListening, model.$bridgeWarmUntil.map { $0 != nil }, model.speechService.$isEngineHot
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.settle() }
        guard observers.isEmpty else { return }
        for (name, isInFront) in [
            (UIApplication.didBecomeActiveNotification, true), (UIApplication.didEnterBackgroundNotification, false)
        ] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.moved(toFront: isInFront)
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.stopEverything() } })
    }

    /// Another app is in front now, or Yap is, and with it another field. Nothing is started here: a
    /// keyboard that is up says so again within two seconds.
    private func moved(toFront isInFront: Bool) {
        guard host.isInFront != isInFront else { return }
        host.moved(toFront: isInFront)
        guard isInFront else { return stopEverything() }
        // The page that learns the grip may have started again already.
        end()
        watch(nil)
        YapBackbeatListener.shared.listen(false, sensitivity: 0)
    }

    /// Before this returns no motion is read for anybody here, the microphone is let go of, and no
    /// words are on their way.
    private func stopEverything() {
        end()
        watch(nil)
        YapBackbeatListener.shared.stop()
    }

    private var handoff: YapMurmurHandoff? { model.map { YapMurmurHandoff(directory: $0.store.containerURL) } }

    // MARK: - What the Keyboard Asks

    private func keyboardAsked(_ rawValue: UInt64) {
        host.asked(rawValue, at: Self.now())
        settle()
        guard host.lease != nil, housekeeping == nil else { return }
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
        guard host.lease == nil else { return true }
        housekeeping = nil
        return false
    }

    /// Reads what is asked for and may be read, and nothing else.
    private func settle() {
        let next = host.listening(at: Self.now()) { circumstances }
        YapBackbeatListener.shared.listen(next.hearsTaps, sensitivity: silent.backbeatSensitivity)
        if next.murmur == nil || session.phase != .idle && session.field != host.lease?.field { end() }
        watch(next.murmur)
    }

    private var silent: YapSilentTypingConfig { model?.keyboardPreferences.customization.silent ?? .default }

    private var circumstances: YapSensorHost.Circumstances {
        YapSensorHost.Circumstances(
            config: silent, isPrivacyLockConfirmedOff: isLockOff,
            isKeyboardUp: model?.store.loadActiveKeyboardPresence()?.canReceive() == true,
            // Not `isVoiceBridgeWarm`: its time may run out in the middle of a Murmur, which it waits for.
            hasVoiceSession: model.map {
                $0.isAmbientListening || $0.bridgeWarmUntil != nil && $0.speechService.isEngineHot
            } ?? false
        )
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
        guard let model, let lease = host.lease, lease.wants.contains(.murmur) else { return }
        let circumstances = YapMurmurCircumstances(
            isSwitchedOn: silent.isOn(.murmur), isPrivacyLockConfirmedOff: isLockOff,
            // Never asked for from here: a prompt is no use to someone with the iPhone at the ear.
            isMicrophoneAllowed: AVAudioApplication.shared.recordPermission == .granted,
            canStartMicrophone: host.isInFront || model.speechService.isEngineHot,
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
        yapLog(.app, "murmur.started", ["front": host.isInFront])
        if host.isInFront { YapScreenAwakeCoordinator.shared.holdAtEar(true) }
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
        say(.none, field: toldField)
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
        guard let field = session.wordsArrived(isEmpty: text?.isEmpty ?? true), let text, field == host.lease?.field,
              handoff?.leave(text, for: field, isPrivacyLockConfirmedOff: { isLockOff }) == true else { return }
        say(.ready, field: field)
        // A keyboard that did not fetch them will not.
        cleanUp?.cancel()
        cleanUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(YapMurmurHandoff.lifetime))
            if !Task.isCancelled { self?.handoff?.remove() }
        }
    }

    private func say(_ phase: YapMurmurSignal.Phase, field: UInt32? = nil) {
        guard let field = field ?? host.lease?.field else { return }
        saidAt = Self.now()
        toldField = field
        said.post(YapMurmurSignal(field: field, phase: phase, until: saidAt + YapMurmurSignal.duration).rawValue)
    }
}
