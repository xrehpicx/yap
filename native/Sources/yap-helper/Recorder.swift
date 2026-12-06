import AVFoundation
import CoreAudio
import FluidAudio

/// Captures the default input device and hands back 16 kHz mono samples.
///
/// The next take's engine is built and prepared ahead of time, which roughly halves the time from
/// pressing the hotkey to capturing audio (~40 ms instead of ~100 ms). A prepared engine does
/// not run the microphone; only `start()` does.
final class Recorder {
    enum RecorderError: LocalizedError {
        case noInputDevice
        var errorDescription: String? { "No microphone input is available." }
    }

    static let targetSampleRate = 16_000.0

    private var engine: AVAudioEngine?
    private var prepared: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let lock = NSLock()
    /// Prior segments recorded before a mid-take audio device/format change.
    private var segments: [(samples: [Float], sampleRate: Double)] = []
    private var samples: [Float] = []
    private var sampleRate = 48_000.0
    private var currentLevel: Float = 0
    /// Monotonic uptime seconds of the most recent speech frame above the dynamic floor (for adaptive tail).
    private var lastSpeechUptime: TimeInterval = 0
    private var heardSpeech = false
    /// Ambient noise floor and peak RMS observed during the current take (used to compute a
    /// relative speech threshold so quiet mics and soft trailing fricatives are not clipped).
    private var noiseFloorRMS: Float = .infinity
    private var peakRMS: Float = 0
    private var observedFrames = 0
    /// Optional real-time chunk callback invoked on the audio tap thread `(monoSamples, sampleRate)`.
    private var chunkHandler: (([Float], Double) -> Void)?

    /// Computes a relative speech RMS threshold from the take's ambient noise floor and peak level.
    /// Bounded to `[0.004, 0.015]` so quiet/distant mics still register soft endings while loud
    /// room fans do not falsely count as speech.
    static func speechThreshold(noiseFloor: Float, peakRMS: Float) -> Float {
        let floorEstimate = noiseFloor.isFinite ? noiseFloor : 0.003
        let relative = max(floorEstimate * 2.5, peakRMS * 0.12)
        return min(0.015, max(0.004, relative))
    }

    init() {
        // A prepared engine is bound to the input device it was built for.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) {
            [weak self] _, _ in
            guard let self else { return }
            self.discardPrepared()
            if self.engine != nil {
                self.recoverFromDeviceChange()
            } else if self.keepsPrepared {
                self.prepare()
            }
        }
    }

    /// Recent input loudness, 0...1. Safe to read from any thread.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentLevel
    }

    /// Seconds elapsed since the last audio buffer exceeded the speech floor, or `nil` if no
    /// speech has been detected yet in the current take. Safe to read from any thread.
    var silenceDuration: TimeInterval? {
        lock.lock()
        let heard = heardSpeech
        let last = lastSpeechUptime
        lock.unlock()
        guard heard else { return nil }
        return max(0, ProcessInfo.processInfo.systemUptime - last)
    }

    /// (heard speech this take, uptime of the last speech frame). Identifies "the same silence" across
    /// calls: if `last` is unchanged, no new speech has arrived. Safe to read from any thread.
    var speechMarker: (heard: Bool, last: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        return (heardSpeech, lastSpeechUptime)
    }

    /// Sets or clears a live audio chunk callback for streaming ASR while recording.
    func setChunkHandler(_ handler: (([Float], Double) -> Void)?) {
        lock.lock()
        chunkHandler = handler
        lock.unlock()
    }

    var isRecording: Bool { engine != nil }

    /// Whether to keep the next take's engine ready. Off while Yap is switched off, so it holds
    /// nothing of the audio system.
    var keepsPrepared = true {
        didSet { if !keepsPrepared { discardPrepared() } }
    }

    /// Gets the next take's engine ready. Call from the main thread when nothing is waiting on it:
    /// building an engine takes a few tens of milliseconds.
    func prepare() {
        guard keepsPrepared, engine == nil, prepared == nil else { return }
        do {
            prepared = try makeEngine()
        } catch {
            Log.info("recorder: could not prepare the microphone: \(error.localizedDescription)")
        }
    }

    func start() throws {
        var engine = try prepared ?? makeEngine()
        prepared = nil
        do {
            try begin(engine)
        } catch {
            // The prepared engine may have gone stale (sleep, device reconfigured); retry fresh.
            engine.inputNode.removeTap(onBus: 0)
            engine = try makeEngine()
            try begin(engine)
        }
        self.engine = engine
        observeConfigChanges(for: engine)
    }

    /// Stops capturing and immediately discards the audio buffer without resampling.
    func discard() {
        stopEngine()
        lock.lock()
        segments.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: false)
        currentLevel = 0
        lock.unlock()
    }

    /// Stops capturing and returns raw sample-rate segments so resampling can run off the main thread.
    func stopRaw() -> [(samples: [Float], sampleRate: Double)] {
        guard engine != nil else { return [] }
        stopEngine()

        lock.lock()
        var all = segments
        if !samples.isEmpty {
            all.append((samples: samples, sampleRate: sampleRate))
        }
        // Release the recording buffer when idle so a long dictation does not pin multi-MB heap memory.
        segments.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: false)
        currentLevel = 0
        lock.unlock()
        return all
    }

    /// Resamples raw segments to 16 kHz mono. Safe to call off the main thread.
    static func resample(_ rawSegments: [(samples: [Float], sampleRate: Double)]) -> [Float] {
        guard !rawSegments.isEmpty else { return [] }
        var out: [Float] = []
        let converter = AudioConverter()
        for segment in rawSegments where !segment.samples.isEmpty {
            if segment.sampleRate == Recorder.targetSampleRate {
                out.append(contentsOf: segment.samples)
            } else {
                do {
                    out.append(contentsOf: try converter.resample(segment.samples, from: segment.sampleRate))
                } catch {
                    Log.info("recorder: resample failed: \(error.localizedDescription)")
                }
            }
        }
        return out
    }

    /// Stops capturing and returns what was recorded, resampled to 16 kHz mono.
    func stop() -> [Float] {
        Self.resample(stopRaw())
    }

    private func stopEngine() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    private func observeConfigChanges(for engine: AVAudioEngine) {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.recoverFromDeviceChange()
        }
    }

    private func recoverFromDeviceChange() {
        guard engine != nil else { return }
        stopEngine()
        lock.lock()
        if !samples.isEmpty {
            segments.append((samples: samples, sampleRate: sampleRate))
            samples.removeAll(keepingCapacity: false)
        }
        lock.unlock()
        do {
            let next = try makeEngine()
            lock.lock()
            sampleRate = next.inputNode.outputFormat(forBus: 0).sampleRate
            lock.unlock()
            try next.start()
            self.engine = next
            observeConfigChanges(for: next)
            Log.info("recorder: recovered capture after audio device change (\(Int(sampleRate)) Hz)")
        } catch {
            Log.info("recorder: could not restart after audio device change: \(error.localizedDescription)")
        }
    }

    private func makeEngine() throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.append(buffer)
        }
        engine.prepare()
        return engine
    }

    private func begin(_ engine: AVAudioEngine) throws {
        lock.lock()
        segments.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: true)
        sampleRate = engine.inputNode.outputFormat(forBus: 0).sampleRate
        currentLevel = 0
        heardSpeech = false
        lastSpeechUptime = 0
        noiseFloorRMS = .infinity
        peakRMS = 0
        observedFrames = 0
        lock.unlock()
        try engine.start()
    }

    private func discardPrepared() {
        prepared?.inputNode.removeTap(onBus: 0)
        prepared = nil
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0 else { return }

        var mono = [Float](repeating: 0, count: frames)
        for channel in 0..<channelCount {
            let data = channels[channel]
            for i in 0..<frames { mono[i] += data[i] }
        }
        var sumOfSquares: Float = 0
        let scale = 1 / Float(channelCount)
        for i in 0..<frames {
            mono[i] *= scale
            sumOfSquares += mono[i] * mono[i]
        }
        let rms = (sumOfSquares / Float(frames)).squareRoot()
        let rate = buffer.format.sampleRate

        lock.lock()
        samples.append(contentsOf: mono)
        // Speech sits around 0.02–0.2 RMS; map that onto a usable 0...1 meter.
        currentLevel = min(1, rms * 8)
        observedFrames += 1
        if observedFrames <= 5 {
            noiseFloorRMS = min(noiseFloorRMS, rms)
        } else if rms < noiseFloorRMS * 2.0 {
            noiseFloorRMS = noiseFloorRMS * 0.9 + rms * 0.1
        }
        if rms > peakRMS { peakRMS = rms }
        let threshold = Self.speechThreshold(noiseFloor: noiseFloorRMS, peakRMS: peakRMS)
        if rms >= threshold {
            heardSpeech = true
            lastSpeechUptime = ProcessInfo.processInfo.systemUptime
        }
        let handler = chunkHandler
        lock.unlock()

        handler?(mono, rate)
    }
}

