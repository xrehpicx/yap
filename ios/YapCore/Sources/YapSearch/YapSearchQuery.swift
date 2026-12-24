import Foundation
import YapCore

/// One search of the index: first which rows, then what they say. The second is only worked out for
/// the few that are shown.
struct YapSearchQuery {
    let database: YapSearchDatabase
    let request: YapSearchRequest

    private struct Found {
        var ids: [Int64] = []
        var totals: [YapSearchSection: Int] = [:]
        var isCut = false
        /// The queries that found them, to say where the words are.
        var matches: [String] = []
    }

    func run() throws -> YapSearchResults {
        let isListing = request.onlyWhileLocked && request.text.allSatisfy(\.isWhitespace)
        let found = try isListing ? listing() : request.order == .best ? best() : newest()
        guard !found.ids.isEmpty else { return YapSearchResults(request: request) }
        let hits = try rows(found)
        return YapSearchResults(
            request: request, hits: found.ids.compactMap { hits[$0] }, totals: found.totals, isCut: found.isCut)
    }

    /// What a row has to be, whatever it says.
    private var wanted: String {
        "i.kind IN (" + request.kinds.map { String($0.rawValue) }.joined(separator: ",") + ")"
            + (request.onlyWhileLocked ? " AND i.captured_while_locked = 1" : "")
    }

    // MARK: Which Rows

    /// How many of a section are compared, the newest there are. Comparing is what takes long, and only
    /// a word that is nearly everywhere is found more often than this.
    static let compared = 200

    private func best() throws -> Found {
        guard let match = YapFTSQueryBuilder.match(for: request.text) else { return Found() }
        var found = Found(matches: [match])
        let sections = YapSearchSection.allCases.filter { section in request.kinds.contains { $0.section == section } }
        let names = YapSearchKind.allCases.map { "WHEN \($0.rawValue) THEN \($0.section.rawValue)" }.joined(separator: " ")
        // Without window functions, which take longer than everything else here together.
        let newest = sections.map { section in
            """
            SELECT * FROM (SELECT id, section, (SELECT count(*) FROM found WHERE section = \(section.rawValue)) AS total
                FROM found WHERE section = \(section.rawValue) ORDER BY at DESC LIMIT \(Self.compared))
            """
        }.joined(separator: "\nUNION ALL\n")
        var ids: [Int64] = []
        try database.run(
            """
            WITH found AS MATERIALIZED (
                SELECT i.rowid AS id, CASE i.kind \(names) END AS section, i.timestamp_epoch AS at
                FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
                WHERE search_fts MATCH ?1 AND \(wanted) AND (?2 IS NULL OR i.day_key = ?2)
            )
            \(newest)
            """, [.text(match), day]
        ) { row in
            ids.append(row.int(0))
            if let section = YapSearchSection(rawValue: Int(row.int(1))) { found.totals[section] = Int(row.int(2)) }
        }
        guard !ids.isEmpty else { return found }
        var taken: [Int64: Int] = [:]
        // What fits well and is old still comes before what is new and only just fits.
        try database.run(
            """
            SELECT i.rowid, CASE i.kind \(names) END AS section, bm25(search_fts, 3.0, 2.0, 1.0, 0.5)
                - 1.5 / (1.0 + max(0.0, (?1 - i.timestamp_epoch) / 604800.0)) AS score
            FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
            WHERE search_fts MATCH ?2 AND +search_fts.rowid IN (SELECT value FROM json_each(?3))
            ORDER BY section, score, i.timestamp_epoch DESC, i.rowid
            """, [.real(Date().timeIntervalSince1970), .text(match), Self.list(ids)]
        ) { row in
            let section = row.int(1)
            guard taken[section, default: 0] < request.limit else { return }
            taken[section, default: 0] += 1
            found.ids.append(row.int(0))
        }
        found.isCut = found.totals.values.contains { $0 > request.limit }
        return found
    }

    private static func list(_ ids: [Int64]) -> YapSearchDatabase.Value {
        .text("[" + ids.map(String.init).joined(separator: ",") + "]")
    }

