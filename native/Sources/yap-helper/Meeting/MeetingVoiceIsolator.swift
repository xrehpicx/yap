import Accelerate
import CoreML
import FluidAudio
import Foundation

// MARK: - Local Core ML Neural Voice Isolator (LocalVQE / DeepVQE, Apache-2.0)

/// On-device neural voice isolation backed by `FluidAudio.LocalVqeManager` (Core ML port of
/// Apache-2.0 LocalVQE v1.3). Strips background music, room hum, echo, and reverberation from a
/// meeting recording and caches a sample-aligned `voices.m4a` stem in the meeting directory so
/// playback can instantly toggle between Original and Voices Only without re-running inference.
actor MeetingVoiceIsolator {
    static let shared = MeetingVoiceIsolator()

    static let voicesFilename = "voices.m4a"
    private var cachedManager: LocalVqeManager?
    private var evictTask: Task<Void, Never>?
    private static let idleEvictSeconds: UInt64 = 90

    func evictNow() {
        evictTask?.cancel()
        evictTask = nil
        if cachedManager != nil {
            cachedManager = nil
            Log.info("voice-isolator: evicted idle LocalVQE model")
        }
    }

    private func touchIdleEviction() {
        evictTask?.cancel()
        evictTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleEvictSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.evictNow()
        }
    }

    static func voicesAudioURL(in sessionDir: URL) -> URL {
        sessionDir.appendingPathComponent(voicesFilename)
    }

    static func hasIsolatedVoices(in sessionDir: URL) -> Bool {
        let url = voicesAudioURL(in: sessionDir)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber
        else { return false }
        return sz.int64Value > 1024
    }

    /// Generates (or returns cached) `voices.m4a` in `sessionDir`, reporting `(fraction 0...1, status)`.
    func isolateVoices(
        in sessionDir: URL,
        forceRebuild: Bool = false,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> URL {
        let dest = Self.voicesAudioURL(in: sessionDir)
        if !forceRebuild && Self.hasIsolatedVoices(in: sessionDir) {
            progress?(1.0, "Voices isolated")
            return dest
        }

        progress?(0.02, "Loading on-device voice isolator (LocalVQE)…")
        let manager = try await loadManager { dlFrac in
            progress?(0.02 + dlFrac * 0.18, "Downloading voice isolator model…")
        }
        defer { touchIdleEviction() }

        progress?(0.22, "Loading meeting audio…")
        let doc = MeetingStore.loadTranscript(in: sessionDir)
        let micSamples = MeetingStorageTier.loadChannelSamples(channel: .mic, in: sessionDir)
        let sysSamples = MeetingStorageTier.loadChannelSamples(channel: .system, in: sessionDir)

        let isolated: [Float]
        if doc?.captureMode == .dualChannel, !micSamples.isEmpty, !sysSamples.isEmpty {
            // Dual-channel: use system audio as acoustic echo reference when enhancing mic,
            // and run noise/music suppression on system audio independently, then mix cleanly.
            let n = max(micSamples.count, sysSamples.count)
            let micPadded = pad(micSamples, to: n)
            let sysPadded = pad(sysSamples, to: n)
            let cleanMic = try await enhanceStreaming(
                manager: manager,
                mic: micPadded,
                reference: sysPadded,
                progressRange: 0.25...0.60,
                label: "Isolating your voice…",
                progress: progress
            )
            let cleanSys = try await enhanceStreaming(
                manager: manager,
                mic: sysPadded,
                reference: nil,
                progressRange: 0.60...0.92,
                label: "Isolating remote voices…",
                progress: progress
            )
            isolated = mixSoftClip(cleanMic, cleanSys)
        } else {
            let source: [Float]
            if !micSamples.isEmpty {
                source = micSamples
            } else if !sysSamples.isEmpty {
                source = sysSamples
            } else if let playbackURL = MeetingStore.ensurePlaybackAudio(in: sessionDir) {
                source = try AudioConverter().resampleAudioFile(playbackURL)
            } else {
                throw LocalVqeError.modelProcessingFailed("No audio available for this meeting.")
            }
            isolated = try await enhanceStreaming(
                manager: manager,
                mic: source,
                reference: nil,
                progressRange: 0.25...0.92,
                label: "Isolating voices…",
                progress: progress
            )
        }

        progress?(0.94, "Saving isolated voices track…")
        let tmp = sessionDir.appendingPathComponent(".voices-tmp-\(UUID().uuidString.prefix(8)).m4a")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard MeetingStorageTier.writeCompactAAC(samples16k: isolated, to: tmp) else {
            throw LocalVqeError.modelProcessingFailed("Failed to encode voices.m4a")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        progress?(1.0, "Voices isolated")
        return dest
    }

    static let modelConfig = LocalVqeConfig(variant: .v13, chunk: .batch256ms, computeUnits: .cpuAndGPU)
    static var modelFileName: String {
        ModelNames.LocalVQE.modelFile(variant: modelConfig.variant, chunk: modelConfig.chunk)
    }

    /// True when the LocalVQE bundle is already on disk (never downloads).
    static var isModelCached: Bool { MeetingEnhancementModel.localVqe.isCached }

    /// Downloads (if needed) and loads LocalVQE, e.g. from the Settings toggle.
    func prepareModel(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        _ = try await loadManager(onDownloadProgress: progress)
        touchIdleEviction()
    }

    /// Enhances 16 kHz mono `samples` (noise, reverb, and — with a far-end `reference` — echo
    /// removal) and returns a sample-aligned signal of the same length. Throws when the model is
    /// not on disk and `allowDownload` is false, and with `stopsWhenCancelled` a `CancellationError`
    /// within one block of the task being cancelled.
    func enhanceSamples(
        _ samples: [Float],
        reference: [Float]? = nil,
        allowDownload: Bool = false,
        stopsWhenCancelled: Bool = false,
        progress: (@Sendable (Double, String) -> Void)? = nil,
        label: String = "Cleaning room audio…"
    ) async throws -> [Float] {
        guard !samples.isEmpty else { return samples }
        guard allowDownload || Self.isModelCached || cachedManager != nil else {
            throw LocalVqeError.modelLoadingFailed("LocalVQE model is not downloaded")
        }
        let manager = try await loadManager(onDownloadProgress: nil)
        defer { touchIdleEviction() }
        let ref = reference.map { pad($0, to: samples.count) }
        let out = try await enhanceStreaming(
            manager: manager, mic: samples, reference: ref, progressRange: 0...1, label: label,
            stopsWhenCancelled: stopsWhenCancelled, progress: progress)
        return pad(out, to: samples.count)
    }

    private func loadManager(
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> LocalVqeManager {
        evictTask?.cancel()
        evictTask = nil
        if let cached = cachedManager { return cached }
        let config = Self.modelConfig
        let manager = try await LocalVqeManager(config: config) { prog in
            onDownloadProgress?(min(1.0, max(0.0, prog.fractionCompleted)))
        }
        cachedManager = manager
        return manager
    }

    /// Streams audio through `LocalVqeStream` in 16-second blocks to bound memory on multi-hour recordings.
    private func enhanceStreaming(
        manager: LocalVqeManager,
        mic: [Float],
        reference: [Float]?,
        progressRange: ClosedRange<Double>,
        label: String,
        stopsWhenCancelled: Bool = false,
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> [Float] {
        guard !mic.isEmpty else { return [] }
        let stream = try await manager.makeStream()
        let blockSamples = LocalVqeChunk.batch256ms.samplesPerCall * 64 // 64 * 4096 = 262,144 (~16.4 s)
        let zeroRef = [Float](repeating: 0, count: blockSamples)

        var output: [Float] = []
        output.reserveCapacity(mic.count)
        var offset = 0
        let total = mic.count

        while offset < total {
            if stopsWhenCancelled { try Task.checkCancellation() }
            let end = min(total, offset + blockSamples)
            let count = end - offset
            let micBlock = Array(mic[offset..<end])
            let refBlock: [Float]
            if let reference {
                refBlock = Array(reference[offset..<end])
            } else if count == blockSamples {
                refBlock = zeroRef
            } else {
                refBlock = [Float](repeating: 0, count: count)
            }
            let enhanced = try await stream.enhance(mic: micBlock, reference: refBlock)
            output.append(contentsOf: enhanced)
            offset = end

            let frac = Double(offset) / Double(max(1, total))
            let mapped = progressRange.lowerBound + frac * (progressRange.upperBound - progressRange.lowerBound)
            progress?(mapped, "\(label) \(Int((frac * 100).rounded()))%")
        }
        let tail = try await stream.flush()
        output.append(contentsOf: tail)
        if output.count > mic.count {
            output.removeSubrange(mic.count..<output.count)
        }
        return output
    }

    private func pad(_ samples: [Float], to count: Int) -> [Float] {
        guard samples.count < count else { return Array(samples.prefix(count)) }
        var out = samples
        out.append(contentsOf: [Float](repeating: 0, count: count - samples.count))
        return out
    }

    private func mixSoftClip(_ a: [Float], _ b: [Float]) -> [Float] {
        let n = min(a.count, b.count)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let s = a[i] + b[i]
            out[i] = max(-0.98, min(0.98, s))
        }
        return out
    }
}

// MARK: - Pure Per-Speaker Mute / Solo & Background-Sound Gating Plan

/// Fast `O(log N)` playback mixer plan driven by diarized speaker segments and user Mute/Solo
/// toggles. Supports:
/// - **Per-speaker mute (`mutedSpeakerIds`)** and **solo (`soloSpeakerId`)**
/// - **Mute non-speech sounds (`muteBackgroundSounds`)** — smoothly gates intervals where no
///   unmuted speaker is talking (silencing music/room noise between turns)
/// - **Smooth cosine gain ramps** (no clicks/pops) and **`nextAudibleTime(after:)`** for optional
///   "skip muted sections" playback.
struct MeetingAudioMixerPlan: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
    }

    let isPassThrough: Bool
    let audibleSpans: [Span]
    let fadeSeconds: Double
    let mutedGain: Float

    static let passThrough = MeetingAudioMixerPlan(
        isPassThrough: true,
        audibleSpans: [],
        fadeSeconds: 0.03,
        mutedGain: 0.0
    )

    /// Builds a playback gating plan from meeting segments and active mixer controls.
    /// - When no speakers are muted, no speaker is soloed, and `muteBackgroundSounds == false`,
    ///   returns `.passThrough` (zero gain modulation).
    static func build(
        segments: [MeetingSegment],
        mutedSpeakerIds: Set<String>,
        soloSpeakerId: String? = nil,
        muteBackgroundSounds: Bool = false,
        padSeconds: Double = 0.08,
        mergeGapSeconds: Double = 0.20,
        fadeSeconds: Double = 0.03,
        mutedGain: Float = 0.0
    ) -> MeetingAudioMixerPlan {
        let hasSpeakerFilter = soloSpeakerId != nil || !mutedSpeakerIds.isEmpty
        guard hasSpeakerFilter || muteBackgroundSounds else {
            return .passThrough
        }

        // Collect all intervals belonging to audible (non-muted, matching solo) speakers.
        var rawAudible: [Span] = []
        rawAudible.reserveCapacity(segments.count)
        for seg in segments {
            let isAudible: Bool
            if let solo = soloSpeakerId {
                isAudible = (seg.speakerId == solo) && !mutedSpeakerIds.contains(seg.speakerId)
            } else {
                isAudible = !mutedSpeakerIds.contains(seg.speakerId)
            }
            guard isAudible else { continue }
            let s = max(0, seg.start - padSeconds)
            let e = max(s, seg.end + padSeconds)
            rawAudible.append(Span(start: s, end: e))
        }

        // If the user ONLY muted specific speakers (and did NOT enable muteBackgroundSounds),
        // we keep room ambience / unattributed pauses audible and ONLY duck exclusive spans of
        // muted speakers! That feels natural and never chops quiet breath pauses between unmuted turns.
        if !muteBackgroundSounds && soloSpeakerId == nil && !mutedSpeakerIds.isEmpty {
            let mutedOnly = buildExclusiveMutedSpans(
                segments: segments,
                mutedSpeakerIds: mutedSpeakerIds,
                audibleSpans: mergeSpans(rawAudible, mergeGap: 0.04),
                padSeconds: 0.03
            )
            // Invert mutedOnly into audible complement spans over [0, infinity).
            let complement = invertSpans(mutedOnly, maxTime: 1e9)
            return MeetingAudioMixerPlan(
                isPassThrough: mutedOnly.isEmpty,
                audibleSpans: complement,
                fadeSeconds: fadeSeconds,
                mutedGain: mutedGain
            )
        }

        // Solo mode OR muteBackgroundSounds mode: ONLY audible speaker spans pass through.
        let merged = mergeSpans(rawAudible, mergeGap: mergeGapSeconds)
        return MeetingAudioMixerPlan(
            isPassThrough: false,
            audibleSpans: merged,
            fadeSeconds: fadeSeconds,
            mutedGain: mutedGain
        )
    }

    /// Returns smooth cosine-ramped playback gain in `[mutedGain, 1.0]` at `time` in `O(log N)`.
    func gain(at time: Double) -> Float {
        if isPassThrough { return 1.0 }
        guard !audibleSpans.isEmpty else { return mutedGain }

        // Binary search for the rightmost span with start <= time.
        var lo = 0
        var hi = audibleSpans.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if audibleSpans[mid].start <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let idx = lo - 1
        if idx >= 0 {
            let span = audibleSpans[idx]
            if time >= span.start && time <= span.end {
                let f = max(0.001, fadeSeconds)
                let distIn = time - span.start
                let distOut = span.end - time
                let edge = min(distIn, distOut)
                if edge >= f { return 1.0 }
                // Smooth raised-cosine fade in/out.
                let t = max(0.0, min(1.0, edge / f))
                let ramp = Float(0.5 - 0.5 * cos(.pi * t))
                return mutedGain + (1.0 - mutedGain) * ramp
            }
        }
        return mutedGain
    }

    /// Returns the next audible start timestamp strictly after `time` (if currently inside a muted
    /// region), or `nil` if `time` is already audible or no audible turns remain.
    func nextAudibleTime(after time: Double) -> Double? {
        if isPassThrough { return nil }
        guard !audibleSpans.isEmpty else { return nil }
        var lo = 0
        var hi = audibleSpans.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if audibleSpans[mid].end <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < audibleSpans.count else { return nil }
        let span = audibleSpans[lo]
        if time >= span.start && time <= span.end { return nil }
        return span.start
    }

    // MARK: - Span Algebra Helpers

    private static func mergeSpans(_ spans: [Span], mergeGap: Double) -> [Span] {
        guard !spans.isEmpty else { return [] }
        let sorted = spans.sorted { $0.start < $1.start }
        var out: [Span] = [sorted[0]]
        for s in sorted.dropFirst() {
            let last = out[out.count - 1]
            if s.start <= last.end + mergeGap {
                out[out.count - 1] = Span(start: last.start, end: max(last.end, s.end))
            } else {
                out.append(s)
            }
        }
        return out
    }

    private static func buildExclusiveMutedSpans(
        segments: [MeetingSegment],
        mutedSpeakerIds: Set<String>,
        audibleSpans: [Span],
        padSeconds: Double
    ) -> [Span] {
        let mutedRaw = segments
            .filter { mutedSpeakerIds.contains($0.speakerId) }
            .map { Span(start: max(0, $0.start - padSeconds), end: max($0.start, $0.end + padSeconds)) }
        let mutedMerged = mergeSpans(mutedRaw, mergeGap: 0.08)
        guard !audibleSpans.isEmpty else { return mutedMerged }

        // Subtract any interval where an unmuted speaker is speaking simultaneously so double-talk
        // preserves the unmuted speaker's voice.
        var result: [Span] = []
        for m in mutedMerged {
            var curStart = m.start
            for a in audibleSpans {
                if a.end <= curStart { continue }
                if a.start >= m.end { break }
                if a.start > curStart {
                    result.append(Span(start: curStart, end: min(m.end, a.start)))
                }
                curStart = max(curStart, a.end)
                if curStart >= m.end { break }
            }
            if curStart < m.end {
                result.append(Span(start: curStart, end: m.end))
            }
        }
        return result
    }

    private static func invertSpans(_ excluded: [Span], maxTime: Double) -> [Span] {
        guard !excluded.isEmpty else { return [Span(start: 0, end: maxTime)] }
        var out: [Span] = []
        var cursor = 0.0
        for ex in excluded {
            if ex.start > cursor {
                out.append(Span(start: cursor, end: ex.start))
            }
            cursor = max(cursor, ex.end)
        }
        if cursor < maxTime {
            out.append(Span(start: cursor, end: maxTime))
        }
        return out
    }
}
