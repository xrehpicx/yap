@preconcurrency import CoreML
import FluidAudio
import Foundation
import YapCore

/// Measures what the voice of one utterance sounded like, for telling the speakers of a
/// meeting recorded on this iPhone apart.
///
/// Two ways, and a meeting uses one of them from its first word to its last:
///
///   neural     FluidAudio's speaker model (WeSpeaker, 256 numbers a voice), when the
///              Speaker Separation pack is on this iPhone: downloaded with the Studio
///              tier, or by itself in Model Storage. It is loaded from disk the first
///              time a meeting needs it and let go of when the last meeting is over.
///              Nothing is ever downloaded from here.
///   acoustic   `YapVoiceFingerprint`: pitch and timbre, worked out with no model. What
///              every iPhone has, from the first meeting.
///
/// The audio is looked at here and nowhere kept: what leaves is a `YapVoiceprint`, a few
/// numbers from which nothing that was said can be recovered. Grouping them into speakers
/// is `YapMobileSpeakerClusterer`'s work, in `YapAppModel`.
///
/// Everything runs on this actor, off the main thread and off the audio thread. The
/// speaker model runs on the CPU: a meeting is mostly recorded with the iPhone locked,
/// where the Neural Engine and the GPU are not to be had.
actor YapMobileDiarizer {
    static let shared = YapMobileDiarizer()

    /// The model takes ten seconds of audio; a longer utterance gives its middle.
    private static let clipSamples = 160_000
    /// Less than this is not enough of a voice for the model to say whose it is.
    private static let minNeuralSamples = 16_000
    /// An utterance that takes longer than this to measure goes without a voiceprint,
    /// so a slow model never holds up the transcript.
    static let deadline: TimeInterval = 4

    private var manager: DiarizerManager?
    /// The model is on disk but would not load. Not tried again until Yap is restarted
    /// or the pack is installed again.
    private var loadFailed = false
    /// Which way each meeting being recorded is measured.
    private var engines: [UUID: YapSpeakerEngine] = [:]
    /// Meetings that are saved. An utterance of one that is transcribed only now is not
    /// measured: that would load the speaker model again, for a meeting whose voices have
    /// been gone over already, with nobody left to let go of it.
    private var ended: Set<UUID> = []

    // MARK: - The Speaker Model On Disk

    private nonisolated static var modelURLs: (segmentation: URL, embedding: URL) {
        let directory = YapModelStorageManager.directory(for: .speakers)
        return (
            directory.appendingPathComponent(ModelNames.Diarizer.segmentationFile, isDirectory: true),
            directory.appendingPathComponent(ModelNames.Diarizer.embeddingFile, isDirectory: true)
        )
    }

    /// The Speaker Separation pack is on this iPhone, complete.
    nonisolated static var isNeuralInstalled: Bool {
        let directory = YapModelStorageManager.directory(for: .speakers)
        let files = FileManager.default
        // The marker is written by Model Storage once the pack downloaded and loaded.
        guard files.fileExists(atPath: directory.appendingPathComponent(".yap-installed").path) else { return false }
        let urls = modelURLs
        return files.fileExists(atPath: urls.segmentation.path) && files.fileExists(atPath: urls.embedding.path)
    }

    private func loadedManager() -> DiarizerManager? {
        if let manager { return manager }
        guard !loadFailed, Self.isNeuralInstalled else { return nil }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let urls = Self.modelURLs
        do {
            let models = try DiarizerModels.load(
                localSegmentationModel: urls.segmentation,
                localEmbeddingModel: urls.embedding,
                configuration: configuration
            )
            let loaded = DiarizerManager()
            loaded.initialize(models: models)
            manager = loaded
            yapLog(.audio, "diarizer.loaded", ["ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)])
            return loaded
        } catch {
            loadFailed = true
            yapLog(.audio, "diarizer.load_failed", ["code": YapDiagnosticLog.code(for: error)])
            return nil
        }
    }

    // MARK: - A Meeting

    /// A meeting recording has started: decide how its voices are measured, and have the
    /// speaker model in memory before the first sentence ends.
    @discardableResult
    func begin(meeting: UUID) -> YapSpeakerEngine {
        if let engine = engines[meeting] { return engine }
        guard !ended.contains(meeting) else { return .acoustic }
        let engine: YapSpeakerEngine = loadedManager() != nil ? .neural : .acoustic
        engines[meeting] = engine
        yapLog(.audio, "diarizer.meeting", ["engine": engine.rawValue])
        return engine
    }

    /// The meeting is saved. With no meeting left, the speaker model is let go of.
    func end(meeting: UUID) {
        engines[meeting] = nil
        ended.insert(meeting)
        guard engines.isEmpty, let manager else { return }
        manager.cleanup()
        self.manager = nil
        yapLog(.audio, "diarizer.released")
    }

    /// What the voice of one utterance sounded like. `nil` when there is too little of a
    /// voice in it to say, or the model failed on it; the turn then goes to whoever was
    /// speaking before.
    ///
    /// - Parameters:
    ///   - samples: the utterance, 16 kHz mono. Not kept.
    ///   - speechSeconds: how much of it was speech.
    private func measure(samples: [Float], speechSeconds: Double, meeting: UUID) -> YapVoiceprint? {
        guard !ended.contains(meeting) else { return nil }
        switch begin(meeting: meeting) {
        case .acoustic:
            return YapVoiceFingerprint.voiceprint(samples: samples)
        case .neural:
            guard samples.count >= Self.minNeuralSamples, let manager = loadedManager() else { return nil }
            let clip: ArraySlice<Float>
            if samples.count > Self.clipSamples {
                let start = (samples.count - Self.clipSamples) / 2
                clip = samples[start..<(start + Self.clipSamples)]
            } else {
                clip = samples[...]
            }
            guard let embedding = try? manager.extractSpeakerEmbedding(from: Array(clip)),
                  manager.validateEmbedding(embedding) else { return nil }
            let seconds = speechSeconds > 0 ? speechSeconds : Double(samples.count) / YapVoiceFingerprint.sampleRate
            return YapVoiceprint(engine: .neural, vector: embedding, speechSeconds: seconds)
        }
    }

    /// As `measure`, given up on after `deadline` seconds.
    nonisolated func voiceprint(samples: [Float], speechSeconds: Double, meeting: UUID) async -> YapVoiceprint? {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let answer = Answer()
        let result: YapVoiceprint? = await withCheckedContinuation { continuation in
            answer.continuation = continuation
            Task.detached(priority: .utility) {
                answer.resume(await self.measure(samples: samples, speechSeconds: speechSeconds, meeting: meeting))
            }
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(Self.deadline))
                answer.resume(nil)
            }
        }
        // Which way and how long. Never the audio, and never the numbers.
        yapLog(.audio, "diarizer.voiceprint", [
            "engine": result?.engine.rawValue,
            "found": result != nil,
            "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
        ])
        return result
    }

    /// Resumes once, whichever of the measurement and the deadline gets there first.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        var continuation: CheckedContinuation<YapVoiceprint?, Never>?

        func resume(_ value: YapVoiceprint?) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }
}
