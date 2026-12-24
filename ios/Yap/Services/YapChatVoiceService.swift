import AVFoundation
import Combine
import Foundation
import YapCore
import YapMesh
import YapSpaces

/// The one microphone of Yap, for a voice note: the recording is a dictation of `YapSpeechService`, on the engine
/// and the feed that are there. No second audio session is ever opened.
///
/// While Ambient Listening is on it steps aside for the note, as it does for every dictation: what is said into
/// a note is the note's, and not the conversation's. During a meeting there are no voice notes, because the
/// recording of the meeting would have a hole where they were.
@MainActor
final class YapChatVoiceService: @preconcurrency YapMeshMicrophone {
    /// Whether a note has the microphone now.
    private(set) var isRecording = false
    private unowned let app: YapAppModel
    /// Another one with each note.
    private var turn = 0
    private var recorded: (([Float]) -> Void)?
    private var transcribed: ((YapMeshAttachment.Transcript?) -> Void)?

    init(app: YapAppModel) { self.app = app }

    /// Why there can be none now, or nil.
    var obstacle: String? {
        if app.activeMeeting != nil { return "A meeting is being recorded. Voice notes are back when it ends." }
        if app.speechService.isDictating || app.isDictating || app.islandDictation != nil { return "Yap is taking dictation. Try again in a moment." }
        return nil
    }

    func start(heard: @escaping (Double, String) -> Void, lost: @escaping (String) -> Void) {
        if let obstacle { return DispatchQueue.main.async { lost(obstacle) } }
        turn += 1
        let turn = turn
        isRecording = true
        app.speechService.startDictation(
            preferredEngine: app.effectiveSpeechEngine,
            // What somebody says to somebody else stays on this iPhone, whatever Settings → Compute says.
            usesPairedMac: false,
            onRecorded: { [weak self] samples in
                guard let self, self.turn == turn else { return }
                self.isRecording = false
                self.recorded?(Self.shaped(samples))
                self.recorded = nil
            },
            onTaken: { [weak self] in
                guard let self, self.turn == turn else { return }
                self.end()
                lost("The microphone was needed for something else.")
            },
            onPartial: { [weak self] words, level in if self?.turn == turn { heard(level, words) } },
            onComplete: { [weak self] words, engine, _ in
                guard let self, self.turn == turn else { return }
                let done = self.transcribed
                self.end()
                done?(words.isEmpty ? nil : self.transcript(words, engine))
            },
            onError: { [weak self] problem in
                guard let self, self.turn == turn else { return }
                // The recording may be there all the same: only its words are not.
                if let done = self.transcribed, self.recorded == nil {
                    self.end()
                    done(nil)
                } else {
                    self.end()
                    lost(problem)
                }
            })
    }

    func stop(_ recorded: @escaping ([Float]) -> Void, transcript: @escaping (YapMeshAttachment.Transcript?) -> Void) {
        self.recorded = recorded
        transcribed = transcript
        app.speechService.stopDictation()
    }

    /// Only one's own recording: another one that has the microphone by now is not this one's to stop.
    func cancel() {
        guard isRecording || transcribed != nil else { return }
        end()
        app.speechService.cancelDictation()
    }

    private func end() {
        turn += 1
        isRecording = false
        recorded = nil
        transcribed = nil
    }

    private func transcript(_ words: String, _ engine: YapSpeechEngine) -> YapMeshAttachment.Transcript {
        let text = app.formatter.format(words, config: app.settings.formatting, vocabulary: app.settings.activeVocabulary, snippets: [])
        return .init(
            text.trimmingCharacters(in: .whitespacesAndNewlines), language: Locale.current.language.languageCode?.identifier ?? "",
            engine: engine == .parakeetLocal ? "Parakeet" : "Apple")
    }

    /// A note of somebody else's that came without words, read here.
    func read(_ file: Data) async -> YapMeshAttachment.Transcript? {
        guard let samples = await Task.detached(priority: .userInitiated, operation: { YapMeshVoiceCodec.decode(file) }).value,
              let read = await app.speechService.readNote(samples, preferred: app.effectiveSpeechEngine), !app.yapperLock.isLocked else { return nil }
        return transcript(read.text, read.engine)
    }

    /// The Simulator records a tone that is as loud all the time. With the rise and fall of a voice its waveform
    /// can be looked at.
    private static func shaped(_ samples: [Float]) -> [Float] {
        #if targetEnvironment(simulator)
        return samples.enumerated().map { index, sample in
            let time = Double(index) / YapMeshVoiceCodec.sampleRate
            return sample * Float(0.05 + abs(sin(time * 2.1) * sin(time * 5.3 + 1)) * 6)
        }
        #else
        return samples
        #endif
    }
}

/// How far the one that plays is. Ten times a second, so only the bar of that one listens to it: everything else of
/// a player changes with a press.
@MainActor
final class YapChatPlayerClock: ObservableObject {
    @Published var position: TimeInterval = 0
}

