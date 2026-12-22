import Accelerate
import CoreML
import Foundation
import YapCore

/// Hears the sounds that are not speech (laughter, applause, a doorbell, an alarm, a dog)
/// in Ambient and meeting audio, with Xiaomi's open-source Apache-2.0 CED-Tiny audio tagger
/// (`mispeech/ced-tiny`, about 11 MB) run through Core ML. A port of Yap for Mac's
/// `MeetingSoundEventDetector`.
///
/// The model turns 2.55 s of 16 kHz audio into a probability for each of AudioSet's 527
/// classes. Which classes matter and how sure the model has to be is plain logic in YapCore
/// (`YapSoundEventRules`); this file only loads the model and runs it.
///
/// The model ships inside Yap.app (`yap-sound-tagger-coreml`). When it is not in the bundle
/// `detect` returns nothing. Yap app target only: the extensions never link Core ML.
final class YapSoundEventDetector: @unchecked Sendable {
    static let directoryName = "yap-sound-tagger-coreml"
    static let modelFileName = "YapSoundTagger.mlmodelc"

    static var bundledDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Runs on the CPU, as the Mac's always-on Ambient worker does: it stays off the Neural
    /// Engine, where Parakeet is transcribing the same audio.
    static let shared = YapSoundEventDetector(computeUnits: .cpuOnly)

    let computeUnits: MLComputeUnits

    private let lock = NSLock()
    private var model: MLModel?
    private var labels: [String] = []
    private var loaded = false
    private var loadFailed = false

    init(computeUnits: MLComputeUnits = .cpuOnly) {
        self.computeUnits = computeUnits
    }

    private static func hasValidModel(in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(modelFileName).path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent("labels.json").path)
    }

    private var activeDirectory: URL? {
        guard let bundled = Self.bundledDirectory, Self.hasValidModel(in: bundled) else { return nil }
        return bundled
    }

    /// The model and its labels are in the app bundle.
    var isAvailable: Bool {
        activeDirectory != nil
    }

    var isLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return model != nil
    }

    /// Lets go of the model, so memory goes back to where it was once Ambient Listening and
    /// meetings are both off.
    func unload() {
        lock.lock()
        let wasLoaded = model != nil
        model = nil
        loaded = false
        loadFailed = false
        lock.unlock()
        if wasLoaded {
            yapLog(.audio, "sound_tagger.unloaded")
        }
    }

    /// Loads the model ahead of the first utterance. Safe to call from any queue.
    func warmUp() {
        _ = ensureLoaded()
    }

    /// The sounds in one utterance of 16 kHz mono audio, strongest first.
    func detect(samples16k: [Float]) -> [YapDetectedSound] {
        listen(samples16k: samples16k).sounds
    }

    /// The sounds in one utterance of 16 kHz mono audio, and whether somebody may be talking in
    /// it. Each half-overlapped 2.55 s window is classified; a window too quiet to hold anything
    /// is skipped. Without the model, or when it fails on a window, speech is not ruled out.
    func listen(samples16k: [Float]) -> YapSoundReading {
        guard !samples16k.isEmpty, ensureLoaded() else { return YapSoundReading() }
        lock.lock()
        let model = self.model
        let labels = self.labels
        lock.unlock()
        guard let model, !labels.isEmpty else { return YapSoundReading() }

        var windows: [[YapDetectedSound]] = []
        var mayHoldSpeech = false
        for offset in YapSoundEventRules.windowOffsets(sampleCount: samples16k.count) {
            let count = min(samples16k.count - offset, YapSoundEventRules.windowSamples)
            var rms: Float = 0
            var peak: Float = 0
            samples16k.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(count))
                vDSP_maxmgv(base + offset, 1, &peak, vDSP_Length(count))
            }
            guard YapSoundEventRules.isAudible(rms: rms, peak: peak) else { continue }
            guard let probs = predictWindow(samples16k, offset: offset, count: count, model: model) else {
                mayHoldSpeech = true
                continue
            }
            mayHoldSpeech = mayHoldSpeech || YapSoundEventRules.mayHoldSpeech(probs: probs, labels: labels)
            let sounds = YapSoundEventRules.sounds(probs: probs, labels: labels)
            if !sounds.isEmpty {
                windows.append(sounds)
            }
        }
        return YapSoundReading(sounds: YapSoundEventRules.merge(windows), mayHoldSpeech: mayHoldSpeech)
    }

    // MARK: - Core ML Inference & Loading

    private func predictWindow(_ samples: [Float], offset: Int, count: Int, model: MLModel) -> [Float]? {
        autoreleasepool {
            let window = YapSoundEventRules.windowSamples
            guard let array = try? MLMultiArray(shape: [1, NSNumber(value: window)], dataType: .float32) else {
                return nil
            }
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: window)
            let copyCount = min(count, window)
            samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                pointer.update(from: base + offset, count: copyCount)
            }
            if copyCount < window {
                pointer.advanced(by: copyCount).update(repeating: 0, count: window - copyCount)
            }
            guard
                let provider = try? MLDictionaryFeatureProvider(dictionary: [
                    "audio": MLFeatureValue(multiArray: array)
                ]),
                let output = try? model.prediction(from: provider),
                let probsArray = output.featureValue(for: "probs")?.multiArrayValue
            else {
                return nil
            }
            let classCount = probsArray.count
            var probs = [Float](repeating: 0, count: classCount)
            switch probsArray.dataType {
            case .float32:
                let values = probsArray.dataPointer.bindMemory(to: Float.self, capacity: classCount)
                for i in 0..<classCount { probs[i] = values[i] }
            #if arch(arm64)
            case .float16:
                let values = probsArray.dataPointer.bindMemory(to: Float16.self, capacity: classCount)
                for i in 0..<classCount { probs[i] = Float(values[i]) }
            #endif
            default:
                for i in 0..<classCount { probs[i] = probsArray[i].floatValue }
            }
            return probs
        }
    }

    private func ensureLoaded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if loaded && model != nil { return true }
        if loadFailed { return false }

        guard let directory = activeDirectory else {
            loadFailed = true
            return false
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            let labelData = try Data(contentsOf: directory.appendingPathComponent("labels.json"))
            let decodedLabels = try JSONDecoder().decode([String].self, from: labelData)
            guard !decodedLabels.isEmpty else {
                loadFailed = true
                yapLog(.audio, "sound_tagger.load_failed", ["reason": "labels"])
                return false
            }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = computeUnits
            let loadedModel = try MLModel(
                contentsOf: directory.appendingPathComponent(Self.modelFileName),
                configuration: configuration
            )
            model = loadedModel
            labels = decodedLabels
            loaded = true
            yapLog(.audio, "sound_tagger.loaded", [
                "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
                "classes": decodedLabels.count
            ])
            return true
        } catch {
            loadFailed = true
            yapLog(.audio, "sound_tagger.load_failed", ["code": YapDiagnosticLog.code(for: error)])
            return false
        }
    }
}
