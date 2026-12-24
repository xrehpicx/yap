import AVFoundation
import Combine
import UIKit
import YapCore

/// Where the clip is drawn. The page's canvas has it over the clip's first frame.
final class YapPlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        playerLayer.videoGravity = .resizeAspect
        alpha = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}

/// Plays the clip that is shown, and no other: there is one player, and it plays a copy.
///
/// The clip begins without its sound and by itself. Its first frame stays under it, so that nothing
/// is ever black, and it is shown once its own first frame is there in its look.
///
/// Sound is `YapClipSoundPolicy`'s to say. While Yap has the microphone, the audio session is the
/// recorder's: it is neither set up, switched on nor switched off from here.
@MainActor
final class YapClipPlayback: ObservableObject {
    /// What the user wants of it. A clip that is being sought or waits for a frame still plays.
    @Published private(set) var isPlaying = false
    /// It played to its end and does not begin again by itself.
    @Published private(set) var hasEnded = false
    @Published private(set) var sound: YapClipSoundPolicy.State = .none
    @Published private(set) var isScrubbing = false
    /// The line being said where the clip is.
    @Published private(set) var activeLineID: String?
    @Published private(set) var duration: Double = 0
    /// The moment whose clip is loaded, or is on its way.
    @Published private(set) var momentID: UUID?
    /// The one that was asked for last and could not be loaded.
    @Published private(set) var refusedID: UUID?

    /// Set by whoever shows it. Without either, nothing is ever heard.
    var isMicrophoneInUse: () -> Bool = { true }
    var deactivateAudioSession: (YapAudioSessionClaims.Claim) -> Void = { YapAudioSessionClaims.shared.relinquish($0) }
    var isPrivacyLocked: () -> Bool = { true }
    /// Something to be told to the user.
    var onNotice: (String) -> Void = { _ in }

    let surface = YapPlayerLayerView()
    /// How often a clip was asked for. Whatever was on its way for an earlier one is let go of.
    private(set) var generation = 0

    private let player = AVPlayer()
    private var staged: YapStagedMoment?
    private var transcript: YapMomentTranscript?
    private var hasAudio = false
    /// For as long as the viewer is up, and no longer than until Privacy Lock comes on.
    private var wantsSound = false
    private var look: AVVideoComposition?
    private var isPeeking = false
    private var isLookSettled = false
    private var itemStatus: NSKeyValueObservation?
    private var firstFrame: NSKeyValueObservation?
    private var boundaries: Any?
    private var observers: [NSObjectProtocol] = []
    private var microphoneWatch: Task<Void, Never>?
    private var claim: YapAudioSessionClaims.Claim?
    /// The newest place asked for while an earlier seek is under way.
    private var chase: (time: Double, isExact: Bool)?
    private var isSeeking = false

    init() {
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        surface.playerLayer.player = player
        // One that cannot be heard is not something that is being listened to.
        YapAudiblePlayback.shared.register(self) { [weak self] in
            self.map { $0.isPlaying && !$0.player.isMuted } ?? false
        }
        firstFrame = surface.playerLayer.observe(\.isReadyForDisplay) { [weak self] _, _ in
            Task { @MainActor in self?.reveal() }
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                MainActor.assumeIsolated {
                    guard raw == AVAudioSession.InterruptionType.began.rawValue, self?.sound == .on else { return }
                    self?.pause()
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                MainActor.assumeIsolated {
                    // AirPods taken out: it does not go on out loud.
                    guard raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, self?.sound == .on else { return }
                    self?.pause()
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause() }
            },
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
                let item = note.object as AnyObject?
                MainActor.assumeIsolated {
                    guard let self, let current = self.player.currentItem, item === current else { return }
                    self.ended()
                }
            }
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: Loading

    /// Copies the clip and plays it. Whatever was loaded before is let go of first.
    func load(_ moment: YapVisualMoment, store: YapSharedStore, access: YapMomentAccess, look recipe: YapLookRecipe?) async {
        evict()
        guard let video = moment.video, !isPrivacyLocked() else { return }
        let ticket = generation
        momentID = moment.id
        duration = video.durationSeconds
        hasAudio = video.hasAudio
        settleSound()
        // By itself, unless the iPhone is set not to play anything by itself.
        isPlaying = UIAccessibility.isVideoAutoplayEnabled
        let copy = await Task.detached(priority: .userInitiated) { store.stageVisualMoment(moment, access: access) }.value
        // Turned away from, or locked, meanwhile: the copy goes as it is let go of here.
        guard let copy, !Task.isCancelled, ticket == generation, !isPrivacyLocked() else {
            copy?.remove()
            guard ticket == generation else { return }
            evict()
            if !Task.isCancelled { refusedID = moment.id }
            return
        }
        staged = copy
        let item = AVPlayerItem(url: copy.url)
        itemStatus = item.observe(\.status) { [weak self] item, _ in
            Task { @MainActor in self?.itemChanged(item) }
        }
        player.replaceCurrentItem(with: item)
        await setLook(recipe, ticket: ticket)
    }

    private func setLook(_ recipe: YapLookRecipe?, ticket: Int) async {
        var composition: AVVideoComposition?
        if let recipe, let asset = player.currentItem?.asset {
            composition = await YapLookRenderer.composition(for: asset, in: recipe)
        }
        guard ticket == generation, let item = player.currentItem else { return }
        look = composition
        item.videoComposition = isPeeking ? nil : composition
        isLookSettled = true
        reveal()
    }

    /// Its look was switched on or off.
    func setLook(_ recipe: YapLookRecipe?) async {
        await setLook(recipe, ticket: generation)
    }

    /// It is held, to be seen as it was filmed.
    func peek(_ isHeld: Bool) {
        isPeeking = isHeld
        player.currentItem?.videoComposition = isHeld ? nil : look
    }

    private func itemChanged(_ item: AVPlayerItem) {
        guard item === player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            settleAudioTracks()
            if isPlaying { play() }
        case .failed:
            isPlaying = false
            yapLog(.app, "clip.unplayable", ["code": item.error.map { YapDiagnosticLog.code(for: $0) }])
        default: break
        }
    }