/// Stateful per-take resampler to 16 kHz mono float32 using a single persistent `AVAudioConverter`.
/// Keeps the polyphase filter state and fractional sample phase continuous across tap buffers,
/// flushing the filter tail only when `flush()` is called (or if the input sample rate changes).
final class StreamingResampler {
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var inputRate: Double = 0
    private let outputFormat: AVAudioFormat

    init(targetSampleRate: Double = Recorder.targetSampleRate) {
        self.outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false)!
    }

    func process(_ samples: [Float], sampleRate: Double) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        if sampleRate == outputFormat.sampleRate {
            if converter != nil {
                var out = flush()
                out.append(contentsOf: samples)
                return out
            }
            return samples
        }

        var output: [Float] = []
        if converter == nil || inputRate != sampleRate {
            if converter != nil {
                output.append(contentsOf: flush())
            }
            guard let inFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                let conv = AVAudioConverter(from: inFmt, to: outputFormat)
            else { return output }
            converter = conv
            inputFormat = inFmt
            inputRate = sampleRate
        }

        guard let converter, let inputFormat,
            let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return output }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                inBuf.floatChannelData![0].update(from: base, count: samples.count)
            }
        }

        let ratio = outputFormat.sampleRate / sampleRate
        let outCap = AVAudioFrameCount(max(256, Int(ceil(Double(samples.count) * ratio)) + 64))
        var consumed = false

        while true {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCap) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                if !consumed {
                    consumed = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                outStatus.pointee = .noDataNow
                return nil
            }
            let produced = Int(outBuf.frameLength)
            if produced > 0, let channel = outBuf.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            if status != .haveData || produced == 0 { break }
        }
        return output
    }

    func flush() -> [Float] {
        guard let converter else { return [] }
        defer {
            self.converter = nil
            self.inputFormat = nil
            self.inputRate = 0
        }
        var output: [Float] = []
        let outCap: AVAudioFrameCount = 512
        while true {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCap) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            let produced = Int(outBuf.frameLength)
            if produced > 0, let channel = outBuf.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            if status == .endOfStream || status == .error || produced == 0 { break }
        }
        return output
    }

    func reset() {
        converter = nil
        inputFormat = nil
        inputRate = 0
    }
}
