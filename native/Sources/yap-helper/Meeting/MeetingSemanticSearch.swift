import Foundation

/// The searches of the Meetings and Ambient pages by what was meant, beside the ones by its words.
///
/// It reads what those read, `MeetingSessionRecord.searchIndexText`, and nothing from disk. A
/// session sealed in the vault is never read, not even while Touch ID has it open. The vectors are
/// in memory only: unlike the words, they are not in `meetings.sqlite`.
enum MeetingSemanticSearch {
    struct Related: Equatable, Sendable {
        let record: MeetingSessionRecord
        /// What was said that is close to what was searched for.
        let line: String
        let score: Double

        var match: MeetingStore.SearchMatch {
            MeetingStore.SearchMatch(badge: "Related", snippet: line, isRelated: true)
        }
    }

    /// `nil` for a session that may not be read, or is not over.
    static func document(for record: MeetingSessionRecord) -> YapSemanticDocument? {
        guard !record.isEncrypted, record.status != .recording else { return nil }
        let text = record.searchIndexText.isEmpty ? record.previewText : record.searchIndexText
        guard !text.isEmpty else { return nil }
        return YapSemanticDocument(id: record.id, version: text.hashValue) {
            YapSemanticText.stretches(of: text).enumerated().map { YapSemanticPassage(id: "\($0)", text: $1) }
        }
    }

    /// What may stay in the index of all the sessions there are.
    static func readableIDs(_ records: [MeetingSessionRecord]) -> Set<String> {
        Set(records.lazy.filter { !$0.isEncrypted }.map(\.id))
    }

    /// The sessions about what `query` says that are not in `exact`, the closest first. Off the
    /// main thread, with a `ticket` taken on it together with `records`.
    static func related(
        to query: String, in records: [MeetingSessionRecord], besides exact: Set<String>,
        index: YapSemanticSearchIndex, ticket: YapSemanticSearchIndex.Ticket
    ) -> [Related] {
        let hits = index.search(query, in: records.compactMap(document(for:)), ticket: ticket)
        guard !hits.isEmpty else { return [] }
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return YapHybridSearch.related(to: exact, semantic: hits).compactMap { hit in
            guard let record = byID[hit.documentID] else { return nil }
            // Sealed since, by the recorder or by `yap` in a terminal.
            guard !AmbientVault.isSessionEncrypted(in: URL(fileURLWithPath: record.directoryPath, isDirectory: true)) else {
                index.evict([record.id])
                return nil
            }
            return Related(record: record, line: line(hit.text), score: hit.score)
        }
    }

    private static func line(_ text: String) -> String {
        text.count > 140 ? String(text.prefix(139)).trimmingCharacters(in: .whitespaces) + "…" : text
    }
}
