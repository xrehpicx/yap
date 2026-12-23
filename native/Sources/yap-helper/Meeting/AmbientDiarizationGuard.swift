import Foundation

/// Decides which voices of an Ambient episode are shown as people.
///
/// Every slice is diarized on its own, so a cough, a television or two seconds of far-off speech
/// used to become a new `Speaker N`, and a noisy afternoon ended with thirty of them. The stitcher
/// still keeps each voice it hears, because a real person may say more later. Only the ones with
/// enough clean speech behind them are shown. The rest are quarantined: joined to a shown speaker
/// they sound like, or left under one shared `Unknown`.
enum AmbientDiarizationGuard {
    /// The one speaker every unplaced fragment is shown under. It has no voiceprint, is never
    /// matched to anybody, and does not count as a person.
    static let unknownSpeakerId = "UNKNOWN"
    static let unknownSpeakerLabel = "Unknown"

    struct Policy: Equatable, Sendable {
        /// Less clean speech than this never makes a speaker, whatever else is true of it.
        var minCleanSeconds = 2.0
        /// Enough for somebody who spoke more than once.
        var multiTurnCleanSeconds = 4.0
        /// Enough for somebody who spoke once. One long clean turn is a person, not a fragment.
        var singleTurnCleanSeconds = 6.0
        /// Enough for a voice that was found again in another slice.
        var recurringCleanSeconds = 3.0
        /// Mean diarizer probability under which a voice is only a guess.
        var minPosterior: Float = 0.45
        /// How much of a voice may be far-field before it has to prove itself further.
        var maxFarFieldRatio = 0.6
        /// This much clean speech outweighs a poor posterior or a distant microphone.
        var provenCleanSeconds = 15.0
        /// Speakers a room is allowed before anybody has given stable evidence: two people who
        /// have each said one short thing are still two people.
        var baseBudget = 2
        /// A fragment joins a shown speaker only when it sounds like them, and like nobody else.
        var foldCosine: Float = 0.50
        var foldMargin: Float = 0.05
        static let standard = Policy()
    }

    /// What is known about one voice of the episode.
    struct Evidence: Equatable, Sendable {
        var id: String
        /// Speech nobody talked over.
        var cleanSeconds: Double
        var turns: Int
        /// Slices it was heard in: a match across windows.
        var slices: Int = 1
        var posterior: Float? = nil
        /// Share of its speech that barely rose above the room, 0…1.
        var farFieldRatio: Double = 0
        var voice: [Float]? = nil
        /// You, somebody the user named, or a voice that clearly matches an enrolled profile.
        var isProtected = false
    }

    enum Reason: String, Codable, Sendable {
        case tooShort, singleTurn, lowPosterior, farField, noStableMatch, overBudget
    }

    struct Decision: Equatable, Sendable {
        /// Voices shown as speakers.
        var visible: Set<String> = []
        /// Quarantined voice → the shown speaker it sounds like.
        var folds: [String: String] = [:]
        /// Quarantined voices nobody could be found for.
        var unknown: Set<String> = []
        var reasons: [String: Reason] = [:]
        /// How many speakers the room is allowed right now.
        var budget = 0

        /// The id a voice is shown under.
        func shownId(for id: String) -> String {
            if let keep = folds[id] { return keep }
            return unknown.contains(id) ? AmbientDiarizationGuard.unknownSpeakerId : id
        }
    }

    /// Why a voice is not stable yet, or nil when it is.
    static func weakness(of e: Evidence, policy: Policy = .standard) -> Reason? {
        if e.cleanSeconds < policy.minCleanSeconds { return .tooShort }
        let proven = e.cleanSeconds >= policy.provenCleanSeconds
        if !proven, let p = e.posterior, p < policy.minPosterior { return .lowPosterior }
        if !proven, e.farFieldRatio > policy.maxFarFieldRatio, e.slices < 2 { return .farField }
        if e.slices >= 2 { return e.cleanSeconds >= policy.recurringCleanSeconds ? nil : .noStableMatch }
        if e.turns >= 2 { return e.cleanSeconds >= policy.multiTurnCleanSeconds ? nil : .noStableMatch }
        return e.cleanSeconds >= policy.singleTurnCleanSeconds ? nil : .singleTurn
    }

