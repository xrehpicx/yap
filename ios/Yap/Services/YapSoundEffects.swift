import AVFoundation
import UIKit
import YapCore

/// Plays the sounds Yap makes as it starts and stops listening, plus live Settings previews.
///
/// A recording's audio session is never touched from here: when dictation, meeting capture, or
/// playback already owns the session (`YapSoundRoute.activeSession`), a cue goes out through it
/// untouched. Explicit previews from Sound Pack Settings (`YapSoundRoute.previewSession`) claim
/// `YapAudioSessionClaims`, activate `.playback` with `.mixWithOthers` (so tapping a pack in
/// Settings always plays audibly even when the iPhone Silent switch is on, while still mixing
/// politely with background music), and schedule a clean deferred release on the audio queue so
/// they never fight with recordings, meetings, or camera clips.
@MainActor
final class YapSoundEffects {
    static let shared = YapSoundEffects()

    /// Silent pre-roll prepended when waking a cold speaker amplifier so the initial transient
    /// is never clipped by iOS hardware amp spin-up (~20–35 ms).
    static let coldStartLeadInMilliseconds = 30.0
    /// How long a warm Settings preview session stays ready between rapid taps before releasing.
    private static let idleReleaseGraceSeconds: TimeInterval = 1.6

    /// Switches the audio session off on the audio queue, only if our claim is still current.
    /// Wired by `YapAppModel` to `speechService.releaseAudioSession(_:)`.
    var deactivateAudioSession: @Sendable (YapAudioSessionClaims.Claim) -> Void = { _ in }

    /// Zero-latency players for `.activeSession` and warm preview sessions.
    private var players: [YapSoundCue: AVAudioPlayer] = [:]
    /// Players with a short leading silence for cold-speaker preview wakeups.
    private var coldPreviewPlayers: [YapSoundCue: AVAudioPlayer] = [:]
    private var pack = YapSoundPack.default
    /// When the sound being played is over, on the system's uptime clock.
    private var endsAt: TimeInterval = 0

    /// Active Settings preview session claim, if we switched the session on.
    private var previewClaim: YapAudioSessionClaims.Claim?
    private var isPreviewSessionWarm = false
    private var isWaitingForSessionOff = false
    private var pendingPreview: PendingPreview?
    private var releaseTask: Task<Void, Never>?
    private var sequenceTask: Task<Void, Never>?
    private var hapticFollowUpTask: Task<Void, Never>?

    private struct PendingPreview {
        let cue: YapSoundCue
        let pack: YapSoundPack
        let claim: YapAudioSessionClaims.Claim
        let playHaptic: Bool
    }

