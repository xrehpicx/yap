import CoreML
import FluidAudio
import Foundation

/// Part of a command's approval seal. "Only me" pins the enrolled profile as
/// well as its role, so changing who is marked as me cannot redirect a command.
struct MakimaSpeaker: Codable, Hashable, Sendable {
    typealias Profile = SpeakerVoiceprintStore.Entry
    let id: String
    let isSelf: Bool

    init(ownerID: String) {
        id = ownerID
        isSelf = true
    }

    init(_ profile: Profile) {
        id = profile.id
        isSelf = profile.isSelfProfile
    }

    static func available(in profiles: [Profile]) -> [Profile] {
        let groups = Dictionary(grouping: profiles, by: \.id)
        let selfCount = profiles.filter(\.isSelfProfile).count
        return profiles.filter { profile in
            (!profile.isSelfProfile || selfCount == 1) &&
            !profile.id.isEmpty && groups[profile.id]?.count == 1 && profile.hasVoiceprint &&
            profile.centroid.count == SpeakerVoiceprintStore.weSpeakerDimension &&
            profile.centroid.allSatisfy(\.isFinite) && !SpeakerVoiceprintStore.normalize(profile.centroid).isEmpty &&
            profile.samples.allSatisfy {
                $0.resolvedModelVersion == SpeakerVoiceprintStore.currentModelVersion &&
                $0.embedding.count == SpeakerVoiceprintStore.weSpeakerDimension && $0.embedding.allSatisfy(\.isFinite)
            }
        }
    }

    func resolve(in profiles: [Profile]) -> Profile? {
        let matching = profiles.filter { $0.id == id }
        guard matching.count == 1, let profile = matching.first, profile.isSelfProfile == isSelf,
              !isSelf || profiles.filter(\.isSelfProfile).count == 1 else { return nil }
        return profile
    }

    /// This is deliberately separate from dictation attribution, where an
    /// inconclusive match is allowed to default to the owner.
    private func comparison(_ embedding: [Float], against profiles: [Profile]) -> (score: Float, margin: Float)? {
        guard embedding.count == SpeakerVoiceprintStore.weSpeakerDimension,
              embedding.allSatisfy(\.isFinite), let selected = resolve(in: profiles) else { return nil }
        let unit = SpeakerVoiceprintStore.normalize(embedding)
        guard !unit.isEmpty else { return nil }
        func score(_ profile: Profile) -> Float {
            let center = SpeakerVoiceprintStore.cosine(unit, SpeakerVoiceprintStore.normalize(profile.centroid))
            let best = profile.samples.reduce(center) { value, sample in
                max(value, SpeakerVoiceprintStore.cosine(unit, SpeakerVoiceprintStore.normalize(sample.embedding)))
            }
            // One stray meeting sample cannot override the profile as a whole.
            return min(best, center + 0.08)
        }
        let own = score(selected)
        let next = profiles.filter { $0.id != id }.map(score).max() ?? -1
        return (own, own - next)
    }

    func matches(_ embedding: [Float], against profiles: [Profile], seconds: Double) -> Bool {
        guard seconds >= 0.32, seconds.isFinite, let match = comparison(embedding, against: profiles) else { return false }
        let threshold = seconds < 1.5 ? SpeakerMatchSensitivity.strict : .balanced
        return match.score >= threshold.confidentCosine && match.margin >= 0.10
    }

    /// Only for an exact, isolated, one-word app launcher. On short vowels
    /// the meeting cutoff rejects even clear winners. Require agreement on
    /// the entire take and the word with its surrounding consonants. Keep
    /// the normal cutoff without several samples and a competing profile.
    func matchesLauncher(whole: [Float], word: [Float], against profiles: [Profile]) -> Bool {
        guard let selected = resolve(in: profiles),
              let a = comparison(whole, against: profiles),
              let b = comparison(word, against: profiles) else { return false }
        guard Set(selected.samples.map(\.embedding)).count >= 3, profiles.count > 1 else {
            return min(a.score, b.score) >= SpeakerMatchSensitivity.strict.confidentCosine &&
                min(a.margin, b.margin) >= 0.10
        }
        return min(a.score, b.score) >= 0.40 && (a.score + b.score) / 2 >= 0.43 &&
            a.margin >= 0.08 && b.margin >= 0.12
    }
}

/// A short-lived receipt for this take only. Recheck the Voice ID file on the
/// hook queue, including after a slow screen scan. No voice vectors in permits.
struct MakimaVoiceProof: Sendable {
    let speaker: MakimaSpeaker
    let revision: Date

