import AVFAudio
import CallKit
import Combine
import SwiftUI
import YapCore

// The two things that can be done with Yap by moving the iPhone. Both are off unless they were
// switched on. What counts as which is `YapRaisePoseEngine`'s to say, and the sensors are
// `YapScreenAwakeCoordinator`'s: nothing here switches either of them.

// MARK: - Raise to Talk

/// Lift the iPhone to the ear on the Dictation page to dictate, and lower it to finish.
///
/// The dictation is the one a tap on the microphone starts: the page hands over what its button
/// does, and there is no other way to start one from here. More stands in the way of a lift than
/// of a tap, as it may not have been meant (`YapRaiseDictation.Circumstances`): with Privacy Lock
/// on it starts nothing, and what it started is thrown away the moment the lock comes on, until
/// its words have been delivered. `YapAppModel` sees to that: this page may be gone by then.
@MainActor
final class YapRaiseToTalk: ObservableObject {
    private let id = UUID()
    private lazy var calls = CXCallObserver()
    private var pose = YapRaisePoseEngine()
    private var dictation = YapRaiseDictation()
    private var isAsked = false
    private var isWatching = false
    /// Until the settings have said otherwise.
    private var isLocked = true
    private weak var model: YapAppModel?
    private var start: () -> Void = {}
    private var lock: AnyCancellable?
    private var following: Set<AnyCancellable> = []
    private var silence: Task<Void, Never>?

    deinit {
        let id = id
        Task { @MainActor in YapScreenAwakeCoordinator.shared.stopWatchingPose(id) }
    }

    /// - Parameters:
    ///   - isAsked: it is switched on, and the Dictation page is what the user is looking at.
    ///   - start: what a tap on the microphone does.
    func watch(_ isAsked: Bool, model: YapAppModel, start: @escaping () -> Void) {
        self.start = start
        self.isAsked = isAsked
        if self.model !== model {
            self.model = model
            // Here and not by way of the page, which is told a frame later, if it is drawn at
            // all: at the ear the screen is off.
            lock = model.$settings.map(\.privacyLockEnabled).removeDuplicates().sink { [weak self] in
                self?.lockChanged($0)
            }
        }
        settle()
    }

    private func settle() {
        guard let model else { return }
        // The sensor blanks the screen under a hand, so it is on only where a lift could start
        // something, and for as long as it takes to notice the end of what one did start.
        let isWanted = isAsked && !isLocked && Self.isMicrophoneAllowed && (dictation.isRunning || !model.isDictating)
        guard isWanted != isWatching else { return }
        isWatching = isWanted
        if isWanted {
            pose = YapRaisePoseEngine()
            YapScreenAwakeCoordinator.shared.watchPose(id, .raise) { [weak self] in self?.take($0) }
        } else {
            YapScreenAwakeCoordinator.shared.stopWatchingPose(id)
            // Nobody would notice it being lowered from here on. What was said is kept.
            lowered()
        }
    }

    /// Told before the setting itself has changed, so it is what is passed here that counts.
    private func lockChanged(_ isLocked: Bool) {
        self.isLocked = isLocked
        // Let go of, so that `settle` does not finish it: `YapAppModel` throws it away, in this
        // same turn, as it does one that was lowered and is still being read.
        if isLocked, dictation.isRunning { ended() }
        settle()
    }

    /// Never asked for from here: a prompt is no use to someone with the iPhone at the ear.
    private static var isMicrophoneAllowed: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    private func take(_ reading: YapScreenAwakeCoordinator.Pose) {
        if let isNear = reading.isNear {
            pose.proximity(isNear: isNear, uptime: reading.uptime)
        }
        let gravity = reading.gravity
        switch pose.deviceGravity(x: gravity.x, y: gravity.y, z: gravity.z, uptime: reading.uptime) {
        case .raised: raised()
        case .lowered: lowered()
        case .faceDown, .faceUp, nil: break
        }
    }

