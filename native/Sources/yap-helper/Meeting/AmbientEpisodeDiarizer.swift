import Foundation

/// Who spoke when over a whole Ambient episode, heard once more as it closes.
///
/// Slices are diarized apart, and the stitcher joins their speakers by voice. Somebody it heard
/// badly in one slice can stay two people. With the episode's audio in one piece the diarizer
/// keeps a single speaker memory over twenty minutes at a time, so the two halves land on the same
/// voice. The result is only ever used to join speakers, never to split one or to move a turn.
struct AmbientEpisodeDiarization: Codable, Equatable, Sendable {
    /// Which recording a voice was heard in. The Mac's own playback is not somebody in the room.
    enum Channel: String, Codable, Sendable { case room, system }

    struct Cluster: Codable, Equatable, Sendable {
        var id: String
        var channel: Channel
        /// `[start, end]` on the episode clock.
        var spans: [[Double]]
        var embedding: [Float]?
    }

    var clusters: [Cluster] = []
    var windows: Int = 0
    var processingSeconds: Double = 0
}

enum AmbientEpisodeDiarizer {
    /// Heard in one go. The rolling diarizer splits this again, five minutes at a time, when there
    /// are many speakers. Longer windows would hold more of the episode in memory than a slice does.
    static let windowSeconds = 1_200.0
    static let overlapSeconds = 30.0
    /// A shorter episode is one slice, or close to it: there is nothing to put together.
    static let minEpisodeSeconds = 45.0

    static let chainSeconds = 1.5
    static let chainCosine: Float = 0.55
    static let clusterCosine: Float = 0.60

    typealias Diarize = @Sendable (_ audio: [Float]) async throws -> MeetingDiarizationOutput

    /// One window's voices, on the episode clock.
    struct WindowVoices: Sendable {
        var index: Int
        var start: Double
        var end: Double
        var voices: [(id: String, spans: [[Double]], embedding: [Float]?)]
    }

    static func planWindows(totalSeconds: Double) -> [(start: Double, end: Double)] {
        guard totalSeconds > 0 else { return [] }
        var out: [(start: Double, end: Double)] = []
        var start = 0.0
        while true {
            // A short rest is taken along rather than heard on its own.
            let end = totalSeconds - start <= windowSeconds * 1.25 ? totalSeconds : start + windowSeconds
            out.append((start, end))
            if end >= totalSeconds { return out }
            start = end - overlapSeconds
        }
    }

    /// Hears the spool of a closed episode: `mic/`, and `sys/` when the Mac was playing something.
    static func run(
        sessionDir: URL, options: MeetingFinalizer.Options, diarize: Diarize? = nil
    ) async throws -> AmbientEpisodeDiarization {
        let diarize: Diarize = diarize ?? { audio in
            try await MeetingDiarizerRunner.run(
                engine: options.diarizerEngine, audio: audio, computeUnits: options.computeUnits)
        }
        var out = AmbientEpisodeDiarization()
        let started = Date()
        for (channel, folder) in [(AmbientEpisodeDiarization.Channel.room, "mic"), (.system, "sys")] {
            guard let track = try MeetingAudioTrack(
                wavFilesIn: sessionDir.appendingPathComponent(folder, isDirectory: true))
            else { continue }
            var heard: [WindowVoices] = []
            for (index, window) in planWindows(totalSeconds: track.durationSeconds).enumerated() {
                await AmbientFinalizeWorker.yieldCheckpoint()
                let rate = Double(MeetingAudioTrack.sampleRate)
                let range = SafeSampleIndex.at(window.start, sampleRate: rate, limit: track.count)
                    ..< SafeSampleIndex.at(window.end, sampleRate: rate, limit: track.count)
                guard !range.isEmpty else { continue }
                let audio = MeetingBleedGate.normalizeQuietMicIfNeeded(try track.read(range)).0
                guard MeetingASRRunner.hasSpeechEnergy(audio) else { continue }
                heard.append(voices(of: try await diarize(audio), index: index, start: window.start, end: window.end))
            }
            out.windows += heard.count
            out.clusters += cluster(heard, channel: channel)
        }
        out.processingSeconds = Date().timeIntervalSince(started)
        return out
    }

    static func voices(
        of output: MeetingDiarizationOutput, index: Int, start: Double, end: Double
    ) -> WindowVoices {
        let spans = Dictionary(grouping: output.segments, by: \.speakerId).mapValues { segments in
            segments.sorted { $0.start < $1.start }.map { [start + $0.start, start + $0.end] }
        }
        return WindowVoices(index: index, start: start, end: end, voices: spans.keys.sorted().map {
            (id: $0, spans: spans[$0]!, embedding: SpeakerVoiceprintStore.unit(output.speakerEmbeddings[$0]))
        })
    }

    static func overlapSeconds(_ a: [[Double]], _ b: [[Double]]) -> Double {
        var i = 0, j = 0, total = 0.0
        while i < a.count, j < b.count {
            total += max(0, min(a[i][1], b[j][1]) - max(a[i][0], b[j][0]))
            if a[i][1] < b[j][1] { i += 1 } else { j += 1 }
        }
        return total
    }

