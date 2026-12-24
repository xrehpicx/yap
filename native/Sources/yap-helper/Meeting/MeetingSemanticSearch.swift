import Foundation

/// The searches of the Meetings and Ambient pages by what was meant, beside the ones by its words.
///
/// It reads what those read, `MeetingSessionRecord.searchIndexText`, and from disk only whether the
/// session is still there and not sealed. A session sealed in the vault is never read, not even
/// while Touch ID has it open. The vectors are in memory only: unlike the words, they are not in
/// `global-search.sqlite`.
enum MeetingSemanticSearch {
    struct Related: Equatable, Sendable {
        let record: MeetingSessionRecord
        /// What was said that is close to what was searched for.
        let line: String
        let hit: YapSemanticHit

        var match: MeetingStore.SearchMatch {
            MeetingStore.SearchMatch(badge: "Related", snippet: line, isRelated: true)
        }
    }

    static func text(of record: MeetingSessionRecord) -> String {
        record.searchIndexText.isEmpty ? record.previewText : record.searchIndexText
    }

    /// `nil` for a session that may not be read, or is not over.
    static func document(for record: MeetingSessionRecord) -> YapSemanticDocument? {
        guard let version = version(of: record) else { return nil }
        let text = text(of: record)
        return YapSemanticDocument(id: record.id, version: version) {
            YapSemanticText.stretches(of: text).enumerated().map { YapSemanticPassage(id: "\($0)", text: $1) }
        }
    }

    private static func version(of record: MeetingSessionRecord) -> Int? {
        guard !record.isEncrypted, record.status != .recording else { return nil }
        let text = text(of: record)
        return text.isEmpty ? nil : text.hashValue
    }

    /// What may stay in the index of all the sessions there are, and with which words. It goes
    /// over every word there is, so it belongs off the main thread.
    static func readable(_ records: [MeetingSessionRecord]) -> [String: Int] {
        var versions: [String: Int] = [:]
        for record in records { versions[record.id] = version(of: record) }
        return versions
    }

    /// Whether the session may be read as it is on disk now: there, and not sealed. The record may
    /// be behind, when the recorder or `yap` in a terminal did it.
    static func isReadable(_ record: MeetingSessionRecord) -> Bool {
        guard !record.isEncrypted else { return false }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: record.directoryPath, isDirectory: &isFolder) && isFolder.boolValue
            && !AmbientVault.isSessionEncrypted(in: URL(fileURLWithPath: record.directoryPath, isDirectory: true))
    }

    /// The sessions about what `query` says that are not in `exact`, the closest first. Off the
    /// main thread, with a `ticket` taken on it together with `records`.
    ///
    /// The disk is asked before anything is read and again after: a session that is sealed or gone
    /// gets no vectors, and one that went meanwhile loses them, found or not, cancelled or not.
    static func related(
        to query: String, in records: [MeetingSessionRecord], besides exact: Set<String>,
        index: YapSemanticSearchIndex, ticket: YapSemanticSearchIndex.Ticket
    ) -> [Related] {
        let readable = keepReadable(records, in: index)
        let hits = index.search(query, in: readable.compactMap(document(for:)), ticket: ticket)
        let still = Dictionary(keepReadable(readable, in: index).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return YapHybridSearch.related(to: exact, semantic: hits).compactMap { hit in
            still[hit.documentID].map { Related(record: $0, line: line(hit.text), hit: hit) }
        }
    }

    /// The ones that may be read. The others leave the index.
    private static func keepReadable(
        _ records: [MeetingSessionRecord], in index: YapSemanticSearchIndex
    ) -> [MeetingSessionRecord] {
        var readable: [MeetingSessionRecord] = []
        var gone: Set<String> = []
        for record in records {
            if isReadable(record) { readable.append(record) } else { gone.insert(record.id) }
        }
        gone.formIntersection(index.documentIDs)
        if !gone.isEmpty { index.evict(gone) }
        return readable
    }

    private static func line(_ text: String) -> String {
        text.count > 140 ? String(text.prefix(139)).trimmingCharacters(in: .whitespaces) + "…" : text
    }
}