/// Plays a voice note or a clip, from memory. One at a time, and none under Privacy Lock.
@MainActor
final class YapChatPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let rates: [Float] = [1, 1.5, 2]

    /// The message that plays or is paused.
    @Published private(set) var current: Data?
    @Published private(set) var isPlaying = false
    @Published private(set) var rate: Float = 1
    let time = YapChatPlayerClock()
    private(set) var duration: TimeInterval = 0
    var position: TimeInterval { time.position }

    private unowned let app: YapAppModel
    private var player: AVAudioPlayer?
    private var claim: YapAudioSessionClaims.Claim?
    /// The session is being switched off for whoever had it before. It begins once that is over.
    private var isWaiting = false
    private var clock: Timer?
    /// A chime says something by its pitch and its length. Only a voice is played faster.
    private var isChime = false
    private var observers: [NSObjectProtocol] = []

    init(app: YapAppModel) {
        self.app = app
        super.init()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                // AirPods taken out: a note does not go on out loud.
                guard raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                MainActor.assumeIsolated { self?.hush() }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.hush() }
            }
        ]
        YapMeetingPlaybackGate.shared.register(self) { [weak self] in self?.stop() }
        YapAudiblePlayback.shared.register(self) { [weak self] in self?.isPlaying == true }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private var isMicrophoneInUse: Bool { YapVisualCaptureService.shared.isMicrophoneInUse }
    /// Privacy Lock as it is saved, and the lock of whatever plays in Yap.
    private var isLocked: Bool { app.yapperLock.isLocked || YapMeetingPlaybackGate.shared.isLocked }

    /// Tells those in the room, by ear, that they are in it.
    func chime(_ token: UInt32) {
        let samples = YapTableChime.synthesize(token: token, sampleRate: YapMeshVoiceCodec.sampleRate)
        // A moment of quiet around it: a speaker that is just waking up swallows the beginning.
        let quiet = [Float](repeating: 0, count: Int(YapMeshVoiceCodec.sampleRate * 0.4))
        guard let file = YapMeshVoiceCodec.encode(quiet + samples + quiet, bitRate: 64_000) else { return }
        stop()
        toggle(Data("chime".utf8) + withUnsafeBytes(of: token) { Data($0) }, duration: 1.6, isChime: true, file: { file }, failed: { _ in })
    }

    func progress(of id: Data) -> Double { id == current && duration > 0 ? min(1, position / duration) : 0 }

    /// `file` is only asked for when it is needed, and the lock is asked again after it came.
    func toggle(
        _ id: Data, duration: TimeInterval, isChime: Bool = false, file: @escaping () async throws -> Data, failed: @escaping (String) -> Void
    ) {
        guard !isLocked else { return stop() }
        if id == current, let player {
            if isPlaying { pause() } else if !isWaiting { begin(player) }
            return
        }
        stop()
        current = id
        self.isChime = isChime
        self.duration = duration
        Task { [weak self] in
            do {
                let data = try await file()
                guard let self, self.current == id else { return }
                guard !self.isLocked else { return self.stop() }
                let player = try AVAudioPlayer(data: data, fileTypeHint: YapMeshVoiceCodec.typeHint)
                player.delegate = self
                player.enableRate = !isChime
                self.player = player
                self.begin(player)
            } catch {
                guard let self, self.current == id else { return }
                self.stop()
                failed(YapMeshWords.problem(error))
            }
        }
    }

    private func begin(_ player: AVAudioPlayer) {
        guard !isLocked else { return stop() }
        guard hasSession() else { return }
        guard switchSessionOn() else { return stop() }
        player.rate = isChime ? 1 : rate
        isPlaying = player.play()
        guard isPlaying else { return stop() }
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                guard !self.isLocked else { return self.stop() }
                self.time.position = min(self.duration, player.currentTime)
            }
        }
    }

    private func pause() {
        clock?.invalidate()
        clock = nil
        player?.pause()
        isPlaying = false
    }

    /// Nothing is heard from now on without another press, also not what was about to begin.
    private func hush() {
        if isPlaying { pause() } else if isWaiting || player == nil { stop() }
    }

    func seek(_ id: Data, to fraction: Double) {
        guard id == current, let player else { return }
        time.position = min(max(fraction, 0), 1) * duration
        player.currentTime = position
    }

    func nextRate() {
        rate = Self.rates[((Self.rates.firstIndex(of: rate) ?? 0) + 1) % Self.rates.count]
        if isPlaying, !isChime { player?.rate = rate }
    }

    func stop() {
        clock?.invalidate()
        clock = nil
        player?.stop()
        player = nil
        isPlaying = false
        isWaiting = false
        time.position = 0
        current = nil
        isChime = false
        guard let claim else { return }
        self.claim = nil
        // Something started listening meanwhile: the session is theirs.
        if isMicrophoneInUse { YapAudioSessionClaims.shared.relinquish(claim) } else { app.speechService.releaseAudioSession(claim) }
    }

    /// Whether it can begin now. Otherwise it begins by itself as soon as the session is free.
    private func hasSession() -> Bool {
        guard !isMicrophoneInUse, claim.map({ !YapAudioSessionClaims.shared.isCurrent($0) }) ?? true else { return true }
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { [weak self] claim in
            Task { @MainActor in self?.sessionIsFree(claim) }
        }
        self.claim = claim
        isWaiting = mustWait
        return !mustWait
    }

    private func sessionIsFree(_ claim: YapAudioSessionClaims.Claim) {
        guard isWaiting, self.claim == claim, let player else { return }
        isWaiting = false
        // Somebody else has begun with it meanwhile, or the lock came on.
        guard !app.yapperLock.isLocked, YapAudioSessionClaims.shared.isCurrent(claim) else { return stop() }
        begin(player)
    }

    /// While Yap has the microphone the session is the recorder's, and this plays through it as it is.
    private func switchSessionOn() -> Bool {
        guard !isMicrophoneInUse else { return true }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            return true
        } catch { return false }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { stop() }
}