    /// Once there is a frame of it, in its look. The clip's first frame is under it until then.
    private func reveal() {
        guard isLookSettled, surface.playerLayer.isReadyForDisplay, surface.alpha == 0 else { return }
        UIView.animate(withDuration: 0.12) { self.surface.alpha = 1 }
    }

    /// Nothing of the clip is held on to: no frame, no copy, no claim on the audio session.
    func evict() {
        generation += 1
        player.pause()
        isPlaying = false
        releaseSession()
        removeBoundaries()
        itemStatus = nil
        player.replaceCurrentItem(with: nil)
        surface.layer.removeAllAnimations()
        surface.alpha = 0
        staged?.remove()
        staged = nil
        look = nil
        transcript = nil
        isLookSettled = false
        isPeeking = false
        isSeeking = false
        chase = nil
        hasAudio = false
        if isScrubbing { isScrubbing = false }
        if hasEnded { hasEnded = false }
        if activeLineID != nil { activeLineID = nil }
        if momentID != nil { momentID = nil }
        if refusedID != nil { refusedID = nil }
        sound = .none
    }

    /// Privacy Lock came on: and the next clip begins without its sound again, though the viewer stays
    /// up.
    func letGoForPrivacyLock() {
        wantsSound = false
        evict()
    }

    // MARK: Transport

    /// Where it is, in seconds.
    var time: Double {
        if let chase { return chase.time }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    func play() {
        guard player.currentItem != nil, !isPrivacyLocked() else { return }
        isPlaying = true
        if hasEnded {
            hasEnded = false
            seek(to: 0, isExact: true)
        }
        settleSound()
        player.play()
    }

    func pause() {
        player.pause()
        isPlaying = false
        releaseSession()
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    private func ended() {
        guard !isScrubbing else { return }
        if YapClipTransport.loops(duration: duration) {
            seek(to: 0, isExact: true)
            if isPlaying { player.play() }
        } else {
            pause()
            hasEnded = true
        }
    }

    func beginScrubbing() {
        isScrubbing = true
        hasEnded = false
        player.pause()
    }

    func scrub(to seconds: Double) {
        seek(to: seconds, isExact: false)
    }

    func endScrubbing(at seconds: Double) {
        guard isScrubbing else { return }
        isScrubbing = false
        seek(to: seconds, isExact: true)
        if isPlaying { player.play() }
    }

    /// Goes to a line that was tapped, and plays from there.
    func play(from seconds: Double) {
        hasEnded = false
        seek(to: seconds, isExact: true)
        play()
    }

    /// One seek at a time, and after it the newest place that was asked for meanwhile.
    private func seek(to seconds: Double, isExact: Bool) {
        chase = (min(max(0, seconds), max(0, duration)), isExact)
        settleActiveLine()
        if !isSeeking { seekOn() }
    }

    private func seekOn() {
        guard let next = chase, player.currentItem != nil else {
            chase = nil
            return
        }
        isSeeking = true
        let ticket = generation
        let room = next.isExact ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: next.time, preferredTimescale: 600), toleranceBefore: room, toleranceAfter: room) { [weak self] _ in
            Task { @MainActor in
                guard let self, ticket == self.generation else { return }
                self.isSeeking = false
                if let newest = self.chase, newest.time != next.time || newest.isExact != next.isExact {
                    self.seekOn()
                } else {
                    self.chase = nil
                    self.settleActiveLine()
                }
            }
        }
    }

