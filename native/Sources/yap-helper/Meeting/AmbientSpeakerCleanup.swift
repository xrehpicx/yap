import Foundation

/// Ambient speaker over-split cleanup shared by live commits, episode close, and crash recovery.
///
/// - **Self duplicates:** two clusters both confirmed as You (e.g. `SPEAKER_00` + `SPEAKER_32` at
///   cosine `0.708`) are one person and fold together.
/// - **Guessed duplicates:** a speaker whose `?` guess names someone already confirmed in the same
///   episode (`Raj ?` at 75–83 % while `Raj` is confirmed) folds into that holder when the voices
///   agree and they barely talk over each other.
/// - **Short orphans:** embedding-less clusters with `< 4 s` of speech fold into the one adjacent
///   speaker within `5 s` (only when unambiguous) when the episode closes.
enum AmbientSpeakerCleanup {
    typealias Merge = (drop: String, keep: String)

    static let mergeCosine: Float = 0.52
    static let maxOverlapRatioWithVoice: Double = 0.5
    static let maxOverlapRatioWithoutVoice: Double = 0.25
    /// A `?` guess this confident may merge on low overlap alone (no voice comparison needed).
    static let guessLowOverlapMinPercent = 72
    static let orphanMaxSeconds: Double = 4.0
    static let orphanAttachGapSeconds: Double = 5.0

    // MARK: - Pairwise evidence

    static func overlapRatio(
        _ a: String, _ b: String, segments: [MeetingSegment], speakingSeconds: [String: Double]
    ) -> Double {
        let overlap = AmbientRecordingController.speakerOverlapSeconds(a, b, segments: segments)
        let quieter = max(0.5, min(speakingSeconds[a] ?? 0, speakingSeconds[b] ?? 0))
        return overlap / quieter
    }

    static func cosine(_ a: String, _ b: String, embeddings: [String: [Float]]) -> Float? {
        guard let ea = embeddings[a], let eb = embeddings[b], !ea.isEmpty, ea.count == eb.count else { return nil }
        return SpeakerVoiceprintStore.cosine(SpeakerVoiceprintStore.normalize(ea), SpeakerVoiceprintStore.normalize(eb))
    }

    // MARK: - Bug A: duplicate You clusters

    /// Folds every extra You cluster into the You cluster with the most speech when the voices
    /// agree (`>= 0.52`, overlap `< 50 %`), or, without voiceprints, when they barely overlap
    /// (`< 25 %`).
    static func duplicateSelfMerges(
        selfIds: Set<String>,
        embeddings: [String: [Float]],
        segments: [MeetingSegment],
        speakingSeconds: [String: Double],
        excluding: Set<String> = []
    ) -> [Merge] {
        let ids = selfIds.subtracting(excluding).sorted {
            let a = speakingSeconds[$0] ?? 0, b = speakingSeconds[$1] ?? 0
            return a != b ? a > b : $0 < $1
        }
        guard let keep = ids.first, ids.count > 1 else { return [] }
        var out: [Merge] = []
        for drop in ids.dropFirst() {
            let ratio = overlapRatio(drop, keep, segments: segments, speakingSeconds: speakingSeconds)
            if let cos = cosine(drop, keep, embeddings: embeddings) {
                guard cos >= mergeCosine, ratio < maxOverlapRatioWithVoice else { continue }
            } else {
                guard ratio < maxOverlapRatioWithoutVoice else { continue }
            }
            out.append((drop, keep))
        }
        return out
    }

    // MARK: - Bug B: `?` guesses naming an already-confirmed speaker

    /// `guesses`: speaker id → current `?` suggestion. `confirmedHolders`: speaker id → confirmed
    /// name. Merges when cosine `>= 0.52` with overlap `< 50 %`, or overlap `< 25 %` when the guess
    /// itself is at least 72 %. Into you (`selfIds`), two voices that can be compared must agree.
    static func guessedDuplicateMerges(
        guesses: [String: SpeakerMatchSuggestion],
        confirmedHolders: [String: String],
        embeddings: [String: [Float]],
        segments: [MeetingSegment],
        speakingSeconds: [String: Double],
        excluding: Set<String> = [],
        selfIds: Set<String> = []
    ) -> [Merge] {
        var out: [Merge] = []
        var dropped = excluding
        for (dupId, guess) in guesses.sorted(by: { $0.key < $1.key }) where !dropped.contains(dupId) {
            guard confirmedHolders[dupId] == nil else { continue }
            let holders = confirmedHolders
                .filter {
                    $0.value.caseInsensitiveCompare(guess.assumedName) == .orderedSame
                        && $0.key != dupId && !dropped.contains($0.key)
                }
                .map(\.key).sorted()
            guard let keep = holders.first else { continue }
            let ratio = overlapRatio(dupId, keep, segments: segments, speakingSeconds: speakingSeconds)
            let cos = cosine(dupId, keep, embeddings: embeddings)
            let sameVoice = (cos ?? -1) >= mergeCosine && ratio < maxOverlapRatioWithVoice
            let confidentLowOverlap = guess.confidencePercent >= guessLowOverlapMinPercent
                && ratio < maxOverlapRatioWithoutVoice
                && (cos == nil || !selfIds.contains(keep))
            guard sameVoice || confidentLowOverlap else { continue }
            out.append((dupId, keep))
            dropped.insert(dupId)
        }
        return out
    }

