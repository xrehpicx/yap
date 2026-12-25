import Foundation

/// Reads Ambient's newest audio for Quick Catch-Up when the dictation model cannot, and measures
/// its voices.
///
/// The words come from the recognizer live meetings are previewed with, in a process of its own
/// that ends a while after it was last asked. The voices come from the speaker model that is on
/// disk already. Neither downloads anything, and neither keeps any audio.
final class CatchUpBackupRecognizer: @unchecked Sendable {
    private static let idleSeconds: TimeInterval = 90

    private let queue = DispatchQueue(label: "yap.catch-up.recognizer", qos: .userInitiated)
    private let lock = NSLock()
    private var worker: MeetingPreviewWorkerClient?
    private var uses = 0

    private func current() -> MeetingPreviewWorkerClient {
        lock.withLock {
            uses += 1
            if let worker { return worker }
            let made = MeetingPreviewWorkerClient()
            worker = made
            return made
        }
    }

    /// Nil when it is not free, or did not answer.
    func transcribe(_ samples: [Float], while isFree: @escaping @Sendable () async -> Bool) async -> QuickRecapLiveASRResult? {
        guard await isFree() else { return nil }
        let worker = current()
        let heard: QuickRecapLiveASRResult? = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: worker.transcribeWithWordTimes(samples16k: samples)) }
        }
        stopWhenIdle()
        return heard
    }

    private func stopWhenIdle() {
        let asked = lock.withLock { uses }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.idleSeconds) { [weak self] in
            guard let self, self.lock.withLock({ self.uses }) == asked else { return }
            self.stop()
        }
    }

    /// Ends the process, and with it whatever it was reading. The next request starts another.
    func stop() {
        let ended = lock.withLock {
            defer { worker = nil }
            return worker
        }
        // It may be in the middle of an answer, and must not be waited for here.
        guard let ended else { return }
        DispatchQueue.global(qos: .utility).async { ended.stop() }
    }

    /// Nil for a clip that says too little about a voice, and for all of them without the model.
    static func voices(of clips: [[Float]]) async -> [[Float]?] {
        var found: [[Float]?] = []
        for clip in clips {
            guard !Task.isCancelled else { break }
            let samples = clip.count > 160_000 ? Array(clip.prefix(160_000)) : clip
            guard let span = MakimaSpeakerVerifier.voiceSpan(samples)?.samples, span.count >= 16_000 else {
                found.append(nil)
                continue
            }
            found.append(try? await MakimaSpeakerVerifier.shared.embeddings(samples, spans: [span]).first)
        }
        return found + Array(repeating: nil, count: clips.count - found.count)
    }
}