    static func currentRevision(root: URL = MeetingStore.rootDirectory) -> Date? {
        try? SpeakerVoiceprintStore.fileURL(root: root).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func allows(_ expected: MakimaSpeaker?, root: URL = MeetingStore.rootDirectory) -> Bool {
        expected == speaker && Self.currentRevision(root: root) == revision
    }
}

enum MakimaSpeakerResult: Sendable {
    case verified(MakimaVoiceProof)
    case tooShort, unavailable, mismatch
}

/// Only runs after a complete text match. No independent microphone, speaker
/// history, model downloads or changes to the user's enrolled profiles.
actor MakimaSpeakerVerifier {
    static let shared = MakimaSpeakerVerifier()
    private var manager: OfflineDiarizerManager?
    private var eviction: Task<Void, Never>?

    private func unload() { manager = nil }

    private func readyManager() throws -> OfflineDiarizerManager {
        if let manager { return manager }
        // prepareModels() may purge and download on failure. Load only the
        // installed bundles. embedSpans uses FBank and Embedding, never PLDA.
        let root = OfflineDiarizerModels.defaultModelsDirectory().appendingPathComponent("speaker-diarization")
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        func load(_ file: String) throws -> MLModel {
            try MLModel(contentsOf: root.appendingPathComponent(file), configuration: config)
        }
        typealias Names = ModelNames.OfflineDiarizer
        let models = try OfflineDiarizerModels(
            segmentationModel: load(Names.segmentationFile), fbankModel: load(Names.fbankFile),
            embeddingModel: load(Names.embeddingFile), pldaRhoModel: load(Names.pldaRhoFile),
            pldaPsi: [], compilationDuration: 0)
        let created = OfflineDiarizerManager()
        created.initialize(models: models)
        manager = created
        return created
    }

    /// Count real speech energy, not the pre-roll or the two quiet endpoint blocks.
    static func voiceSpan(_ pcm: [Float], minimumFrames: Int = 16) -> (samples: Range<Int>, seconds: Double)? {
        let frame = 320
        guard (frame...240_000).contains(pcm.count), pcm.allSatisfy(\.isFinite) else { return nil }
        var first: Int?, end = 0, voiced = 0
        for start in stride(from: 0, through: pcm.count - frame, by: frame) {
            let energy = pcm[start..<(start + frame)].reduce(Float(0)) { $0 + $1 * $1 }
            if energy >= 0.006 * 0.006 * Float(frame) {
                if first == nil { first = start }
                end = start + frame
                voiced += frame
            }
        }
        guard let first, voiced >= minimumFrames * frame else { return nil }
        return (first..<end, Double(voiced) / 16000)
    }

    func embeddings(_ pcm: [Float], spans: [Range<Int>]) async throws -> [[Float]] {
        try Task.checkCancellation()
        // Avoid the known BNNS crash on the macOS 14 CPU path.
        guard #available(macOS 15, *) else { return [] }
        let model = try readyManager()
        eviction?.cancel()
        eviction = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            await self?.unload()
        }
        let times = spans.map { Double($0.lowerBound) / 16000 ..< Double($0.upperBound) / 16000 }
        let result = try await model.embedSpans(audioSource: ArrayAudioSampleSource(samples: pcm), spans: times)
        guard result.count == spans.count else { return [] }
        return result
    }

    /// A single positive DSP block is only 256 ms. Quiet-classified blocks
    /// often contain the onset or release. Count actual 20 ms frames across
    /// the take and insist that the word overlaps the detected speech.
    static func launcherWindow(_ pcm: [Float], speech: Range<Int>) -> Range<Int>? {
        guard pcm.count <= 6 * TwoStageSpeechGate.chunkSamples, !speech.isEmpty,
              speech.lowerBound >= 0, speech.upperBound <= pcm.count,
              let voice = voiceSpan(pcm, minimumFrames: 10),
              voice.samples.count <= 11_200, voice.samples.clamped(to: speech).count >= 1600 else { return nil }
        return max(0, voice.samples.lowerBound - 2400)..<min(pcm.count, voice.samples.upperBound + 2400)
    }

    func verifyLauncher(_ speaker: MakimaSpeaker, pcm: [Float], speech: Range<Int>,
                        onset: TimeInterval? = nil, root: URL = MeetingStore.rootDirectory) async -> MakimaSpeakerResult {
        guard !speech.isEmpty, speech.lowerBound >= 0, speech.upperBound <= pcm.count else { return .tooShort }
        guard let word = Self.launcherWindow(pcm, speech: speech)
                ?? MakimaForeground.dominantWord(pcm, speech: speech, onset: onset) else {
            return await verify(speaker, pcm: Array(pcm[speech]), root: root)
        }
        guard let revision = MakimaVoiceProof.currentRevision(root: root) else { return .unavailable }
        let profiles = MakimaSpeaker.available(in: SpeakerVoiceprintStore.load(root: root))
        guard speaker.resolve(in: profiles) != nil,
              let vectors = try? await embeddings(pcm, spans: [pcm.indices, word]), vectors.count == 2,
              !Task.isCancelled, revision == MakimaVoiceProof.currentRevision(root: root) else { return .unavailable }
        guard speaker.matchesLauncher(whole: vectors[0], word: vectors[1], against: profiles) else { return .mismatch }
        return .verified(MakimaVoiceProof(speaker: speaker, revision: revision))
    }

    func verify(_ speaker: MakimaSpeaker, pcm: [Float], root: URL = MeetingStore.rootDirectory) async -> MakimaSpeakerResult {
        guard let span = Self.voiceSpan(pcm)?.samples else { return .tooShort }
        // Require independent evidence throughout a long utterance. Don't
        // borrow voiced duration from a different part of the recording.
        let count = (span.count + 38_399) / 38_400 // at most 2.4 seconds each
        var spans = [Range<Int>]()
        var durations = [Double]()
        for i in 0..<count {
            let start = span.lowerBound + i * span.count / count
            let end = span.lowerBound + (i + 1) * span.count / count
            guard let part = Self.voiceSpan(Array(pcm[start..<end])) else { return .tooShort }
            spans.append((start + part.samples.lowerBound)..<(start + part.samples.upperBound))
            durations.append(part.seconds)
        }
        guard let revision = MakimaVoiceProof.currentRevision(root: root) else { return .unavailable }
        let profiles = MakimaSpeaker.available(in: SpeakerVoiceprintStore.load(root: root))
        guard speaker.resolve(in: profiles) != nil,
              let vectors = try? await embeddings(pcm, spans: spans), vectors.count == count,
              !Task.isCancelled, revision == MakimaVoiceProof.currentRevision(root: root) else { return .unavailable }
        guard zip(vectors, durations).allSatisfy({ speaker.matches($0, against: profiles, seconds: $1) })
        else { return .mismatch }
        return .verified(MakimaVoiceProof(speaker: speaker, revision: revision))
    }
}