    static func decide(_ evidence: [Evidence], policy: Policy = .standard) -> Decision {
        var out = Decision()
        let ranked = evidence.sorted {
            $0.cleanSeconds != $1.cleanSeconds ? $0.cleanSeconds > $1.cleanSeconds : $0.id < $1.id
        }
        var weak: [(evidence: Evidence, reason: Reason)] = []
        for e in ranked {
            if e.isProtected {
                out.visible.insert(e.id)
            } else if let reason = weakness(of: e, policy: policy) {
                weak.append((e, reason))
            } else {
                out.visible.insert(e.id)
            }
        }
        // Only stable speakers make room for more of them.
        out.budget = max(policy.baseBudget, out.visible.count)
        var quarantined: [(evidence: Evidence, reason: Reason)] = []
        for item in weak {
            let nobodyYet = out.visible.isEmpty
            if out.visible.count < out.budget, nobodyYet || item.reason != .tooShort {
                out.visible.insert(item.evidence.id)
            } else {
                quarantined.append(item)
            }
        }
        let shown = ranked.filter { out.visible.contains($0.id) }
        for item in quarantined {
            out.reasons[item.evidence.id] = item.reason == .tooShort ? .tooShort
                : (out.visible.count >= out.budget && item.reason == .singleTurn ? .overBudget : item.reason)
            if let keep = nearest(to: item.evidence, among: shown, policy: policy) {
                out.folds[item.evidence.id] = keep
            } else {
                out.unknown.insert(item.evidence.id)
            }
        }
        return out
    }

    /// The shown speaker a fragment sounds like. Being next to somebody in time is not enough to
    /// put words in their mouth.
    private static func nearest(to e: Evidence, among shown: [Evidence], policy: Policy) -> String? {
        guard let voice = SpeakerVoiceprintStore.unit(e.voice) else { return nil }
        let scores = shown.compactMap { s -> (id: String, score: Float)? in
            guard let theirs = SpeakerVoiceprintStore.unit(s.voice), theirs.count == voice.count else { return nil }
            return (s.id, SpeakerVoiceprintStore.cosine(voice, theirs))
        }.sorted { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
        guard let best = scores.first, best.score >= policy.foldCosine else { return nil }
        if scores.count > 1, best.score - scores[1].score < policy.foldMargin { return nil }
        return best.id
    }

    /// Seconds of a turn that nobody talked over.
    static func cleanSeconds(of segment: MeetingSegment) -> Double {
        let seconds = max(0, segment.end - segment.start)
        guard !segment.words.isEmpty else { return segment.isOverlap ? 0 : seconds }
        let clean = segment.words.lazy.filter { !$0.isOverlap }.count
        return seconds * Double(clean) / Double(segment.words.count)
    }
}

/// What the episode knows beyond the stitcher, for `buildDocument`.
struct AmbientDiarizationContext {
    var policy = AmbientDiarizationGuard.Policy.standard
    /// Speakers the user, or Voice ID, already said something about.
    var protectedIds: Set<String> = []
    /// Far-field spans on the episode clock.
    var farField: [[Double]] = []
    /// Whether a voice clearly belongs to an enrolled person.
    var isKnownVoice: (([Float]) -> Bool)? = nil
}

extension MeetingTranscriptDocument {
    /// People in this recording. The `Unknown` bucket is not one.
    var visibleSpeakerCount: Int {
        speakers.lazy.filter { $0.id != AmbientDiarizationGuard.unknownSpeakerId }.count
    }
}

extension CrossSliceSpeakerStitcher {
    /// Evidence for every voice with a turn in the episode.
    func diarizationEvidence(_ context: AmbientDiarizationContext) -> [AmbientDiarizationGuard.Evidence] {
        struct Tally { var clean = 0.0, total = 0.0, far = 0.0, turns = 0 }
        var tallies: [String: Tally] = [:]
        for seg in committedSegments where !seg.isPeerMuted {
            var t = tallies[seg.speakerId] ?? Tally()
            t.clean += AmbientDiarizationGuard.cleanSeconds(of: seg)
            t.total += max(0, seg.end - seg.start)
            t.far += AmbientPresenceLog.overlap(seg.start, seg.end, with: context.farField)
            t.turns += 1
            tallies[seg.speakerId] = t
        }
        return tallies.map { id, t in
            let speaker = canonical[id]
            var isProtected = speaker?.isYou == true || id == "YOU" || context.protectedIds.contains(id)
            if !isProtected, t.clean >= context.policy.minCleanSeconds, let voice = speaker?.centroid {
                isProtected = context.isKnownVoice?(voice) == true
            }
            return AmbientDiarizationGuard.Evidence(
                id: id, cleanSeconds: t.clean, turns: t.turns, slices: max(1, speaker?.seenSlices.count ?? 1),
                posterior: speaker?.meanPosterior, farFieldRatio: t.total > 0 ? t.far / t.total : 0,
                voice: speaker?.centroid, isProtected: isProtected)
        }
    }

