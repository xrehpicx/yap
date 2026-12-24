import Foundation

/// Whose voices are in the audio Ambient has not committed yet.
///
/// The newest minutes are only transcribed, never diarized, so this compares each turn's voice
/// first with the people in People & Voices, then with the speakers already told apart in the open
/// episode, and calls everybody else unidentified. A channel is never taken for a person: the
/// microphone hears whoever is in the room.
enum CatchUpTailAttribution {
    /// Less speech than this does not say whose it is.
    static let minimumSeconds = 1.5
    /// Two turns of the tail at least this alike are one voice.
    static let sameVoiceCosine: Float = 0.58
    /// A voice of the open episode at least this alike is that speaker.
    static let committedCosine: Float = 0.60
    static let committedMargin: Float = 0.05
    /// A short turn is whoever spoke this shortly before or after it on the same channel.
    static let neighbourSeconds: TimeInterval = 8

    /// A speaker the open episode already has.
    struct Known: Sendable {
        var id: String
        var label: String
        var isYou: Bool
        var voice: [Float]
    }

    /// - Parameter turns: what is shown of the episode already. A name given on disk only is in
    ///   these, and whoever goes on talking in the tail keeps it.
    static func known(in document: MeetingTranscriptDocument?, shownAs turns: [QuickRecapTurn] = []) -> [Known] {
        guard let document else { return [] }
        return document.speakers.compactMap { speaker in
            guard let voice = speaker.embedding, !voice.isEmpty else { return nil }
            let id = "\(document.id):\(speaker.id)", shown = turns.last { $0.speakerId == id }
            return Known(
                id: id, label: shown?.speakerLabel ?? document.speakerRenames[speaker.id] ?? speaker.displayName,
                isYou: shown?.isYou ?? speaker.isYou, voice: SpeakerVoiceprintStore.normalize(voice))
        }
    }

    private struct Voice {
        var isFarEnd: Bool
        var sum: [Float]
        var seconds: Double
        var centroid: [Float] { SpeakerVoiceprintStore.normalize(sum) }
    }

    /// The turns with their speakers, and how many of the voices that could be compared were known.
    static func attributed(
        _ turns: [QuickRecapTurn], voices: [String: [Float]], enrolled: [SpeakerVoiceprintStore.Entry], known: [Known],
        sensitivity: SpeakerMatchSensitivity
    ) -> (turns: [QuickRecapTurn], matched: Int, unmatched: Int) {
        // One voice for each person first: a second of speech says less than ten.
        var found: [Voice] = []
        var voiceOfTurn: [String: Int] = [:]
        for turn in turns {
            guard let raw = voices[turn.id] else { continue }
            let voice = SpeakerVoiceprintStore.normalize(raw)
            guard !voice.isEmpty else { continue }
            let seconds = max(0.5, turn.endTimestamp.timeIntervalSince(turn.timestamp))
            let best = found.indices.filter { found[$0].isFarEnd == turn.isFarEnd && found[$0].sum.count == voice.count }
                .map { ($0, SpeakerVoiceprintStore.cosine(voice, found[$0].centroid)) }.max { $0.1 < $1.1 }
            if let (index, likeness) = best, likeness >= sameVoiceCosine {
                for i in voice.indices { found[index].sum[i] += voice[i] * Float(seconds) }
                found[index].seconds += seconds
                voiceOfTurn[turn.id] = index
            } else {
                found.append(Voice(isFarEnd: turn.isFarEnd, sum: voice.map { $0 * Float(seconds) }, seconds: seconds))
                voiceOfTurn[turn.id] = found.count - 1
            }
        }

        struct Name { var id: String, label: String, isYou: Bool }
        let names: [Name?] = found.map { voice in
            if let person = person(voice.centroid, seconds: voice.seconds, isFarEnd: voice.isFarEnd, in: enrolled, sensitivity: sensitivity) {
                return Name(id: "voice:\(person.id)", label: person.isSelfProfile ? YapCatchUpSpeaker.youName : person.name, isYou: person.isSelfProfile)
            }
            let ranked = known.filter { $0.voice.count == voice.centroid.count && !($0.isYou && voice.isFarEnd) }
                .map { ($0, SpeakerVoiceprintStore.cosine(voice.centroid, $0.voice)) }.sorted { $0.1 > $1.1 }
            guard let best = ranked.first, best.1 >= committedCosine, best.1 - (ranked.dropFirst().first?.1 ?? -1) >= committedMargin else { return nil }
            return Name(id: best.0.id, label: best.0.label, isYou: best.0.isYou)
        }

        var result = turns
        for index in turns.indices {
            let turn = turns[index]
            var voice = voiceOfTurn[turn.id]
            if voice == nil {
                voice = turns.compactMap { other -> (Int, TimeInterval)? in
                    guard other.isFarEnd == turn.isFarEnd, let voice = voiceOfTurn[other.id] else { return nil }
                    let gap = max(other.timestamp.timeIntervalSince(turn.endTimestamp), turn.timestamp.timeIntervalSince(other.endTimestamp), 0)
                    return gap <= neighbourSeconds ? (voice, gap) : nil
                }.min { $0.1 < $1.1 }?.0
            }
            let name = voice.flatMap { names[$0] }
            result[index].speakerLabel = name?.label ?? YapCatchUpSpeaker.unidentifiedName
            result[index].speakerId = name?.id ?? "tail:\(turn.isFarEnd ? "far" : "near"):\(voice.map(String.init) ?? "")"
            result[index].isYou = name?.isYou ?? false
        }
        let matched = names.filter { $0 != nil }.count
        return (result, matched, names.count - matched)
    }

    /// Somebody in People & Voices, when it is clear. You are never on the far end of your own call.
    private static func person(
        _ voice: [Float], seconds: Double, isFarEnd: Bool, in enrolled: [SpeakerVoiceprintStore.Entry], sensitivity: SpeakerMatchSensitivity
    ) -> SpeakerVoiceprintStore.Entry? {
        let ranked = enrolled.filter { $0.hasVoiceprint && !($0.isSelfProfile && isFarEnd) }
            .map { ($0, SpeakerVoiceprintStore.profileScore(voice, $0)) }.sorted { $0.1 > $1.1 }
        guard let best = ranked.first else { return nil }
        let rival = ranked.dropFirst().first?.1
        var bar = sensitivity.confidentCosine
        if best.0.isSelfProfile {
            // The rules by which Ambient itself calls a voice yours.
            bar = max(bar, rival == nil ? AmbientSelfPolicy.confirmCosineWithoutRival : AmbientSelfPolicy.confirmCosine)
            if seconds < AmbientSelfPolicy.settledSeconds { bar += AmbientSelfPolicy.shortSpeechPenalty }
        }
        guard best.1 >= bar, best.1 - (rival ?? -1) >= SpeakerVoiceprintStore.confidentMargin else { return nil }
        return best.0
    }
}