    /// Puts the voices of all windows together. Two windows share `overlapSeconds` of audio: voices
    /// that talk there at the same moments are one. The rest are joined by how alike they sound,
    /// closest first. Two voices of one window were told apart by the diarizer and never join.
    static func cluster(_ windows: [WindowVoices], channel: AmbientEpisodeDiarization.Channel) -> [AmbientEpisodeDiarization.Cluster] {
        struct Group {
            var windows: Set<Int>
            var spans: [[Double]]
            var voices: [(unit: [Float], seconds: Double)]
        }
        func seconds(_ spans: [[Double]]) -> Double { spans.reduce(0) { $0 + max(0, $1[1] - $1[0]) } }
        func alike(_ a: Group, _ b: Group) -> Float? {
            var sum: Float = 0, pairs: Float = 0
            for x in a.voices {
                for y in b.voices where x.unit.count == y.unit.count {
                    sum += SpeakerVoiceprintStore.cosine(x.unit, y.unit)
                    pairs += 1
                }
            }
            return pairs > 0 ? sum / pairs : nil
        }
        func join(_ a: Group, _ b: Group) -> Group {
            Group(windows: a.windows.union(b.windows), spans: a.spans + b.spans, voices: a.voices + b.voices)
        }

        var groups: [Group] = []
        var previous: [Int] = [] // Groups the window before this one spoke in.
        var previousEnd = 0.0
        for window in windows.sorted(by: { $0.index < $1.index }) {
            var open = previous
            var current: [Int] = []
            let shared = [[window.start, previousEnd]]
            let voices = window.voices.map { voice -> Group in
                Group(windows: [window.index], spans: voice.spans,
                      voices: voice.embedding.map { [($0, seconds(voice.spans))] } ?? [])
            }
            for voice in voices {
                let here = voice.spans.filter { $0[0] < previousEnd }
                let match = open.compactMap { index -> (index: Int, seconds: Double)? in
                    let there = groups[index].spans.filter { $0[1] > window.start }
                    let together = min(overlapSeconds(here, there), overlapSeconds(here, shared))
                    guard together >= chainSeconds, (alike(voice, groups[index]) ?? 1) >= chainCosine else { return nil }
                    return (index, together)
                }.max { $0.seconds < $1.seconds }
                if let match {
                    groups[match.index] = join(groups[match.index], voice)
                    open.removeAll { $0 == match.index }
                    current.append(match.index)
                } else {
                    groups.append(voice)
                    current.append(groups.count - 1)
                }
            }
            previous = current
            previousEnd = window.end
        }

        while true {
            var best: (i: Int, j: Int, score: Float)?
            for i in groups.indices {
                for j in groups.indices.dropFirst(i + 1) where groups[i].windows.isDisjoint(with: groups[j].windows) {
                    guard let score = alike(groups[i], groups[j]), score >= clusterCosine, score > (best?.score ?? 0)
                    else { continue }
                    best = (i, j, score)
                }
            }
            guard let best else { break }
            groups[best.i] = join(groups[best.i], groups[best.j])
            groups.remove(at: best.j)
        }

        return groups.enumerated().map { index, group in
            var sum = [Float](repeating: 0, count: group.voices.first?.unit.count ?? 0)
            for voice in group.voices where voice.unit.count == sum.count {
                for k in sum.indices { sum[k] += voice.unit[k] * Float(voice.seconds) }
            }
            return AmbientEpisodeDiarization.Cluster(
                id: "\(channel.rawValue)-\(index)", channel: channel, spans: group.spans.sorted { $0[0] < $1[0] },
                embedding: SpeakerVoiceprintStore.unit(sum))
        }
    }

    // MARK: - What it says about the stitched speakers

    /// A speaker belongs to the voice that covers this much of their clean speech.
    static let ownedShare = 0.7
    static let ownedSeconds = 1.0
    /// Two speakers with this much speech each, and voices this far apart, are two people whatever
    /// one diarizer pass made of them.
    static let provenSeconds = 6.0
    static let contradictionCosine: Float = 0.35

    /// Speakers the whole-episode pass heard as one voice, each into the one who spoke most.
    static func merges(
        segments: [MeetingSegment], voices: [String: [Float]], diarization: AmbientEpisodeDiarization
    ) -> [(drop: String, keep: String)] {
        var spoken: [String: Double] = [:]
        var covered: [String: [String: Double]] = [:]
        for seg in segments where !seg.isPeerMuted && !seg.isOverlap && seg.end > seg.start {
            spoken[seg.speakerId, default: 0] += seg.end - seg.start
            let channel: AmbientEpisodeDiarization.Channel = seg.channel == .system ? .system : .room
            for cluster in diarization.clusters where cluster.channel == channel {
                let seconds = overlapSeconds([[seg.start, seg.end]], cluster.spans)
                if seconds > 0 { covered[seg.speakerId, default: [:]][cluster.id, default: 0] += seconds }
            }
        }
        var members: [String: [String]] = [:]
        for (speaker, clusters) in covered {
            guard let best = clusters.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }),
                  best.value >= ownedSeconds, best.value >= ownedShare * (spoken[speaker] ?? .infinity)
            else { continue }
            members[best.key, default: []].append(speaker)
        }
        var out: [(drop: String, keep: String)] = []
        for cluster in members.keys.sorted() {
            let ranked = members[cluster]!.sorted {
                let a = spoken[$0] ?? 0, b = spoken[$1] ?? 0
                return a != b ? a > b : $0 < $1
            }
            for drop in ranked.dropFirst() {
                let keep = ranked[0]
                if min(spoken[drop] ?? 0, spoken[keep] ?? 0) >= provenSeconds,
                   let a = SpeakerVoiceprintStore.unit(voices[drop]), let b = SpeakerVoiceprintStore.unit(voices[keep]),
                   a.count == b.count, SpeakerVoiceprintStore.cosine(a, b) < contradictionCosine
                { continue }
                out.append((drop, keep))
            }
        }
        return out
    }
}