    private func newest() throws -> Found {
        var found = Found()
        var rows: [Int64: Double] = [:]
        let match = YapFTSQueryBuilder.match(for: request.text)
        // One more than is shown, to know whether there are more.
        let limit = YapSearchDatabase.Value.int(Int64(request.limit + 1))
        if let match {
            found.matches.append(match)
            try database.run(
                """
                SELECT i.rowid, i.timestamp_epoch FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
                WHERE search_fts MATCH ?1 AND \(wanted) AND (?2 IS NULL OR i.day_key = ?2)
                ORDER BY i.timestamp_epoch DESC, i.rowid DESC LIMIT ?3
                """, [.text(match), day, limit]
            ) { rows[$0.int(0)] = $0.real(1) }
        }
        if match != nil, !request.trace.isEmpty,
           let during = YapTraceCoalescer.search(request.text.trimmingCharacters(in: .whitespacesAndNewlines), in: request.trace)
        {
            let spans = "[" + Self.merged(during.spans).map { "[\($0.lowerBound),\($0.upperBound)]" }.joined(separator: ",") + "]"
            let within = """
                \(wanted) AND (?2 IS NULL OR i.day_key = ?2) AND EXISTS (
                    SELECT 1 FROM json_each(?4) s
                    WHERE i.timestamp_epoch BETWEEN json_extract(s.value, '$[0]') AND json_extract(s.value, '$[1]'))
                ORDER BY i.timestamp_epoch DESC, i.rowid DESC LIMIT ?3
                """
            if let rest = YapFTSQueryBuilder.match(for: during.rest) {
                found.matches.append(rest)
                try database.run(
                    """
                    SELECT i.rowid, i.timestamp_epoch FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
                    WHERE search_fts MATCH ?1 AND \(within)
                    """, [.text(rest), day, limit, .text(spans)]
                ) { rows[$0.int(0)] = $0.real(1) }
            } else {
                // Only a place or an app was named: all that was said there.
                try database.run(
                    "SELECT i.rowid, i.timestamp_epoch FROM search_items i WHERE ?1 = '' AND \(within)",
                    [.text(""), day, limit, .text(spans)]
                ) { rows[$0.int(0)] = $0.real(1) }
            }
        }
        let sorted = rows.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key > $1.key }.map(\.key)
        found.isCut = sorted.count > request.limit
        found.ids = Array(sorted.prefix(request.limit))
        return found
    }

    /// All there are, newest first, with nothing to look for.
    private func listing() throws -> Found {
        var found = Found()
        try database.run(
            """
            SELECT i.rowid, i.kind FROM search_items i WHERE \(wanted) AND (?1 IS NULL OR i.day_key = ?1)
            ORDER BY i.timestamp_epoch DESC, i.rowid DESC
            """, [day]
        ) { row in
            if found.ids.count < request.limit { found.ids.append(row.int(0)) } else { found.isCut = true }
            if let kind = YapSearchKind(rawValue: Int(row.int(1))) { found.totals[kind.section, default: 0] += 1 }
        }
        return found
    }

    private var day: YapSearchDatabase.Value { request.day.map(YapSearchDatabase.Value.text) ?? .null }

    /// The same hour of work is in many spans.
    private static func merged(_ spans: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        spans.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { out, span in
            if let last = out.last, span.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
            } else {
                out.append(span)
            }
        }
    }

    // MARK: What They Say

    private func rows(_ found: Found) throws -> [Int64: YapSearchHit] {
        let ids = Self.list(found.ids)
        var marked: [Int64: (title: String, body: String)] = [:]
        for match in found.matches {
            // The plus keeps SQLite from starting the search again for each row.
            try database.run(
                """
                SELECT search_fts.rowid, highlight(search_fts, 0, char(2), char(3)),
                    snippet(search_fts, 2, char(2), char(3), '…', 18)
                FROM search_fts
                WHERE search_fts MATCH ?1 AND +search_fts.rowid IN (SELECT value FROM json_each(?2))
                """, [.text(match), ids]
            ) { row in
                if marked[row.int(0)] == nil { marked[row.int(0)] = (row.text(1), row.text(2)) }
            }
        }
        var hits: [Int64: YapSearchHit] = [:]
        try database.run(
            """
            SELECT rowid, uid, kind, session_id, item_id, day_key, timestamp_epoch, offset_seconds, is_from_mac,
                speaker, title, subtitle, substr(body, 1, 160), context, captured_while_locked
            FROM search_items WHERE rowid IN (SELECT value FROM json_each(?1))
            """, [ids]
        ) { row in
            guard let kind = YapSearchKind(rawValue: Int(row.int(2))) else { return }
            let marks = marked[row.int(0)]
            hits[row.int(0)] = YapSearchHit(
                uid: row.text(1), kind: kind, sessionID: row.optionalText(3), itemID: row.text(4), day: row.text(5),
                date: Date(timeIntervalSince1970: row.real(6)), offsetSeconds: row.real(7), isFromMac: row.int(8) != 0,
                speaker: YapSearchText.shown(row.text(9)), subtitle: YapSearchText.shown(row.text(11)), context: row.text(13),
                title: YapSnippetParser.parse(marks?.title ?? row.text(10)),
                body: YapSnippetParser.parse(marks?.body ?? row.text(12)), capturedWhileLocked: row.int(14) != 0)
        }
        return hits
    }
}
