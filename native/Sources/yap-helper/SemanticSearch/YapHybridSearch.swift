import Foundation

/// The search by words and the search by meaning, as one list.
public enum YapHybridSearch {
    public enum Match: Equatable, Sendable {
        /// The words themselves are in it.
        case exact
        /// It is about the same thing, in other words. Always shown as such.
        case related
    }

    public struct Result: Equatable, Sendable {
        public let id: String
        public let match: Match
        /// Above 1 for an exact match, at most 1 for a related one.
        public let score: Double
        /// What was said that is closest in meaning.
        public let passage: YapSemanticHit?
    }

    /// Every exact match, in the order the search by words gave, and then the related ones, the
    /// closest first. A thing found both ways is there once, as an exact match.
    ///
    /// The two scores are on one scale and never cross: somebody who typed a word that was said
    /// gets that first, whatever else is close to it. The exact ones do not trade places either.
    /// They are on screen before the related ones are known, and must not move when those come in.
    public static func fuse(exact: [String], semantic: [YapSemanticHit]) -> [Result] {
        var closest: [String: YapSemanticHit] = [:]
        for hit in semantic where hit.score > closest[hit.documentID]?.score ?? -.infinity {
            closest[hit.documentID] = hit
        }
        var seen = Set<String>()
        var results: [Result] = []
        for id in exact where seen.insert(id).inserted {
            results.append(Result(id: id, match: .exact, score: 1 + 1 / Double(results.count + 1), passage: closest[id]))
        }
        let related = closest.values.filter { !seen.contains($0.documentID) }
            .sorted { ($1.score, $0.documentID) < ($0.score, $1.documentID) }
        return results + related.map {
            Result(id: $0.documentID, match: .related, score: min(1, $0.score), passage: $0)
        }
    }

    public static func related(to exact: some Sequence<String>, semantic: [YapSemanticHit]) -> [YapSemanticHit] {
        fuse(exact: Array(exact), semantic: semantic).filter { $0.match == .related }.compactMap(\.passage)
    }
}