    // MARK: - Bug C: short embedding-less orphans

    /// Plans folds for clusters with no voiceprint and `< 4 s` of speech into the one speaker
    /// whose turns sit within `5 s` of theirs (the nearest must lead the next by `>= 1 s`).
    /// Orphans never absorb each other; `protectedIds` (named, You, unknown) never fold.
    static func orphanFolds(
        speakerIds: [String],
        hasEmbedding: Set<String>,
        protectedIds: Set<String>,
        segments: [MeetingSegment]
    ) -> [Merge] {
        let segments = segments.filter { !$0.isPeerMuted }
        let seconds = speakingSeconds(segments)
        let orphans = Set(speakerIds.filter {
            !hasEmbedding.contains($0) && !protectedIds.contains($0) && (seconds[$0] ?? 0) < orphanMaxSeconds
        })
        guard !orphans.isEmpty else { return [] }
        let neighbors = segments
            .filter { !orphans.contains($0.speakerId) }
            .map { (start: $0.start, end: $0.end, gid: $0.speakerId) }
        var out: [Merge] = []
        for orphan in orphans.sorted() {
            let fragment = segments.filter { $0.speakerId == orphan }.map { (start: $0.start, end: $0.end) }
            guard let keep = CrossSliceSpeakerStitcher.nearestFragmentNeighbor(
                fragment: fragment, neighbors: neighbors, maxGapSeconds: orphanAttachGapSeconds)
            else { continue }
            out.append((orphan, keep))
        }
        return out
    }

    static func speakingSeconds(_ segments: [MeetingSegment]) -> [String: Double] {
        var out: [String: Double] = [:]
        for seg in segments where !seg.isPeerMuted { out[seg.speakerId, default: 0] += max(0, seg.end - seg.start) }
        return out
    }

    // MARK: - Document-level apply (crash recovery)

    /// Relabels every segment / word of `drop` as `keep`, folds speaker stats and renames, and
    /// removes `drop` from the speaker list.
    static func apply(_ merges: [Merge], to doc: inout MeetingTranscriptDocument) {
        for (drop, keep) in merges where drop != keep {
            guard let dropIdx = doc.speakers.firstIndex(where: { $0.id == drop }),
                  let keepIdx = doc.speakers.firstIndex(where: { $0.id == keep })
            else { continue }
            let dropped = doc.speakers[dropIdx]
            doc.speakers[keepIdx].totalSpeakingSeconds += dropped.totalSpeakingSeconds
            doc.speakers[keepIdx].turnCount += dropped.turnCount
            doc.speakers[keepIdx].wordCount += dropped.wordCount
            doc.speakers[keepIdx].isYou = doc.speakers[keepIdx].isYou || dropped.isYou
            if doc.speakers[keepIdx].embedding == nil { doc.speakers[keepIdx].embedding = dropped.embedding }
            let keepLabel = doc.speakers[keepIdx].displayName
            for i in doc.segments.indices where doc.segments[i].speakerId == drop {
                doc.segments[i].speakerId = keep
                if !doc.segments[i].isPeerMuted { doc.segments[i].speakerLabel = keepLabel }
                for w in doc.segments[i].words.indices { doc.segments[i].words[w].speakerId = keep }
            }
            for i in doc.segments.indices {
                doc.segments[i].relabelOverlap { $0 == drop ? keep : $0 }
            }
            doc.speakers.remove(at: dropIdx)
            if let r = doc.speakerRenames.removeValue(forKey: drop), doc.speakerRenames[keep] == nil {
                doc.speakerRenames[keep] = r
            }
            if var optOuts = doc.voiceOptOutSpeakers, optOuts.contains(drop) {
                optOuts.removeAll { $0 == drop || $0 == keep }
                doc.voiceOptOutSpeakers = optOuts + [keep]
            }
            if var suggestions = doc.speakerSuggestions {
                suggestions.removeValue(forKey: drop)
                doc.speakerSuggestions = suggestions
            }
            if var decisions = doc.speakerMatchDecisions {
                decisions.removeValue(forKey: drop)
                doc.speakerMatchDecisions = decisions
            }
        }
        doc.metrics.speakerCount = doc.visibleSpeakerCount
    }

