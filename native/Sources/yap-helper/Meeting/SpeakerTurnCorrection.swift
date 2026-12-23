import Foundation

/// A review targets stable transcript IDs. Preview order and harvest order differ.
struct SpeakerTurnReview: Sendable {
    let excluded: Set<String>
    var kept: Set<String> = []
    var name: String? = nil
    var isMe = false
}

extension MeetingTranscriptDocument {
    /// Speakers no Voice ID may learn from: split by the user, named or merged by an agent and not
    /// confirmed by the user yet, or named by the user without giving the voice away with it.
    var mixedVoiceIDs: Set<String> {
        Set(segments.compactMap(\.excludedFromSpeakerID)).union((agentSpeakerEdits ?? [:]).keys)
            .union(voiceOptOutSpeakers ?? [])
    }

    /// Keep a separate identity per corrected turn so naming one later can't name the others.
    mutating func excludeTurns(_ ids: Set<String>, from speakerID: String) throws {
        let turns = segments.filter { ids.contains($0.id) }
        guard !ids.isEmpty, Set(turns.map(\.id)) == ids, turns.count == ids.count,
              speakers.contains(where: { $0.id == speakerID }),
              turns.allSatisfy({ !$0.isPeerMuted && !$0.isProvisional && $0.speakerId == speakerID }) else {
            throw CorrectionError.changed
        }
        var affected = [speakerID]
        for i in segments.indices where ids.contains(segments[i].id) {
            let newID = "UNKNOWN-" + UUID().uuidString
            affected.append(newID)
            if segments[i].excludedFromSpeakerID == nil { segments[i].excludedFromSpeakerID = speakerID }
            moveTurn(i, to: newID, label: "Unknown")
            speakers.append(MeetingSpeaker(id: newID, displayName: "Unknown"))
            var decisions = speakerMatchDecisions ?? [:]
            decisions[newID] = .unknown
            speakerMatchDecisions = decisions
        }
        refreshTurnTotals(for: affected)
    }

    private mutating func moveTurn(_ i: Int, to id: String, label: String) {
        segments[i].speakerId = id
        segments[i].speakerLabel = label
        for j in segments[i].words.indices { segments[i].words[j].speakerId = id }
    }

    /// Counts the turns, words and seconds of these speakers again.
    mutating func recountTurns(of ids: Set<String>) {
        let groups = Dictionary(grouping: segments.filter { ids.contains($0.speakerId) && !$0.isPeerMuted }, by: \.speakerId)
        for i in speakers.indices where ids.contains(speakers[i].id) {
            let turns = groups[speakers[i].id] ?? []
            speakers[i].turnCount = turns.count
            speakers[i].wordCount = turns.reduce(0) { $0 + ($1.words.isEmpty ? $1.text.split(whereSeparator: \.isWhitespace).count : $1.words.count) }
            speakers[i].totalSpeakingSeconds = turns.reduce(0) { $0 + max(0, $1.end - $1.start) }
        }
    }

    private mutating func refreshTurnTotals(for ids: [String]) {
        let affected = Set(ids)
        recountTurns(of: affected)
        let speaking = Set(segments.lazy.filter { !$0.isPeerMuted }.map(\.speakerId))
        for id in affected {
            guard let i = speakers.firstIndex(where: { $0.id == id }) else { continue }
            guard speaking.contains(id) else {
                speakers.remove(at: i)
                speakerRenames[id] = nil
                clearMatchState(for: id)
                continue
            }
            // This centroid predates the split. Never offer it for enrollment again.
            speakers[i].embedding = nil
        }
        metrics.speakerCount = visibleSpeakerCount
    }