    /// Episode close: joins quarantined voices for good to the speaker they sound like. The ones
    /// nobody was found for keep their own id here and are shown as `Unknown`.
    @discardableResult
    func foldQuarantinedVoices(
        _ context: AmbientDiarizationContext, canFold: ((_ drop: String, _ keep: String) -> Bool)? = nil
    ) -> Int {
        let decision = AmbientDiarizationGuard.decide(diarizationEvidence(context), policy: context.policy)
        var applied = 0
        for (drop, keep) in decision.folds.sorted(by: { $0.key < $1.key })
        where canFold?(drop, keep) != false && mergeSpeaker(drop: drop, into: keep) {
            applied += 1
        }
        return applied
    }
}

// MARK: - Diagnostics

/// How one slice was heard. Hashes and numbers only: nothing here says what was said.
struct AmbientSliceDiagnostics: Codable, Equatable, Sendable {
    enum Denoise: String, Codable, Sendable {
        /// LocalVQE cleaned the audio.
        case applied
        /// Switched off in Settings.
        case skippedOff
        /// Switched on, but the model is not on this Mac.
        case skippedModelMissing
        /// Switched on and the model is here, but it could not be used on this slice.
        case failed
    }

    var sliceIndex: Int
    var startSeconds: Double
    var endSeconds: Double
    var denoise: Denoise
    /// SHA-256 of the recognizer's text, and of the text after the Ambient formatter.
    var rawTranscriptHash: String
    var finalTranscriptHash: String
    /// Level of the audio as captured, and as the models heard it (0…1).
    var inputRMS: Double
    var preparedRMS: Double
    /// Speech level over the quietest tenth of the slice, in decibels.
    var estimatedSNRdB: Double
    var activeSpeechSeconds: Double
    var asrSeconds: Double
    var diarizationSeconds: Double
    var formatSeconds: Double = 0
    /// Turns the formatter changed, and turns it left as heard because a pass would have lost content.
    var formattedTurns: Int = 0
    var keptVerbatimTurns: Int = 0
    /// Fillers by slice-local speaker, on their way from the worker to the episode. Not saved.
    var fillersBySpeaker: [String: [String: Int]]? = nil
}

struct AmbientEpisodeDiagnostics: Codable, Equatable, Sendable {
    /// The diarization over the whole episode when it closed.
    struct GlobalPass: Codable, Equatable, Sendable {
        var windows: Int
        var clusters: Int
        var merges: Int
        var seconds: Double
        var denoise: AmbientSliceDiagnostics.Denoise? = nil
    }

    var slices: [AmbientSliceDiagnostics] = []
    var speakerBudget: Int = 0
    /// Voices heard but not shown as speakers, by reason, and how many of them joined a speaker.
    var quarantined: [String: Int] = [:]
    var foldedVoices: Int = 0
    var globalPass: GlobalPass? = nil

    /// Somebody's words were erased: a hash made with them could still tell a guess from the truth.
    mutating func dropTextHashes() {
        for i in slices.indices { slices[i].dropTextHashes() }
    }
}

extension AmbientSliceDiagnostics {
    mutating func dropTextHashes() { (rawTranscriptHash, finalTranscriptHash) = ("", "") }
}