    /// Episode-close cleanup for a transcript that never got a live close (crash / quit):
    /// folds `< 4 s` embedding-less orphans, duplicate You clusters, and `?` guesses that name a
    /// confirmed speaker. Returns the merges applied.
    @discardableResult
    static func consolidateRecovered(
        _ doc: inout MeetingTranscriptDocument, savedEmbeddings: [String: [Float]] = [:]
    ) -> [Merge] {
        var applied: [Merge] = []
        func embeddings() -> [String: [Float]] {
            var out = savedEmbeddings
            for spk in doc.speakers { if let e = spk.embedding, !e.isEmpty { out[spk.id] = e } }
            return out.filter { id, _ in doc.speakers.contains { $0.id == id } }
        }
        func confirmedHolders() -> [String: String] {
            let renames = doc.speakerRenames
            let suggestions = doc.speakerSuggestions ?? [:]
            let unknown = Set((doc.speakerMatchDecisions ?? [:]).keys)
            return renames.filter { suggestions[$0.key] == nil && !unknown.contains($0.key) }
        }

        let embs = embeddings()
        let renames = doc.speakerRenames
        let suggestions = doc.speakerSuggestions ?? [:]
        let unknown = Set((doc.speakerMatchDecisions ?? [:]).keys)
        let protected = Set(doc.speakers.filter(\.isYou).map(\.id))
            .union(renames.keys.filter { suggestions[$0] == nil })
            .union(unknown)
        // A fragment heard while nobody was at the Mac has no voice to show it is you.
        let evidence = AmbientSelfEvidence.bySpeaker(in: doc.segments, log: doc.ambientPresence)
        let named = Set(doc.speakers.filter(\.isYou).map(\.id)).union(suggestions.keys)
        let folds = orphanFolds(
            speakerIds: doc.speakers.map(\.id), hasEmbedding: Set(embs.keys),
            protectedIds: protected, segments: doc.segments
        ).filter { !named.contains($0.keep) || (evidence[$0.drop]?.unattendedSeconds ?? 0) == 0 }
        apply(folds, to: &doc)
        applied += folds

        let seconds = speakingSeconds(doc.segments)
        let selfMerges = duplicateSelfMerges(
            selfIds: Set(doc.speakers.filter(\.isYou).map(\.id)), embeddings: embeddings(),
            segments: doc.segments, speakingSeconds: seconds
        ).filter { merge in
            guard let a = renames[merge.drop], let b = renames[merge.keep] else { return true }
            return a.caseInsensitiveCompare(b) == .orderedSame
        }
        apply(selfMerges, to: &doc)
        applied += selfMerges

        let guessMerges = guessedDuplicateMerges(
            guesses: doc.speakerSuggestions ?? [:], confirmedHolders: confirmedHolders(),
            embeddings: embeddings(), segments: doc.segments,
            speakingSeconds: speakingSeconds(doc.segments),
            selfIds: Set(doc.speakers.filter(\.isYou).map(\.id)))
        apply(guessMerges, to: &doc)
        applied += guessMerges
        return applied
    }
}

extension CrossSliceSpeakerStitcher {
    /// Episode close: folds `< 4 s` embedding-less orphan clusters into their unambiguous
    /// neighbor within `5 s`, when `canFold` agrees. Returns the number of folds applied.
    @discardableResult
    func foldShortEmbeddinglessOrphans(
        protectedIds: Set<String> = [], canFold: ((_ drop: String, _ keep: String) -> Bool)? = nil
    ) -> Int {
        let ids = canonical.keys.sorted()
        let withVoice = Set(canonical.filter { $0.value.centroid != nil || $0.value.auxCentroid != nil }.keys)
        let you = Set(canonical.filter { $0.value.isYou }.keys)
        let folds = AmbientSpeakerCleanup.orphanFolds(
            speakerIds: ids, hasEmbedding: withVoice, protectedIds: protectedIds.union(you),
            segments: committedSegments)
        var applied = 0
        for (drop, keep) in folds where canFold?(drop, keep) != false && mergeSpeaker(drop: drop, into: keep) {
            applied += 1
        }
        return applied
    }
}
