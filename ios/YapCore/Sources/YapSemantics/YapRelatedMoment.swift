import Foundation
import YapCore

/// A moment of the Ambient timeline that is about what was searched for, in other words.
public struct YapRelatedMoment: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`, the day it is on.
    public let day: String
    /// Its row on the rail.
    public let itemID: String
    public let id: String
    /// The line that is close, when it was said and who said it.
    public let line: String
    public let saidAt: Date
    public let speaker: String?
    /// The line, by its id.
    public let turnID: String?

    /// The moments the hits name, the closest first: without those the search by words found,
    /// and only ones that are on the timeline as it is now.
    ///
    /// - Parameter found: the moments the search by words found. `nil` is what the timeline itself did.
    public static func moments(
        for hits: [YapSemanticHit], in timeline: YapAmbientTimelineSnapshot, besides found: [String]? = nil
    ) -> [YapRelatedMoment] {
        guard !hits.isEmpty else { return [] }
        let exact = found ?? (timeline.found ?? []).flatMap(\.rows).compactMap { row -> String? in
            guard case .item(.episode(let episode)) = row else { return nil }
            return episode.id
        }
        let related = YapHybridSearch.related(to: exact, semantic: hits)
        let wanted = Dictionary(related.map { ($0.documentID, $0) }, uniquingKeysWith: { first, _ in first })
        var moments: [String: YapRelatedMoment] = [:]
        for day in timeline.days {
            for item in day.items {
                guard case .episode(let episode) = item, let hit = wanted[episode.id] else { continue }
                let turn = episode.turns.first { $0.id.uuidString == hit.passageID }
                moments[episode.id] = YapRelatedMoment(
                    day: day.key, itemID: item.id, id: episode.id, line: hit.text,
                    saidAt: turn?.timestamp ?? episode.start, speaker: turn?.speaker,
                    turnID: turn?.id.uuidString)
            }
        }
        return related.compactMap { moments[$0.documentID] }
    }
}
