import Foundation

// Cross-talk in what is shown and summarized: a turn two people spoke over is never put in one
// person's mouth. Promises go further and leave it out (`excludingOverlappedSpans`).

extension MeetingTranscriptDocument {
    /// This transcript with each turn somebody else talked over named after everybody in it
    /// ("Alex & Maya"). For reading only, by whoever quotes or summarizes: never save the result.
    func namingEveryoneInOverlaps() -> MeetingTranscriptDocument {
        var out = self
        var known = Set(speakers.map(\.id))
        for i in out.segments.indices where !out.segments[i].isPeerMuted {
            guard case .overlapped(let ids) = segments[i].attribution else { continue }
            let names = overlapNames(ids)
            guard names.count > 1 else { continue }
            let label = names.joined(separator: " & "), joint = "overlap:" + ids.joined(separator: "+")
            if known.insert(joint).inserted { out.speakers.append(MeetingSpeaker(id: joint, displayName: label)) }
            out.segments[i].speakerId = joint
            out.segments[i].speakerLabel = label
        }
        return out
    }

    /// The names behind some speaker IDs, each once, in the order given.
    func overlapNames(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.map { resolvedLabel(for: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Who was talking between two times, everybody in cross-talk included, by first appearance.
    func voices(from start: Double, to end: Double) -> [String] {
        overlapNames(segments.filter { $0.end >= start && $0.start <= end && !$0.isPeerMuted && !$0.text.isEmpty }.flatMap { turn in
            switch turn.attribution {
            case .single(let id): return [id]
            case .overlapped(let ids): return [turn.speakerId] + ids.filter { $0 != turn.speakerId }
            }
        })
    }
}

extension AmbientConversationChapter {
    /// `3 moments of cross-talk`, or nil when nobody talked over anybody.
    var overlapSummary: String? {
        overlaps.isEmpty ? nil : "\(overlaps.count) \(overlaps.count == 1 ? "moment" : "moments") of cross-talk"
    }
}