    /// Live Ambient writes fresh stitcher snapshots after each slice and again on close.
    mutating func preserveTurnCorrections(from prior: Self) {
        let edits = Dictionary(prior.segments.filter { $0.excludedFromSpeakerID != nil }.map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        guard !edits.isEmpty else { return }
        var affected = Set<String>()
        for i in segments.indices where !segments[i].isPeerMuted {
            guard let edit = edits[segments[i].id],
                  let saved = prior.speakers.first(where: { $0.id == edit.speakerId }) else { continue }
            let source = segments[i].speakerId
            affected.insert(source)
            affected.insert(edit.speakerId)
            segments[i].excludedFromSpeakerID = source
            moveTurn(i, to: edit.speakerId, label: prior.resolvedLabel(for: edit.speakerId))
            if !speakers.contains(where: { $0.id == saved.id }) { speakers.append(saved) }
            if prior.isMarkedUnknown(saved.id) {
                var decisions = speakerMatchDecisions ?? [:]
                decisions[saved.id] = .unknown
                speakerMatchDecisions = decisions
            } else if let name = prior.speakerRenames[saved.id] {
                speakerRenames[saved.id] = name
            }
        }
        refreshTurnTotals(for: Array(affected))
    }

    enum CorrectionError: Error { case changed }
}

extension MeetingStore {
    // Harvest, turn correction, sync and profile edits all read then replace voiceprints.json.
    // These operations can nest (e.g. correcting a turn also updates a profile).
    static let reviewLock = NSRecursiveLock()

    static func withSpeakerReviewLock<T>(_ body: () throws -> T) rethrows -> T {
        reviewLock.lock()
        defer { reviewLock.unlock() }
        return try body()
    }

    /// Called on the episode I/O queue. Reject stale, locked and partial selections before editing.
    @discardableResult
    static func excludeSpeakerTurns(_ review: SpeakerTurnReview, speakerID: String, in dir: URL) throws -> MeetingTranscriptDocument {
        reviewLock.lock()
        defer { reviewLock.unlock() }
        guard !AmbientVault.isSessionEncrypted(in: dir), var doc = loadTranscript(in: dir),
              doc.id == dir.lastPathComponent, doc.collab == nil, review.kept.isDisjoint(with: review.excluded),
              review.kept.isSubset(of: Set(doc.segments.filter { $0.speakerId == speakerID && !$0.isPeerMuted && !$0.isProvisional }.map(\.id))),
              review.name == nil || !review.kept.isEmpty else { throw MeetingTranscriptDocument.CorrectionError.changed }
        let prior = doc
        try doc.excludeTurns(review.excluded, from: speakerID)
        do {
            try saveTranscript(doc, in: dir)
            try SpeakerVoiceprintStore.removeExcludedSamples(
                name: prior.resolvedLabel(for: speakerID), meetingID: doc.id, speakerID: speakerID,
                excluded: review.excluded, aggregate: prior.speakers.first { $0.id == speakerID }?.embedding
                    ?? loadSpeakerEmbeddings(in: dir)[speakerID], root: dir.deletingLastPathComponent())
        } catch {
            // Keep the original selection retryable if the profile could not be updated.
            if loadTranscript(in: dir) == doc { try saveTranscript(prior, in: dir) }
            throw error
        }
        return doc
    }
}

extension SpeakerVoiceprintStore {
    /// Legacy #tN is a harvest ordinal, NOT the Nth preview or transcript line.
    /// Remove only proven turn samples and the mixed source centroid. Preserve unrelated clips.
    static func removeExcludedSamples(name: String, meetingID: String, speakerID: String,
                                      excluded: Set<String>, aggregate: [Float]?, root: URL) throws {
        let url = fileURL(root: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let original = try Data(contentsOf: url)
        var profiles = try JSONDecoder().decode([Entry].self, from: original)
        var changed = false
        for i in profiles.indices {
            let sameName = profiles[i].name.caseInsensitiveCompare(name) == .orderedSame
            let count = profiles[i].samples.count
            profiles[i].samples.removeAll { sample in
                guard !sample.isShared, sample.meetingId == meetingID else { return false }
                if let id = sample.segmentID { return excluded.contains(id) }
                guard sameName else { return false }
                if sample.speakerId == speakerID { return true }
                // Legacy backfill stored an entire cluster as clip zero. Require a vector match.
                guard sample.speakerId == speakerID + "#t0", let aggregate, !aggregate.isEmpty else { return false }
                return sample.embedding == normalize(normalize(aggregate))
            }
            guard count != profiles[i].samples.count else { continue }
            profiles[i].sampleCount = profiles[i].samples.count
            profiles[i].centroid = recomputeCentroid(from: profiles[i].samples)
            profiles[i].updatedAt = ISO8601DateFormatter().string(from: Date())
            changed = true
        }
        guard changed else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard try Data(contentsOf: url) == original else { throw MeetingTranscriptDocument.CorrectionError.changed }
        try encoder.encode(profiles).write(to: url, options: .atomic)
    }
}
