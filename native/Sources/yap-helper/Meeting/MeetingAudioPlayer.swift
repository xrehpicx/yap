import Accelerate
import AVFoundation
import Combine
import Foundation

/// Main-thread audio player for saved meeting recordings (`audio.m4a` / `audio.wav`, generated on
/// demand from `mic/` and `sys/` chunks for older meetings) with 30 Hz playhead tracking and
/// real RMS waveform envelopes for the Multitrack timeline and word-level transcript highlighting.
final class MeetingAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    /// Isolated 30 Hz playhead clock so observing `MeetingAudioPlayer` (e.g. from
    /// `HomeNotetakerView`) does not re-evaluate the entire window tree 30 times per second during
    /// playback. Only views that observe `player.clock` re-render on playhead ticks.
    final class PlayheadClock: ObservableObject {
        @Published var currentTime: Double = 0
    }

    let clock = PlayheadClock()

    @Published private(set) var sessionId: String?
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isAvailable: Bool = false
    @Published private(set) var isPlaying: Bool = false
    /// Non-publishing convenience accessor backed by `clock.currentTime`.
    /// Views that need live 30 Hz playhead updates must observe `clock` directly.
    var currentTime: Double {
        get { clock.currentTime }
        set {
            if clock.currentTime != newValue {
                clock.currentTime = newValue
            }
        }
    }
    @Published private(set) var duration: Double = 0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var audioURL: URL?
    @Published private(set) var waveformBins: [Float] = []
    @Published private(set) var micWaveformBins: [Float] = []
    @Published private(set) var sysWaveformBins: [Float] = []

    // Multitrack playback mixer & on-device Core ML Voice Isolation (LocalVQE)
    @Published private(set) var mutedSpeakerIds: Set<String> = []
    @Published private(set) var muteBackgroundSounds: Bool = false
    @Published var skipMutedSections: Bool = false
    @Published private(set) var voiceIsolationEnabled: Bool = false
    @Published private(set) var isIsolatingVoices: Bool = false
    @Published private(set) var voiceIsolationProgress: Double = 0
    @Published private(set) var voiceIsolationStatus: String? = nil
    @Published private(set) var hasCachedIsolatedVoices: Bool = false

    // Bounded section-only clip playback (e.g. inline Play / Stop on Ambient Cue rows)
    @Published private(set) var activeClipId: String? = nil
    @Published private(set) var activeClipRange: ClosedRange<Double>? = nil
    @Published private(set) var loadingClipId: String? = nil

    private struct PendingClip {
        let clipId: String
        let resolveRange: (Double) -> ClosedRange<Double>?
    }

    static let supportedRates: [Float] = [1.0, 1.25, 1.5, 2.0]
    static let defaultWaveformBinCount = 320

    /// The one that played last, for controls outside the window. Main thread.
    private(set) static weak var lastPlayed: MeetingAudioPlayer?

    private var player: AVAudioPlayer?
    private var tickTimer: Timer?
    private var tickCounter: UInt64 = 0
    private var loadGeneration: UInt64 = 0
    private var loadedRevisionKey: String?
    private var sessionDirectory: URL?
    private var originalAudioURL: URL?
    private var isolatedVoicesURL: URL?
    private var isolationTask: Task<Void, Never>?
    private var pendingClip: PendingClip?
    private var mixerSegments: [MeetingSegment] = []
    private var soloSpeakerId: String? = nil
    private var mixerPlan: MeetingAudioMixerPlan = .passThrough
    /// Audio-clock silenced stretches produced by peer self-mute (`MeetingSegment.isPeerMuted`).
    /// Playback automatically jumps over these gaps so the listener never sits through dead silence.
    private(set) var peerMutedAudioSpans: [ClosedRange<Double>] = []
    private let prepQueue = DispatchQueue(label: "yap.meeting.audio.prep", qos: .userInitiated)

    /// A meeting picked up from another device never opens over something that is playing.
    private var handoffObservation: AnyCancellable?

    override init() {
        super.init()
        handoffObservation = NotificationCenter.default.publisher(for: .yapHandoffWillOpen)
            .sink { [weak self] _ in self?.pause() }
    }

    deinit {
        isolationTask?.cancel()
        stopTimer()
        player?.stop()
    }

    /// Stops playback and clears cached session metadata so the next `load(...)` reloads fresh audio
    /// and waveforms from disk (e.g., after resuming and re-finalizing an existing meeting).
    func reset() {
        stop()
        loadGeneration &+= 1
        if sessionId != nil { sessionId = nil }
        loadedRevisionKey = nil
        sessionDirectory = nil
        originalAudioURL = nil
        isolatedVoicesURL = nil
        if isLoading { isLoading = false }
        if isAvailable { isAvailable = false }
        if audioURL != nil { audioURL = nil }
        if !waveformBins.isEmpty { waveformBins = [] }
        if !micWaveformBins.isEmpty { micWaveformBins = [] }
        if !sysWaveformBins.isEmpty { sysWaveformBins = [] }
        if currentTime != 0 { currentTime = 0 }
        if duration != 0 { duration = 0 }
        player = nil
        resetMixerState()
    }

    func load(sessionId: String, directory: URL, fallbackDuration: Double, revision: String = "") {
        let key = "\(sessionId)|\(revision)"
        if self.sessionId == sessionId && self.loadedRevisionKey == key && (isAvailable || isLoading) {
            return
        }
        stop()
        loadGeneration &+= 1
        let gen = loadGeneration
        self.sessionId = sessionId
        self.loadedRevisionKey = key
        self.sessionDirectory = directory
        self.originalAudioURL = nil
        self.isolatedVoicesURL = nil
        self.isLoading = true
        self.isAvailable = false
        self.audioURL = nil
        self.waveformBins = []
        self.micWaveformBins = []
        self.sysWaveformBins = []
        self.currentTime = 0
        self.duration = max(0, fallbackDuration)
        self.resetMixerState()

        prepQueue.async { [weak self] in
            let url = MeetingStore.ensurePlaybackAudio(in: directory)
            let preparedPlayer: AVAudioPlayer?
            var mixedBins: [Float] = []
            var micBins: [Float] = []
            var sysBins: [Float] = []

            // Fast path (~1 ms, zero raw audio RAM): load precomputed waveform.json if present.
            if let cached = WaveformCache.load(in: directory) {
                mixedBins = cached.mixed
                micBins = cached.mic
                sysBins = cached.sys
            }

            if let url {
                let p = try? AVAudioPlayer(contentsOf: url)
                p?.enableRate = true
                p?.prepareToPlay()
                preparedPlayer = p

                if mixedBins.isEmpty {
                    // Legacy pre-v0.1.21 session: compute once and persist waveform.json for instant future opens.
                    let micDir = directory.appendingPathComponent("mic", isDirectory: true)
                    let sysDir = directory.appendingPathComponent("sys", isDirectory: true)
                    let micRaw = (try? PCM16WAVFile.loadChunksDirectly(in: micDir)) ?? []
                    let sysRaw = (try? PCM16WAVFile.loadChunksDirectly(in: sysDir)) ?? []
                    if !micRaw.isEmpty || !sysRaw.isEmpty {
                        let computed = WaveformCache.compute(mic: micRaw, sys: sysRaw, binCount: Self.defaultWaveformBinCount)
                        mixedBins = computed.mixed
                        micBins = computed.mic
                        sysBins = computed.sys
                        WaveformCache.save(computed, in: directory)
                    } else if let computed = WaveformCache.compute(fromPlaybackURL: url, binCount: Self.defaultWaveformBinCount) {
                        mixedBins = computed.mixed
                        WaveformCache.save(computed, in: directory)
                    }
                }
            } else {
                preparedPlayer = nil
            }
            let hasVoices = MeetingVoiceIsolator.hasIsolatedVoices(in: directory)
            let voicesURL = hasVoices ? MeetingVoiceIsolator.voicesAudioURL(in: directory) : nil
            DispatchQueue.main.async {
                guard let self, self.loadGeneration == gen else { return }
                self.isLoading = false
                if let p = preparedPlayer, let url {
                    p.delegate = self
                    p.rate = self.playbackRate
                    self.player = p
                    self.audioURL = url
                    self.originalAudioURL = url
                    self.isolatedVoicesURL = voicesURL
                    self.hasCachedIsolatedVoices = hasVoices
                    self.waveformBins = mixedBins
                    self.micWaveformBins = micBins
                    self.sysWaveformBins = sysBins
                    self.duration = p.duration > 0 ? p.duration : max(0, fallbackDuration)
                    self.isAvailable = true
                    self.applyMixerGain(at: self.currentTime)
                    self.startPendingClip()
                } else {
                    self.player = nil
                    self.audioURL = nil
                    self.originalAudioURL = nil
                    self.isolatedVoicesURL = nil
                    self.hasCachedIsolatedVoices = false
                    self.waveformBins = mixedBins
                    self.micWaveformBins = micBins
                    self.sysWaveformBins = sysBins
                    self.isAvailable = false
                    self.clearClipMetadata()
                }
            }
        }
    }

    /// Loads audio decrypted purely in RAM (for Secure Enclave–locked Ambient moments) so
    /// plaintext audio never touches disk. Calling `reset()` immediately releases the player.
    func loadDecrypted(
        sessionId: String,
        audioData: @escaping @Sendable () -> Data?,
        waveform: WaveformCache?,
        fallbackDuration: Double,
        revision: String = ""
    ) {
        let key = "\(sessionId)|decrypted|\(revision)"
        if self.sessionId == sessionId, loadedRevisionKey == key, isLoading { return }
        stop()
        loadGeneration &+= 1
        self.sessionId = sessionId
        self.loadedRevisionKey = key
        self.sessionDirectory = nil
        self.originalAudioURL = nil
        self.isolatedVoicesURL = nil
        self.hasCachedIsolatedVoices = false
        self.player = nil
        self.isAvailable = false
        self.audioURL = nil
        self.currentTime = 0
        self.waveformBins = waveform?.mixed ?? []
        self.micWaveformBins = waveform?.mic ?? []
        self.sysWaveformBins = waveform?.sys ?? []
        self.resetMixerState()

        let generation = loadGeneration
        isLoading = true
        duration = max(0, fallbackDuration)
        prepQueue.async { [weak self] in
            let prepared = audioData().flatMap { try? AVAudioPlayer(data: $0) }
            prepared?.enableRate = true
            prepared?.prepareToPlay()
            DispatchQueue.main.async {
                guard let self, self.loadGeneration == generation else { return }
                self.isLoading = false
                guard let prepared else { self.clearClipMetadata(); return }
                prepared.delegate = self
                prepared.rate = self.playbackRate
                self.player = prepared
                if prepared.duration > 0 { self.duration = prepared.duration }
                self.isAvailable = true
                self.applyMixerGain(at: 0)
                self.startPendingClip()
            }
        }
    }

    private func startPendingClip() {
        guard let pending = pendingClip else { return }
        pendingClip = nil
        loadingClipId = nil
        if let range = pending.resolveRange(duration) {
            startBoundedPlayback(clipId: pending.clipId, range: range)
        }
    }

    /// Populates deterministic playback & waveform state for UI preview rendering tests.
    func applyPreviewState(
        sessionId: String,
        duration: Double,
        currentTime: Double,
        micBins: [Float],
        sysBins: [Float]
    ) {
        stop()
        self.sessionId = sessionId
        self.duration = duration
        self.currentTime = currentTime
        self.micWaveformBins = micBins
        self.sysWaveformBins = sysBins
        let n = min(micBins.count, sysBins.count)
        self.waveformBins = n > 0 ? (0..<n).map { max(micBins[$0], sysBins[$0]) } : (micBins.isEmpty ? sysBins : micBins)
        self.isLoading = false
        self.isPlaying = false
        self.isAvailable = true
    }

    /// Returns the best real audio amplitude envelope (`0...1`) for the requested speaker channel.
    func envelopeBins(for channel: MeetingChannel) -> [Float] {
        switch channel {
        case .mic:
            return micWaveformBins.isEmpty ? waveformBins : micWaveformBins
        case .system:
            return sysWaveformBins.isEmpty ? waveformBins : sysWaveformBins
        case .mixed:
            return waveformBins
        }
    }

    func togglePlayPause() {
        guard let player, isAvailable else { return }
        clearClipMetadata()
        if isPlaying {
            player.pause()
            currentTime = player.currentTime
            isPlaying = false
            stopTimer()
        } else {
            if duration > 0 && currentTime >= duration - 0.08 {
                player.currentTime = 0
                currentTime = 0
            }
            if let jumped = Self.redactedGapJumpTarget(at: player.currentTime, spans: peerMutedAudioSpans, duration: duration) {
                if jumped >= duration - 0.05 {
                    player.currentTime = duration
                    currentTime = duration
                    return
                }
                player.currentTime = jumped
                currentTime = jumped
            }
            player.rate = playbackRate
            applyMixerGain(at: player.currentTime)
            if player.play() {
                isPlaying = true
                startTimer()
            }
        }
    }

    /// Pauses where it is, and drops a clip that was still loading. Never starts anything.
    func pause() {
        clearClipMetadata()
        guard isPlaying else { return }
        if let player {
            player.pause()
            currentTime = player.currentTime
        }
        isPlaying = false
        stopTimer()
    }

    /// Goes to `seconds` and plays from there, or waits there paused, whatever was playing before.
    func go(to seconds: Double, autoplay: Bool) {
        if autoplay {
            play(from: seconds)
        } else {
            pause()
            seek(to: seconds)
        }
    }

    func play(from seconds: Double) {
        guard let player, isAvailable else { return }
        clearClipMetadata()
        var target = min(max(0, seconds), max(0, duration))
        if let jumped = Self.redactedGapJumpTarget(at: target, spans: peerMutedAudioSpans, duration: duration) {
            if jumped >= duration - 0.05 {
                player.pause()
                player.currentTime = duration
                currentTime = duration
                isPlaying = false
                stopTimer()
                return
            }
            target = jumped
        }
        player.currentTime = target
        currentTime = target
        player.rate = playbackRate
        applyMixerGain(at: target)
        if player.play() {
            isPlaying = true
            startTimer()
        }
    }

    func seek(to seconds: Double) {
        var clamped = min(max(0, seconds), max(0, duration))
        if let jumped = Self.redactedGapJumpTarget(at: clamped, spans: peerMutedAudioSpans, duration: duration) {
            clamped = jumped
        }
        if let activeClipRange, !(activeClipRange.lowerBound...activeClipRange.upperBound).contains(clamped) {
            clearClipMetadata()
        }
        currentTime = clamped
        player?.currentTime = clamped
        applyMixerGain(at: clamped)
    }

    // MARK: - Bounded Section-Only Clip Playback

    /// Loads `sessionId` if needed and plays ONLY the bounded audio range returned by `resolveRange(duration)`,
    /// automatically stopping cleanly at the clip's upper bound. Clicking another clip immediately stops
    /// any previously playing clip so two clips never overlap.
    func playClip(
        id clipId: String,
        sessionId: String,
        directory: URL,
        fallbackDuration: Double,
        revision: String = "",
        resolveRange: @escaping (Double) -> ClosedRange<Double>?
    ) {
        let key = "\(sessionId)|\(revision)"
        if self.sessionId == sessionId && self.loadedRevisionKey == key && isAvailable && !isLoading {
            stopClip()
            if isPlaying {
                player?.pause()
                stopTimer()
                isPlaying = false
            }
            guard let range = resolveRange(duration) else { return }
            startBoundedPlayback(clipId: clipId, range: range)
            return
        }

        stopClip()
        load(sessionId: sessionId, directory: directory, fallbackDuration: fallbackDuration, revision: revision)
        pendingClip = PendingClip(clipId: clipId, resolveRange: resolveRange)
        loadingClipId = clipId
    }

    /// Plays a bounded clip from an already-decrypted Secure Enclave Ambient session in RAM.
    func playClipDecrypted(
        id clipId: String,
        sessionId: String,
        audioData: @escaping @Sendable () -> Data?,
        waveform: WaveformCache?,
        fallbackDuration: Double,
        revision: String = "",
        resolveRange: @escaping (Double) -> ClosedRange<Double>?
    ) {
        let key = "\(sessionId)|decrypted|\(revision)"
        if self.sessionId != sessionId || self.loadedRevisionKey != key || !isAvailable {
            loadDecrypted(
                sessionId: sessionId,
                audioData: audioData,
                waveform: waveform,
                fallbackDuration: fallbackDuration,
                revision: revision
            )
            pendingClip = PendingClip(clipId: clipId, resolveRange: resolveRange)
            loadingClipId = clipId
            return
        } else {
            stopClip()
            if isPlaying {
                player?.pause()
                stopTimer()
                isPlaying = false
            }
        }
        guard isAvailable, let range = resolveRange(duration) else { return }
        startBoundedPlayback(clipId: clipId, range: range)
    }

    /// Stops any active or pending bounded clip cleanly while keeping the session audio loaded
    /// for instant replay of another clip in the same session.
    func stopClip() {
        let wasBounded = activeClipId != nil || activeClipRange != nil
        clearClipMetadata()
        guard wasBounded else { return }
        stopTimer()
        player?.pause()
        isPlaying = false
    }

    /// Evaluates whether bounded clip playback has reached its end at `time` and auto-stops cleanly.
    /// Exposed internally for deterministic unit testing of bounded auto-stop state transitions.
    @discardableResult
    func handleBoundedPlaybackTick(at time: Double) -> Bool {
        guard isPlaying, let clipRange = activeClipRange else { return false }
        if time >= clipRange.upperBound - 0.015 {
            finishBoundedClip(at: clipRange.upperBound)
            return true
        }
        return false
    }

    /// Deterministic test seam to enter active bounded-clip playback state without audio hardware.
    func beginBoundedClipForTesting(clipId: String, range: ClosedRange<Double>) {
        guard isAvailable else { return }
        let maxBound = max(0, duration)
        let start = min(max(0, range.lowerBound), maxBound)
        let end = min(max(start, range.upperBound), maxBound)
        guard end > start + 0.01 else { return }
        clearClipMetadata()
        activeClipId = clipId
        activeClipRange = start...end
        currentTime = start
        isPlaying = true
    }

    private func startBoundedPlayback(clipId: String, range: ClosedRange<Double>) {
        guard let player, isAvailable else {
            clearClipMetadata()
            return
        }
        let maxBound = max(0, duration)
        let start = min(max(0, range.lowerBound), maxBound)
        let end = min(max(start, range.upperBound), maxBound)
        guard end > start + 0.01 else {
            clearClipMetadata()
            return
        }
        clearClipMetadata()
        player.currentTime = start
        currentTime = start
        player.rate = playbackRate
        applyMixerGain(at: start)
        if player.play() {
            activeClipId = clipId
            activeClipRange = start...end
            isPlaying = true
            startTimer()
        }
    }

    private func finishBoundedClip(at endTime: Double) {
        stopTimer()
        player?.pause()
        player?.currentTime = endTime
        currentTime = endTime
        isPlaying = false
        clearClipMetadata()
    }

    private func clearClipMetadata() {
        pendingClip = nil
        if loadingClipId != nil { loadingClipId = nil }
        if activeClipId != nil { activeClipId = nil }
        if activeClipRange != nil { activeClipRange = nil }
    }

    // MARK: - Per-Speaker Mute / Solo & On-Device Voice Isolation (LocalVQE)

    func updateMixerContext(segments: [MeetingSegment], soloSpeakerId: String?) {
        self.mixerSegments = segments
        self.soloSpeakerId = soloSpeakerId
        updatePeerMutedSpans(segments: segments)
        rebuildMixerPlan()
    }

    /// Updates the audio-clock silenced spans from peer-muted placeholder segments (`isPeerMuted`)
    /// so playback automatically jumps smoothly over silenced stretches without dead air.
    func updatePeerMutedSpans(
        segments: [MeetingSegment],
        transcriptBase: Double = 0,
        audioOffset: Double = 0
    ) {
        peerMutedAudioSpans = Self.peerMutedAudioSpans(
            from: segments,
            transcriptBase: transcriptBase,
            audioOffset: audioOffset,
            duration: duration > 0 ? duration : nil
        )
    }

    /// Builds sorted, merged audio-clock ranges covering all `isPeerMuted` placeholder turns.
    static func peerMutedAudioSpans(
        from segments: [MeetingSegment],
        transcriptBase: Double = 0,
        audioOffset: Double = 0,
        duration: Double? = nil
    ) -> [ClosedRange<Double>] {
        let raw: [ClosedRange<Double>] = segments.compactMap { seg in
            guard seg.isPeerMuted else { return nil }
            var lo = max(0, seg.start - transcriptBase - audioOffset)
            var hi = max(0, seg.end - transcriptBase - audioOffset)
            if let duration, duration > 0 {
                lo = min(lo, duration)
                hi = min(hi, duration)
            }
            guard hi - lo >= 0.05 else { return nil }
            return lo...hi
        }.sorted { $0.lowerBound < $1.lowerBound }

        guard !raw.isEmpty else { return [] }
        var merged: [ClosedRange<Double>] = [raw[0]]
        for span in raw.dropFirst() {
            let last = merged[merged.count - 1]
            if span.lowerBound <= last.upperBound + 0.15 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    /// Returns the audio-clock destination to jump to when `time` enters a peer-muted silenced gap,
    /// or `nil` when `time` is in audible audio.
    static func redactedGapJumpTarget(
        at time: Double,
        spans: [ClosedRange<Double>],
        duration: Double
    ) -> Double? {
        guard !spans.isEmpty else { return nil }
        for span in spans {
            if time >= span.lowerBound - 0.02 && time < span.upperBound - 0.04 {
                return duration > 0 ? min(duration, span.upperBound) : span.upperBound
            }
        }
        return nil
    }

    /// Evaluates whether playback at `time` has entered a peer-muted gap and jumps past it (or
    /// finishes cleanly when the gap extends to the end of the recording). Returns true when a jump
    /// or clean stop occurred.
    @discardableResult
    func handlePeerMutedGapTick(at time: Double) -> Bool {
        guard let next = Self.redactedGapJumpTarget(at: time, spans: peerMutedAudioSpans, duration: duration) else {
            return false
        }
        if duration > 0 && next >= duration - 0.05 {
            stopTimer()
            player?.pause()
            player?.currentTime = duration
            currentTime = duration
            isPlaying = false
            clearClipMetadata()
            return true
        }
        player?.currentTime = next
        currentTime = next
        applyMixerGain(at: next)
        return true
    }

    func toggleMuteSpeaker(_ speakerId: String) {
        if mutedSpeakerIds.contains(speakerId) {
            mutedSpeakerIds.remove(speakerId)
        } else {
            mutedSpeakerIds.insert(speakerId)
        }
        rebuildMixerPlan()
    }

    func clearMutedSpeakers() {
        guard !mutedSpeakerIds.isEmpty else { return }
        mutedSpeakerIds.removeAll()
        rebuildMixerPlan()
    }

    func toggleMuteBackgroundSounds() {
        muteBackgroundSounds.toggle()
        rebuildMixerPlan()
    }

    func toggleVoiceIsolation() {
        if isIsolatingVoices { return }
        if voiceIsolationEnabled {
            voiceIsolationEnabled = false
            voiceIsolationStatus = nil
            if let orig = originalAudioURL {
                swapAudioSource(to: orig)
            }
            return
        }
        if let cached = isolatedVoicesURL, FileManager.default.fileExists(atPath: cached.path) {
            voiceIsolationEnabled = true
            voiceIsolationStatus = nil
            swapAudioSource(to: cached)
            return
        }
        guard let dir = sessionDirectory else { return }
        let targetSessionId = sessionId
        isIsolatingVoices = true
        voiceIsolationProgress = 0.02
        voiceIsolationStatus = "Preparing voice isolator…"
        isolationTask?.cancel()
        isolationTask = Task { [weak self] in
            do {
                let url = try await MeetingVoiceIsolator.shared.isolateVoices(in: dir) { frac, status in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.sessionId == targetSessionId else { return }
                        self.voiceIsolationProgress = frac
                        self.voiceIsolationStatus = status
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self, self.sessionId == targetSessionId else { return }
                    self.isIsolatingVoices = false
                    self.voiceIsolationProgress = 1.0
                    self.voiceIsolationStatus = nil
                    self.isolatedVoicesURL = url
                    self.hasCachedIsolatedVoices = true
                    self.voiceIsolationEnabled = true
                    self.swapAudioSource(to: url)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.sessionId == targetSessionId else { return }
                    self.isIsolatingVoices = false
                    self.voiceIsolationProgress = 0
                    self.voiceIsolationStatus = "Voice isolation failed"
                    Log.info("meeting: LocalVQE voice isolation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func resetMixerState() {
        isolationTask?.cancel()
        isolationTask = nil
        if !mutedSpeakerIds.isEmpty { mutedSpeakerIds = [] }
        if muteBackgroundSounds { muteBackgroundSounds = false }
        if voiceIsolationEnabled { voiceIsolationEnabled = false }
        if isIsolatingVoices { isIsolatingVoices = false }
        if voiceIsolationProgress != 0 { voiceIsolationProgress = 0 }
        if voiceIsolationStatus != nil { voiceIsolationStatus = nil }
        if hasCachedIsolatedVoices { hasCachedIsolatedVoices = false }
        mixerPlan = .passThrough
        peerMutedAudioSpans = []
    }

    private func rebuildMixerPlan() {
        mixerPlan = MeetingAudioMixerPlan.build(
            segments: mixerSegments,
            mutedSpeakerIds: mutedSpeakerIds,
            soloSpeakerId: soloSpeakerId,
            muteBackgroundSounds: muteBackgroundSounds
        )
        applyMixerGain(at: currentTime)
        if isPlaying {
            startTimer()
        }
    }

    private func applyMixerGain(at time: Double) {
        guard let player else { return }
        if mixerPlan.isPassThrough {
            if player.volume != 1.0 { player.volume = 1.0 }
            return
        }
        let g = mixerPlan.gain(at: time)
        player.volume = g
        if skipMutedSections && isPlaying && g <= 0.01,
           let next = mixerPlan.nextAudibleTime(after: time),
           next > time + 0.15,
           next < duration
        {
            player.currentTime = next
            currentTime = next
            player.volume = mixerPlan.gain(at: next)
        }
    }

    private var swapGeneration = 0

    private func swapAudioSource(to url: URL) {
        swapGeneration &+= 1
        let request = swapGeneration
        let generation = loadGeneration
        prepQueue.async { [weak self] in
            guard let next = try? AVAudioPlayer(contentsOf: url) else { return }
            next.enableRate = true
            next.prepareToPlay()
            DispatchQueue.main.async {
                guard let self, self.loadGeneration == generation, self.swapGeneration == request else { return }
                self.installSource(next, url: url)
            }
        }
    }

    private func installSource(_ nextPlayer: AVAudioPlayer, url: URL) {
        let wasPlaying = isPlaying
        let savedTime = player?.currentTime ?? currentTime
        nextPlayer.delegate = self
        nextPlayer.rate = playbackRate
        player?.stop()
        player = nextPlayer
        audioURL = url
        let clamped = min(max(0, savedTime), max(0, nextPlayer.duration))
        nextPlayer.currentTime = clamped
        currentTime = clamped
        applyMixerGain(at: clamped)
        if wasPlaying {
            if nextPlayer.play() {
                isPlaying = true
                startTimer()
            }
        }
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func cyclePlaybackRate() {
        let nextIdx: Int
        if let idx = Self.supportedRates.firstIndex(where: { abs($0 - playbackRate) < 0.01 }) {
            nextIdx = (idx + 1) % Self.supportedRates.count
        } else {
            nextIdx = 0
        }
        setPlaybackRate(Self.supportedRates[nextIdx])
    }

    /// Plays at `rate` from here on, when it is one of `supportedRates`.
    func setPlaybackRate(_ rate: Float) {
        guard Self.supportedRates.contains(rate) else { return }
        playbackRate = rate
        player?.rate = rate
    }

    func stop() {
        loadGeneration &+= 1
        stopTimer()
        player?.stop()
        player = nil
        clearClipMetadata()
        if isLoading { isLoading = false }
        if isPlaying { isPlaying = false }
        if isAvailable { isAvailable = false }
        if audioURL != nil { audioURL = nil }
        if !waveformBins.isEmpty { waveformBins = [] }
        if !micWaveformBins.isEmpty { micWaveformBins = [] }
        if !sysWaveformBins.isEmpty { sysWaveformBins = [] }
        if currentTime != 0 { currentTime = 0 }
        if duration != 0 { duration = 0 }
        if sessionId != nil { sessionId = nil }
    }

    // MARK: - Real Audio Waveform Envelope Extraction

    /// Computes a normalized `0...1` RMS amplitude envelope across `binCount` equal time bins from
    /// raw mono PCM float samples using vDSP. Uses 95th-percentile normalization + a gentle
    /// perceptual curve so quiet speech remains readable while peaks stay crisp.
    static func computeWaveformEnvelope(samples: [Float], binCount: Int = defaultWaveformBinCount) -> [Float] {
        guard !samples.isEmpty, binCount > 0 else { return [] }
        let count = samples.count
        let actualBins = min(binCount, count)
        var rawRMS = [Float](repeating: 0, count: actualBins)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for b in 0..<actualBins {
                let s0 = (b * count) / actualBins
                let s1 = max(s0 + 1, ((b + 1) * count) / actualBins)
                let len = min(count - s0, s1 - s0)
                guard len > 0 else { continue }
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: s0), 1, &rms, vDSP_Length(len))
                rawRMS[b] = rms
            }
        }
        let sorted = rawRMS.sorted()
        let p95Index = min(sorted.count - 1, Int(Double(sorted.count) * 0.95))
        let refPeak = max(0.012, sorted[p95Index])
        return rawRMS.map { rms in
            let norm = min(1.0, max(0.0, rms / refPeak))
            return norm > 0 ? powf(norm, 0.72) : 0
        }
    }

    /// Reads an audio file (`.m4a` / `.wav`) and computes a normalized `0...1` RMS waveform envelope.
    static func computeWaveformEnvelope(from url: URL, binCount: Int = defaultWaveformBinCount) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else { return [] }
        let totalFrames = Int(file.length)
        guard totalFrames > 0 else { return [] }
        let format = file.processingFormat
        let chunkFrames = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
            return []
        }
        var mono: [Float] = []
        mono.reserveCapacity(totalFrames)
        let channels = max(1, Int(format.channelCount))
        while file.framePosition < file.length {
            let remaining = Int(file.length - file.framePosition)
            let toRead = AVAudioFrameCount(min(chunkFrames, remaining))
            do {
                try file.read(into: buffer, frameCount: toRead)
            } catch {
                break
            }
            let n = Int(buffer.frameLength)
            guard n > 0, let chData = buffer.floatChannelData else { break }
            if channels == 1 {
                mono.append(contentsOf: UnsafeBufferPointer(start: chData[0], count: n))
            } else {
                let inv = 1.0 / Float(channels)
                for i in 0..<n {
                    var sum: Float = 0
                    for c in 0..<channels { sum += chData[c][i] }
                    mono.append(sum * inv)
                }
            }
        }
        return computeWaveformEnvelope(samples: mono, binCount: binCount)
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === player else { return }
            self.stopTimer()
            self.isPlaying = false
            self.currentTime = self.duration
            self.clearClipMetadata()
        }
    }

    // MARK: - Synchronized Transcript Matching

    /// Returns the ID of the first segment actively being spoken at `time`, using a small lead/tail
    /// margin so highlighting feels snappy across consecutive turns.
    static func activeSegmentID(in segments: [MeetingSegment], at time: Double) -> String? {
        guard !segments.isEmpty, time >= 0 else { return nil }
        if let exact = segments.first(where: { time >= ($0.start - 0.05) && time <= ($0.end + 0.08) }) {
            return exact.id
        }
        return nil
    }

    /// Returns all segment IDs actively being spoken at `time` (multiple IDs during simultaneous overlap).
    static func activeSegmentIDs(in segments: [MeetingSegment], at time: Double) -> Set<String> {
        guard !segments.isEmpty, time >= 0 else { return [] }
        var out: Set<String> = []
        for seg in segments where time >= (seg.start - 0.05) && time <= (seg.end + 0.08) {
            out.insert(seg.id)
        }
        return out
    }

    /// Returns the index of the word actively being spoken at `time` within a turn's `words`
    /// (sorted by start). Binary search, so 30 Hz highlighting stays O(log N) on long turns.
    static func activeWordIndex(in words: [MeetingWord], at time: Double) -> Int? {
        guard !words.isEmpty else { return nil }
        // Last word whose (lead-adjusted) start is at or before `time`.
        var lo = 0
        var hi = words.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if words[mid].start - 0.04 <= time { lo = mid + 1 } else { hi = mid }
        }
        let candidate = lo - 1
        guard candidate >= 0 else { return nil }
        // Prefer the earliest word whose tail still covers `time` (matches the old linear scan).
        var j = candidate
        var exact: Int?
        while j >= 0 && j >= candidate - 3 {
            if time <= words[j].end + 0.06 { exact = j }
            j -= 1
        }
        if let exact { return exact }
        // Between words inside the same active turn: keep the most recently started word lit.
        var started = candidate
        while started >= 0 && words[started].start > time { started -= 1 }
        return started >= 0 ? started : nil
    }

    private func startTimer() {
        stopTimer()
        Self.lastPlayed = self
        // Run at 60 Hz when active gain-gating is enabled so cosine mute/unmute fades stay silky,
        // while keeping SwiftUI `currentTime` updates at 30 Hz.
        let highFreq = !mixerPlan.isPassThrough
        let interval = highFreq ? (1.0 / 60.0) : (1.0 / 30.0)
        tickCounter = 0
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self, let player = self.player, self.isPlaying else { return }
            let t = player.currentTime
            if self.handleBoundedPlaybackTick(at: t) {
                return
            }
            if self.handlePeerMutedGapTick(at: t) {
                return
            }
            self.applyMixerGain(at: t)
            self.tickCounter &+= 1
            if !highFreq || (self.tickCounter % 2 == 0) {
                self.currentTime = t
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }
}