    private func raised() {
        guard let model else { return }
        let circumstances = YapRaiseDictation.Circumstances(
            isMicrophoneAllowed: Self.isMicrophoneAllowed,
            isOnCall: calls.calls.contains { !$0.hasEnded },
            isPrivacyLocked: isLocked || model.settings.privacyLockEnabled,
            // Asked now, of the players themselves. Through headphones none of them wants the
            // proximity sensor, and the coordinator knows nothing of it.
            isAudioPlaying: YapAudiblePlayback.shared.isPlaying || AVAudioSession.sharedInstance().isOtherAudioPlaying
        )
        guard dictation.raise(isDictating: model.isDictating, in: circumstances) else { return }
        start()
        guard model.isDictating else {
            dictation.recordingEnded()
            return
        }
        model.dictationWasRaised()
        yapLog(.app, "raise.started")
        YapScreenAwakeCoordinator.shared.holdAtEar(true)
        model.dictationMoments.sink { [weak self] moment in
            switch moment {
            case .heardSpeech: self?.heardSpeech()
            case .recordingEnded: self?.ended()
            }
        }.store(in: &following)
        // Whatever is said about it next is that it is over, or that another took its place.
        model.$isDictating.dropFirst().sink { [weak self] _ in self?.ended() }.store(in: &following)
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(YapRaisePoseEngine.silenceLimit))
            if !Task.isCancelled { self?.discardIfSilent() }
        }
    }

    private func lowered() {
        guard dictation.lower(isOwnDictation: model?.isDictating == true) else { return }
        ended()
        yapLog(.app, "raise.lowered")
        model?.stopDictation()
    }

    private func heardSpeech() {
        dictation.heardSpeech()
        stopSilenceTimer()
    }

    /// Up for a while without a word: it was not meant. The level is asked once more, as it is
    /// reported only ten times a second.
    private func discardIfSilent() {
        guard dictation.awaitsSpeech, model?.speechService.hasDictationHeardSpeech != true,
              dictation.lower(isOwnDictation: model?.isDictating == true) else { return }
        ended()
        yapLog(.app, "raise.silent")
        model?.cancelDictation()
    }

    /// Nothing more is to be recorded. What was is on its way to be read, out of reach of the
    /// silence timer and not of Privacy Lock.
    private func ended() {
        dictation.recordingEnded()
        following = []
        stopSilenceTimer()
        YapScreenAwakeCoordinator.shared.holdAtEar(false)
    }

    private func stopSilenceTimer() {
        silence?.cancel()
        silence = nil
    }
}

private struct YapRaiseToTalkPage: ViewModifier {
    /// What there is to know before the sensors are asked for.
    private struct Request: Equatable {
        var isWanted: Bool
        var isDictating: Bool
    }

    let isUncovered: Bool
    let start: () -> Void

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var raise = YapRaiseToTalk()
    @State private var isOnScreen = false
    @State private var isCameraUp = false
    @State private var isLipReading = false

    private var request: Request {
        Request(
            // Not during a meeting: a dictation pauses it, and a lift that was not meant would
            // cost what is being said.
            isWanted: model.settings.raiseToTalk && isOnScreen && isUncovered && scenePhase == .active
                && !isCameraUp && !isLipReading && model.quickDictate == nil && model.activeMeeting == nil,
            isDictating: model.isDictating
        )
    }

    func body(content: Content) -> some View {
        content
            .onAppear { isOnScreen = true }
            .onDisappear {
                isOnScreen = false
                // Now: a view that is gone is not told that something changed.
                raise.watch(false, model: model, start: start)
            }
            .onReceive(YapVisualCaptureService.shared.$isCameraPresented) { isCameraUp = $0 }
            .onReceive(YapLipReadingService.shared.$isPresented) { isLipReading = $0 }
            .onChange(of: request, initial: true) { _, request in
                raise.watch(request.isWanted, model: model, start: start)
            }
    }
}

extension View {
    /// Raise to Talk, while this page is up and Yap is the app being used.
    ///
    /// - Parameters:
    ///   - isUncovered: nothing of the page's own is over it, and nobody is typing.
    ///   - start: what a tap on the microphone does.
    func yapRaiseToTalk(isUncovered: Bool, start: @escaping () -> Void) -> some View {
        modifier(YapRaiseToTalkPage(isUncovered: isUncovered, start: start))
    }
}

// MARK: - Flip to Pause

/// Turn the iPhone face down to pause Ambient Listening, and back over to carry on. Works with
/// the screen off: Ambient Listening keeps Yap running, paused or not.
@MainActor
final class YapFlipToPause {
    /// Told `true` to pause and `false` to lift that pause, and only when it changes.
    var onChange: (Bool) -> Void = { _ in }

    private let id = UUID()
    /// How things stand, asked at every reading and not remembered.
    private let situation: () -> YapFlipPause.Situation
    private var pose = YapRaisePoseEngine()
    private var pause = YapFlipPause()
    private var isWatching = false

    init(situation: @escaping () -> YapFlipPause.Situation) {
        self.situation = situation
    }

    /// Let go of, it leaves nobody reading motion for it.
    deinit {
        let id = id
        Task { @MainActor in YapScreenAwakeCoordinator.shared.stopWatchingPose(id) }
    }

    /// Something of `situation` has changed.
    func refresh() {
        let isWanted = situation().isWatching
        if isWanted != isWatching {
            isWatching = isWanted
            pose = YapRaisePoseEngine()
            if isWanted {
                YapScreenAwakeCoordinator.shared.watchPose(id, .flip) { [weak self] in self?.take($0) }
            } else {
                YapScreenAwakeCoordinator.shared.stopWatchingPose(id)
            }
        }
        update(nil)
    }

    private func take(_ reading: YapScreenAwakeCoordinator.Pose) {
        let gravity = reading.gravity
        update(pose.deviceGravity(x: gravity.x, y: gravity.y, z: gravity.z, uptime: reading.uptime))
    }

    private func update(_ event: YapRaisePoseEngine.Event?) {
        guard let isPaused = pause.update(event: event, isFaceDown: pose.isFaceDown, in: situation()) else { return }
        onChange(isPaused)
    }
}