    private init() {
        let center = NotificationCenter.default
        // Players do not survive a reset of the media services, and are quickly made again.
        for name in [UIApplication.didReceiveMemoryWarningNotification, AVAudioSession.mediaServicesWereResetNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.players.removeAll()
                    self?.coldPreviewPlayers.removeAll()
                    self?.isPreviewSessionWarm = false
                }
            }
        }
    }

    /// How much longer a sound is playing. The microphone engine is let go of after it: the
    /// audio session goes with the engine, and would cut the sound off.
    var remaining: TimeInterval {
        max(0, endsAt - ProcessInfo.processInfo.systemUptime)
    }

    /// Pre-warms the Settings preview audio session when Sound Pack Studio appears so the very
    /// first tap is crisp and zero-latency. Does nothing if a recording or playback is active.
    func warmPreviewSession(for pack: YapSoundPack, route: YapSoundRoute) {
        guard route == .previewSession else { return }
        if isCurrentPreviewWarm {
            _ = player(for: .press, in: pack, coldStart: false)?.prepareToPlay()
            schedulePreviewRelease(after: 4.0)
            return
        }
        releaseTask?.cancel()
        releaseTask = nil
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { [weak self] claim in
            Task { @MainActor [weak self] in
                self?.sessionSwitchedOffBeforeWarmup(claim, pack: pack)
            }
        }
        previewClaim = claim
        isPreviewSessionWarm = false
        guard !mustWait else {
            isWaitingForSessionOff = true
            return
        }
        if activatePreviewSession(for: claim) {
            _ = player(for: .press, in: pack, coldStart: false)?.prepareToPlay()
            schedulePreviewRelease(after: 4.0)
        }
    }

    /// Cancels any in-flight preview cadence and releases the Settings preview audio session once
    /// any currently playing cue finishes. Called when Sound Pack Studio disappears.
    func endPreviewSession() {
        cancelPreviewSequence()
        pendingPreview = nil
        isWaitingForSessionOff = false
        guard previewClaim != nil else { return }
        let wait = max(0.05, remaining)
        schedulePreviewRelease(after: wait)
    }

    /// Cancels any in-flight multi-cue preview sequence (e.g. Press → Release or Full Cycle)
    /// and stops currently playing preview audio so rapid taps never overlap muddily.
    func cancelPreviewSequence() {
        sequenceTask?.cancel()
        sequenceTask = nil
        hapticFollowUpTask?.cancel()
        hapticFollowUpTask = nil
        pendingPreview = nil
        stopActivePlayers()
    }

    /// Plays a timed sequence of preview cues (for example Press → Release on pack selection, or
    /// Press → Latch → Release on Full Cycle). Cancels any earlier sequence immediately.
    func playPreviewSequence(
        _ steps: [(cue: YapSoundCue, delayAfterPrevious: Duration)],
        in pack: YapSoundPack,
        routeProvider: @escaping @MainActor () -> YapSoundRoute,
        onCue: (@MainActor (YapSoundCue) -> Void)? = nil,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        cancelPreviewSequence()
        guard !steps.isEmpty else {
            onComplete?()
            return
        }
        sequenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    onComplete?()
                }
            }
            for (index, step) in steps.enumerated() {
                if index > 0 && step.delayAfterPrevious > .zero {
                    do {
                        try await Task.sleep(for: step.delayAfterPrevious)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                let route = routeProvider()
                onCue?(step.cue)
                _ = self.play(
                    step.cue,
                    in: pack,
                    through: route,
                    cancelsSequence: false,
                    playHaptic: true
                )
            }
            // Hold briefly so the final cue's visual pulse completes cleanly.
            let finalDuration = pack.duration(for: steps.last?.cue ?? .press)
            try? await Task.sleep(for: .seconds(max(0.12, finalDuration + 0.08)))
        }
    }

    /// Returns whether the sound is playing (or queued right behind an in-flight deactivation).
    @discardableResult
    func play(
        _ cue: YapSoundCue,
        in pack: YapSoundPack,
        through route: YapSoundRoute,
        cancelsSequence: Bool = true,
        playHaptic: Bool = false
    ) -> Bool {
        if cancelsSequence {
            cancelPreviewSequence()
        }
        switch route {
        case .none:
            return false
        case .activeSession:
            return startPlayback(cue, in: pack, coldStart: false, playHaptic: playHaptic)
        case .previewSession:
            return playThroughPreviewSession(cue, in: pack, playHaptic: playHaptic)
        }
    }

    // MARK: - Preview Session Coordination

    private var isCurrentPreviewWarm: Bool {
        guard isPreviewSessionWarm, let claim = previewClaim else { return false }
        return YapAudioSessionClaims.shared.isCurrent(claim)
    }

    private func playThroughPreviewSession(_ cue: YapSoundCue, in pack: YapSoundPack, playHaptic: Bool) -> Bool {
        releaseTask?.cancel()
        releaseTask = nil

        if isCurrentPreviewWarm {
            let played = startPlayback(cue, in: pack, coldStart: false, playHaptic: playHaptic)
            schedulePreviewRelease(after: max(Self.idleReleaseGraceSeconds, remaining + 0.5))
            return played
        }

        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { [weak self] claim in
            Task { @MainActor [weak self] in
                self?.previewSessionSwitchedOff(before: claim)
            }
        }
        previewClaim = claim
        isPreviewSessionWarm = false

        guard !mustWait else {
            isWaitingForSessionOff = true
            pendingPreview = PendingPreview(cue: cue, pack: pack, claim: claim, playHaptic: playHaptic)
            return true
        }

        guard activatePreviewSession(for: claim) else { return false }
        let played = startPlayback(cue, in: pack, coldStart: true, playHaptic: playHaptic)
        schedulePreviewRelease(after: max(Self.idleReleaseGraceSeconds, remaining + 0.5))
        return played
    }

    private func sessionSwitchedOffBeforeWarmup(_ claim: YapAudioSessionClaims.Claim, pack: YapSoundPack) {
        guard isWaitingForSessionOff, claim == previewClaim else { return }
        isWaitingForSessionOff = false
        guard YapAudioSessionClaims.shared.isCurrent(claim) else {
            previewClaim = nil
            return
        }
        if activatePreviewSession(for: claim) {
            _ = player(for: .press, in: pack, coldStart: false)?.prepareToPlay()
            schedulePreviewRelease(after: 4.0)
        }
    }

    private func previewSessionSwitchedOff(before claim: YapAudioSessionClaims.Claim) {
        guard isWaitingForSessionOff, claim == previewClaim else { return }
        isWaitingForSessionOff = false
        let pending = pendingPreview
        pendingPreview = nil
        guard YapAudioSessionClaims.shared.isCurrent(claim), let pending, pending.claim == claim else {
            previewClaim = nil
            return
        }
        guard activatePreviewSession(for: claim) else { return }
        _ = startPlayback(pending.cue, in: pending.pack, coldStart: true, playHaptic: pending.playHaptic)
        schedulePreviewRelease(after: max(Self.idleReleaseGraceSeconds, remaining + 0.5))
    }

    /// Configures `.playback` + `.mixWithOthers` and activates the session for `claim`.
    private func activatePreviewSession(for claim: YapAudioSessionClaims.Claim) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
            isPreviewSessionWarm = true
            return true
        } catch {
            isPreviewSessionWarm = false
            yapLog(.audio, "sound.preview_session_refused", ["code": YapDiagnosticLog.code(for: error)])
            releasePreviewClaim()
            return false
        }
    }

    private func schedulePreviewRelease(after delay: TimeInterval) {
        releaseTask?.cancel()
        let claim = previewClaim
        releaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, delay)))
            guard !Task.isCancelled, let self, self.previewClaim == claim else { return }
            self.releasePreviewClaim()
        }
    }

    private func releasePreviewClaim() {
        releaseTask?.cancel()
        releaseTask = nil
        isPreviewSessionWarm = false
        isWaitingForSessionOff = false
        pendingPreview = nil
        guard let claim = previewClaim else { return }
        previewClaim = nil
        deactivateAudioSession(claim)
    }

    // MARK: - Playback & Haptics

    private func startPlayback(
        _ cue: YapSoundCue,
        in pack: YapSoundPack,
        coldStart: Bool,
        playHaptic: Bool
    ) -> Bool {
        stopActivePlayers()
        guard let player = player(for: cue, in: pack, coldStart: coldStart) else { return false }
        player.volume = 1.0
        player.currentTime = 0
        player.prepareToPlay()
        guard player.play() else { return false }
        endsAt = ProcessInfo.processInfo.systemUptime + player.duration + 0.05
        if playHaptic {
            triggerHaptic(for: cue, in: pack, leadInMs: coldStart ? Self.coldStartLeadInMilliseconds : 0)
        }
        return true
    }

    private func stopActivePlayers() {
        for player in players.values where player.isPlaying {
            player.stop()
        }
        for player in coldPreviewPlayers.values where player.isPlaying {
            player.stop()
        }
    }

    private func triggerHaptic(for cue: YapSoundCue, in pack: YapSoundPack, leadInMs: Double) {
        hapticFollowUpTask?.cancel()
        let tick = YapShareHapticTick.tick(for: pack)
        let style: UIImpactFeedbackGenerator.FeedbackStyle = {
            switch tick.weight {
            case .light: return .light
            case .medium: return .medium
            case .rigid: return .rigid
            case .soft: return .soft
            }
        }()
        let baseIntensity = CGFloat(tick.intensity)
        let intensity: CGFloat = {
            switch cue {
            case .press: return min(1.0, baseIntensity)
            case .release: return max(0.35, baseIntensity * 0.65)
            case .latch: return min(1.0, baseIntensity * 0.85)
            }
        }()

        let firePrimary: @MainActor () -> Void = {
            let generator = UIImpactFeedbackGenerator(style: style)
            generator.prepare()
            generator.impactOccurred(intensity: intensity)
        }

        if leadInMs > 0 || cue == .latch {
            hapticFollowUpTask = Task { @MainActor in
                if leadInMs > 0 {
                    try? await Task.sleep(for: .milliseconds(Int(leadInMs)))
                    guard !Task.isCancelled else { return }
                }
                firePrimary()
                if cue == .latch {
                    // Match the audible two-stage lock-in ~48 ms after the first strike.
                    try? await Task.sleep(for: .milliseconds(48))
                    guard !Task.isCancelled else { return }
                    let second = UIImpactFeedbackGenerator(style: .rigid)
                    second.prepare()
                    second.impactOccurred(intensity: min(1.0, baseIntensity * 1.05))
                }
            }
        } else {
            firePrimary()
        }
    }

    private func player(for cue: YapSoundCue, in pack: YapSoundPack, coldStart: Bool) -> AVAudioPlayer? {
        if pack != self.pack {
            players.removeAll()
            coldPreviewPlayers.removeAll()
            self.pack = pack
        }
        if coldStart {
            if let existing = coldPreviewPlayers[cue] { return existing }
            do {
                let data = pack.wav(for: cue, leadInMilliseconds: Self.coldStartLeadInMilliseconds)
                let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
                player.volume = 1.0
                coldPreviewPlayers[cue] = player
                return player
            } catch {
                yapLog(.audio, "sound.unplayable", ["code": YapDiagnosticLog.code(for: error)])
                return nil
            }
        }
        if let existing = players[cue] { return existing }
        do {
            let player = try AVAudioPlayer(data: pack.wav(for: cue), fileTypeHint: AVFileType.wav.rawValue)
            player.volume = 1.0
            players[cue] = player
            return player
        } catch {
            yapLog(.audio, "sound.unplayable", ["code": YapDiagnosticLog.code(for: error)])
            return nil
        }
    }
}
