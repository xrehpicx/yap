import AVFoundation
import Combine
import Foundation

/// The microphone of this Mac, for a voice note: a `Recorder`, behind the same boundary for Objective-C exceptions
/// as every dictation. Not while Yap records something else.
final class ChatVoice: YapMeshMicrophone {
    /// Why there can be none now, or nil. Until the app has said how it can be told, there is none.
    var obstacle: () -> String? = { "Yap isn’t ready to record yet." }
    /// What the recognizer makes of it, and which one it was.
    var transcribe: ([Float]) async -> (text: String, engine: String)? = { _ in nil }
    /// From now on, or no longer: Ambient does not take down what is said into a note.
    var holdsMicrophone: (Bool) -> Void = { _ in }

    private(set) var isRecording = false { didSet { if isRecording != oldValue { holdsMicrophone(isRecording) } } }
    private var recorder: Recorder?
    private var clock: Timer?
    private var lost: ((String) -> Void)?

    func start(heard: @escaping (Double, String) -> Void, lost: @escaping (String) -> Void) {
        if let obstacle = obstacle() { return DispatchQueue.main.async { lost(obstacle) } }
        let recorder = Recorder(learnsVoice: false)
        recorder.keepsPrepared = false
        isRecording = true
        do { try recorder.start() } catch {
            isRecording = false
            return DispatchQueue.main.async { lost("No microphone was found.") }
        }
        self.recorder = recorder
        self.lost = lost
        clock = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak recorder] _ in
            if let recorder { heard(Double(recorder.level), "") }
        }
    }

    private func close() -> Recorder? {
        clock?.invalidate()
        clock = nil
        lost = nil
        defer {
            recorder = nil
            isRecording = false
        }
        return recorder
    }

    func stop(_ recorded: @escaping ([Float]) -> Void, transcript: @escaping (YapMeshAttachment.Transcript?) -> Void) {
        let raw = close()?.stopRaw() ?? [], transcribe = transcribe
        Task { @MainActor in
            let samples = await Task.detached(priority: .userInitiated) { Recorder.resample(raw) }.value
            recorded(samples)
            transcript(await transcribe(samples).map { Self.transcript($0) })
        }
    }

    func cancel() { close()?.discard() }

    /// A dictation or a meeting needs the microphone, and comes first. Nothing of the note is kept.
    func giveWay() {
        guard isRecording else { return }
        let lost = lost
        cancel()
        lost?("The microphone was needed for something else.")
    }

    static func transcript(_ read: (text: String, engine: String)) -> YapMeshAttachment.Transcript {
        .init(read.text.trimmingCharacters(in: .whitespacesAndNewlines), engine: read.engine)
    }
}

/// How far the one that plays is. Ten times a second, so only the bar of that one listens to it: everything else of
/// a player changes with a click.
final class ChatPlayerClock: ObservableObject {
    @Published var position: TimeInterval = 0
}

/// Plays a voice note or a clip, from memory. One at a time. On the main thread.
final class ChatPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate, @unchecked Sendable {
    static let rates: [Float] = [1, 1.5, 2]
    @Published private(set) var current: Data?
    @Published private(set) var isPlaying = false
    @Published private(set) var rate: Float = 1
    let time = ChatPlayerClock()
    /// For what does not play: it stands still, and nothing that listens to it is drawn again.
    private let still = ChatPlayerClock()
    var position: TimeInterval { time.position }
    private let isLocked: () -> Bool
    private var player: AVAudioPlayer?
    private var duration: TimeInterval = 0
    /// Runs only while something is heard.
    private(set) var clock: Timer?

    init(isLocked: @escaping () -> Bool) { self.isLocked = isLocked }

    func progress(of id: Data) -> Double { id == current && duration > 0 ? min(1, position / duration) : 0 }

    /// The clock of this message: the one that runs while it plays.
    func clock(of id: Data) -> ChatPlayerClock { current == id ? time : still }

    func toggle(_ id: Data, duration: TimeInterval, file: @escaping () async throws -> Data, failed: @escaping (String) -> Void) {
        guard !isLocked() else { return stop() }
        if id == current, let player {
            if isPlaying { pause() } else { begin(player) }
            return
        }
        stop()
        current = id
        self.duration = duration
        Task { @MainActor [weak self] in
            do {
                let data = try await file()
                // Another one was pressed, or the lock may have come on.
                guard let self, self.current == id else { return }
                guard !self.isLocked() else { return self.stop() }
                let player = try AVAudioPlayer(data: data, fileTypeHint: YapMeshVoiceCodec.typeHint)
                player.delegate = self
                player.enableRate = true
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
        guard !isLocked() else { return stop() }
        player.rate = rate
        isPlaying = player.play()
        guard isPlaying else { return stop() }
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let player = self.player else { return }
            guard !self.isLocked() else { return self.stop() }
            self.time.position = min(self.duration, player.currentTime)
        }
    }

    private func pause() {
        clock?.invalidate()
        clock = nil
        player?.pause()
        isPlaying = false
    }

    func seek(_ id: Data, to fraction: Double) {
        guard id == current, let player else { return }
        time.position = min(max(fraction, 0), 1) * duration
        player.currentTime = position
    }

    func nextRate() {
        rate = Self.rates[((Self.rates.firstIndex(of: rate) ?? 0) + 1) % Self.rates.count]
        player?.rate = rate
    }

    func stop() {
        clock?.invalidate()
        clock = nil
        player?.stop()
        player = nil
        isPlaying = false
        time.position = 0
        current = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { DispatchQueue.main.async { [weak self] in self?.stop() } }
}
