import AVFoundation
import CallKit
import SwiftUI
import UIKit
import YapCore

/// Hold the iPhone to the ear on a turn of a saved meeting, and hear the five seconds it was
/// said in. `YapLiftToEarSourceTapeEngine` decides which five and when; this reads the sensor,
/// plays the file, and is never heard out loud: before the first sound the earpiece or the
/// headphones have to have it.
///
/// The sensor is `YapScreenAwakeCoordinator`'s. It is on only for a short while after a turn was
/// picked, so that a hand at the top of the screen does not blank it all the time.
@MainActor
final class YapEarTape: ObservableObject {
    /// How long a picked turn waits to be lifted.
    static let waitsFor: TimeInterval = 45

    /// A turn is picked, and the iPhone can be lifted.
    @Published private(set) var isWaiting = false
    @Published private(set) var isPlaying = false

    /// As it is at the moment it is asked.
    var gate: () -> YapPY2Gate = { .unknown }
    var isMicrophoneInUse: () -> Bool = { true }
    var releaseAudioSession: @Sendable (YapAudioSessionClaims.Claim) -> Void = { _ in }

    private let id = UUID()
    private let calls = CXCallObserver()
    private var engine = YapLiftToEarSourceTapeEngine()
    private var selection: YapSourceTapeSelection?
    private var url: URL?
    private var duration: Double = 0
    private var player: AVAudioPlayer?
    private var claim: YapAudioSessionClaims.Claim?
    private var expiry: Task<Void, Never>?
    private var ending: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init() {
        YapAudiblePlayback.shared.register(self) { [weak self] in self?.isPlaying == true }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        if let claim { releaseAudioSession(claim) }
        let id = id
        Task { @MainActor in YapScreenAwakeCoordinator.shared.waitForEar(id, false) }
    }

    /// `turn` was picked on the page of `meeting`.
    func pick(turn: UUID, of turns: [YapTranscriptTurn], meeting: UUID) {
        guard gate().isOpen, !isMicrophoneInUse(), let stored = YapMeetingAudioRecorder.stored(for: meeting),
              let picked = YapSourceTapeSelection(turn: turn, of: turns, timeline: stored.timeline) else {
            letGo()
            return
        }
        (selection, url, duration) = (picked, stored.url, stored.timeline.duration)
        observe()
        YapScreenAwakeCoordinator.shared.waitForEar(id, true)
        update()
        isWaiting = YapLiftToEarSourceTapeEngine.decide(input).window != nil
        guard isWaiting else {
            letGo()
            return
        }
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.waitsFor))
            guard !Task.isCancelled, let self else { return }
            // At the ear: it goes when it is put down again.
            while self.isPlaying, !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
            if !Task.isCancelled { self.letGo() }
        }
    }

    /// The page is gone, the meeting plays as a whole, or Privacy Lock came on.
    func letGo() {
        expiry?.cancel()
        selection = nil
        // Tells the engine that nothing is picked, which stops what is playing.
        update()
        stop()
        url = nil
        isWaiting = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        YapScreenAwakeCoordinator.shared.waitForEar(id, false)
    }

    private var input: YapSourceTapeInput {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return YapSourceTapeInput(
            ear: YapScreenAwakeCoordinator.shared.isSensorOn
                ? (UIDevice.current.proximityState ? .held : .away) : .unknown,
            selection: selection, audioDuration: duration,
            route: YapAudioOutputRoute(ports: outputs.map(\.portType.rawValue), names: outputs.map(\.portName)),
            gate: gate(), isCallActive: calls.calls.contains { !$0.hasEnded }, isDictationActive: isMicrophoneInUse(),
            uptime: ProcessInfo.processInfo.systemUptime
        )
    }

    private func observe() {
        guard observers.isEmpty else { return }
        for name in [
            UIDevice.proximityStateDidChangeNotification, AVAudioSession.routeChangeNotification,
            AVAudioSession.interruptionNotification, UIApplication.didEnterBackgroundNotification
        ] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    name == UIApplication.didEnterBackgroundNotification ? self.letGo() : self.update()
                }
            })
        }
    }

    /// Something changed, or the tape is over.
    func update() {
        switch engine.update(input) {
        case .none: break
        case .pause:
            player?.pause()
            isPlaying = false
        case .stop: stop()
        case .play(_, let from, _): play(from: Double(from) / 1_000)
        }
        ending?.cancel()
        guard let end = engine.finishesAt else { return }
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end - ProcessInfo.processInfo.systemUptime)))
            if !Task.isCancelled { self?.update() }
        }
    }

    private func play(from seconds: Double) {
        guard let url, switchSessionOn(), let player = try? AVAudioPlayer(contentsOf: url) else {
            stop()
            return
        }
        self.player = player
        player.currentTime = seconds
        isPlaying = player.play()
        if !isPlaying { stop() }
    }

    private func stop() {
        player?.stop()
        player = nil
        isPlaying = false
        guard let claim else { return }
        self.claim = nil
        // Something started listening meanwhile: the session is theirs.
        if !isMicrophoneInUse() { releaseAudioSession(claim) }
    }

    /// The earpiece is only to be had with `.playAndRecord`. Nothing is recorded. False when the
    /// sound would come out of anything somebody else can hear.
    private func switchSessionOn() -> Bool {
        guard !isMicrophoneInUse() else { return false }
        if claim == nil {
            // One that is being switched off this moment is not waited for: lifted again, it plays.
            let (claim, mustWait) = YapAudioSessionClaims.shared.claim { _ in }
            self.claim = claim
            guard !mustWait else { return false }
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.allowBluetoothA2DP])
            try session.setActive(true)
        } catch {
            yapLog(.audio, "ear_tape.session_refused", ["code": YapDiagnosticLog.code(for: error)])
            return false
        }
        return YapPlaybackEar.isPrivate(outputs: session.currentRoute.outputs.map(\.portType.rawValue))
    }
}

/// What can be done with the turn that was picked, for as long as it can.
struct YapEarTapeHint: View {
    @ObservedObject var tape: YapEarTape

    var body: some View {
        if tape.isWaiting {
            Label(
                tape.isPlaying ? "Playing in your ear" : "Hold to your ear to hear this",
                systemImage: tape.isPlaying ? "ear.fill" : "ear"
            )
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 10)
            .transition(.opacity)
            .accessibilityIdentifier("meeting_detail_ear_tape")
        }
    }
}