    // MARK: Phrases

    /// What was said while it was filmed. The player says itself when each line begins.
    func follow(_ transcript: YapMomentTranscript?) {
        removeBoundaries()
        self.transcript = transcript
        settleActiveLine()
        let starts = transcript?.lines.compactMap { transcript?.seekTime(for: $0) }.filter { $0 > 0 } ?? []
        guard player.currentItem != nil, !starts.isEmpty else { return }
        boundaries = player.addBoundaryTimeObserver(
            forTimes: starts.map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }, queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.settleActiveLine()
                self?.yieldToMicrophone()
            }
        }
    }

    private func removeBoundaries() {
        if let boundaries { player.removeTimeObserver(boundaries) }
        boundaries = nil
    }

    private func settleActiveLine() {
        let next = transcript?.activeID(at: time)
        if activeLineID != next { activeLineID = next }
    }

    // MARK: Sound

    /// The speaker button.
    func toggleSound() {
        guard hasAudio else { return }
        if sound == .on {
            wantsSound = false
        } else {
            wantsSound = true
            if isMicrophoneInUse() {
                YapHaptics.warning()
                onNotice(YapClipSoundPolicy.heldNotice)
            }
        }
        settleSound()
    }

    private func settleSound() {
        let next = YapClipSoundPolicy.state(
            hasAudio: hasAudio, wantsSound: wantsSound, microphoneInUse: isMicrophoneInUse(), privacyLocked: isPrivacyLocked()
        )
        if sound != next { sound = next }
        guard next == .on else {
            // It does not come back by itself once the microphone is free.
            if next == .heldByMicrophone { wantsSound = false }
            silence()
            releaseSession()
            return
        }
        guard isPlaying, claim == nil else { return }
        claimSession()
    }

    private func silence() {
        player.isMuted = true
        settleAudioTracks()
    }

    /// A muted clip plays no audio at all, rather than plays it at no volume: it has no part in who
    /// has the audio session.
    private func settleAudioTracks() {
        for track in player.currentItem?.tracks ?? [] where track.assetTrack?.mediaType == .audio {
            track.isEnabled = !player.isMuted
        }
    }

    private func claimSession() {
        guard !isMicrophoneInUse() else { return }
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { [weak self] claim in
            Task { @MainActor in
                guard let self, self.claim == claim, YapAudioSessionClaims.shared.isCurrent(claim) else { return }
                self.switchSoundOn()
            }
        }
        self.claim = claim
        if !mustWait { switchSoundOn() }
    }

    private func switchSoundOn() {
        guard !isMicrophoneInUse(), !isPrivacyLocked() else {
            yieldToMicrophone()
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true, options: [])
        } catch {
            yapLog(.audio, "clip.session_refused", ["code": YapDiagnosticLog.code(for: error)])
            wantsSound = false
            settleSound()
            onNotice("Sound isn't available right now.")
            return
        }
        player.isMuted = false
        settleAudioTracks()
        watchMicrophone()
    }

    /// Asked for as long as the clip is heard: something may start listening at any time.
    private func watchMicrophone() {
        microphoneWatch?.cancel()
        microphoneWatch = Task { @MainActor [weak self] in
            while await YapPolling.pause(0.5) {
                guard let self, self.claim != nil else { return }
                self.yieldToMicrophone()
            }
        }
    }

    private func yieldToMicrophone() {
        guard claim != nil, isMicrophoneInUse() || isPrivacyLocked() else { return }
        settleSound()
    }

    /// Gives the session back, by its claim. Not while Yap has the microphone: it is the recorder's
    /// by then, and is left alone.
    private func releaseSession() {
        microphoneWatch?.cancel()
        microphoneWatch = nil
        guard let claim else { return }
        self.claim = nil
        player.isMuted = true
        settleAudioTracks()
        guard !isMicrophoneInUse() else {
            YapAudioSessionClaims.shared.relinquish(claim)
            return
        }
        deactivateAudioSession(claim)
    }
}
