import Foundation

// What the app bridges share: the link to a moment, the file a private list is kept in,
// and two small text helpers. Foundation only, like everything in this folder: the
// frameworks (EventKit, Contacts, MediaPlayer, MapKit, App Intents) are the app's side.

// MARK: - The Link to a Moment

/// `yap://moment/<id>`: the only thing a bridge puts into another app to lead back to Yap.
///
/// An id and nothing else. Links are kept, synced and logged by the apps they are given to,
/// so none carries a title, a word that was said, or a name. Built from the id each time it
/// is needed, so there is no place for anything else to get in.
public enum YapMomentDeepLink {
    public static let scheme = "yap"
    public static let host = "moment"

    public static func url(for momentID: UUID) -> URL {
        // A scheme, a host and a UUID always make a URL.
        URL(string: "\(scheme)://\(host)/\(momentID.uuidString)")!
    }

    /// The moment a link names. `nil` for any other link, and for one with something added.
    public static func momentID(from url: URL) -> UUID? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme, parts.host?.lowercased() == host,
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.port == nil,
              parts.path.hasPrefix("/") else { return nil }
        return UUID(uuidString: String(parts.path.dropFirst()))
    }
}

// MARK: - A Private List on Disk

/// Two stores on one file (the app and an intent, say) must not write over each other, so
/// every read and write of a bridge file in this process goes through one lock.
private let bridgeFileLock = NSLock()

/// A small list kept as JSON: written in one piece, encrypted until the iPhone is first
/// unlocked, and left out of backups, so it stays on this iPhone.
struct YapAppBridgeFile<Value: Codable & Equatable>: Sendable {
    let url: URL

    /// What a file that is not JSON any more is kept as, so it is not simply written over.
    private var damagedURL: URL {
        url.appendingPathExtension("damaged")
    }

    /// `nil` when there is no file. Throws when there is one that cannot be read right now
    /// (before the first unlock): it is not empty, and must not be replaced as if it were.
    func load() throws -> Value? {
        bridgeFileLock.lock()
        defer { bridgeFileLock.unlock() }
        return try loadUnlocked()
    }

    /// Reads, changes and writes the list as one step. Nothing is written when `body`
    /// changed nothing. Throws when the change could not be kept.
    @discardableResult
    func update<Outcome>(default empty: Value, _ body: (inout Value) -> Outcome) throws -> Outcome {
        bridgeFileLock.lock()
        defer { bridgeFileLock.unlock() }
        let before = try loadUnlocked()
        var value = before ?? empty
        let outcome = body(&value)
        if value != before ?? empty {
            try saveUnlocked(value)
        }
        return outcome
    }

    func remove() throws {
        bridgeFileLock.lock()
        defer { bridgeFileLock.unlock() }
        for file in [url, damagedURL] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func loadUnlocked() throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if let value = try? JSONDecoder().decode(Value.self, from: data) { return value }
        try? FileManager.default.removeItem(at: damagedURL)
        try FileManager.default.moveItem(at: url, to: damagedURL)
        return nil
    }

    private func saveUnlocked(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // An atomic write makes a new file, so this is said again each time.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
    }
}

/// An array that drops the entries it cannot read and keeps the rest: one bad entry, or one
/// from a newer Yap, does not cost the list.
struct YapLossyList<Element: Codable>: Codable {
    var elements: [Element]

    init(_ elements: [Element]) {
        self.elements = elements
    }

    private struct Anything: Decodable {
        init(from decoder: Decoder) throws {}
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var read: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                read.append(element)
            } else {
                _ = try container.decode(Anything.self)
            }
        }
        elements = read
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        for element in elements { try container.encode(element) }
    }
}

// MARK: - Text

/// A regular expression written in the source, matched without regard to case.
struct YapBridgePattern: @unchecked Sendable {
    struct Match {
        var range: NSRange
        /// Group 0 is the whole match. `nil` for a group that took no part in it.
        var groups: [String?]

        subscript(_ index: Int) -> String? {
            groups[index]
        }
    }

    // Immutable, and documented as safe to use from several threads.
    private let regex: NSRegularExpression

    init(_ pattern: String) {
        // Every pattern is a constant, and each is run by a test.
        regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    func all(in text: String) -> [Match] {
        let whole = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: whole.length)).map { match in
            Match(range: match.range, groups: (0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : whole.substring(with: range)
            })
        }
    }

    func first(in text: String) -> Match? {
        let whole = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: whole.length)) else {
            return nil
        }
        return Match(range: match.range, groups: (0..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            return range.location == NSNotFound ? nil : whole.substring(with: range)
        })
    }

    func matches(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    func replacing(in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template
        )
    }
}

enum YapBridgeText {
    /// One line, single spaces, nothing unprintable.
    static func flat(_ text: String) -> String {
        text.split { $0.isWhitespace || $0.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) }
            .joined(separator: " ")
    }

    /// `flat`, or `nil` when there is nothing left.
    static func line(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let line = capped(flat(text), at: limit)
        return line.isEmpty ? nil : line
    }

    /// At most `limit` characters, cut between words where there is one to cut at.
    static func capped(_ text: String, at limit: Int) -> String {
        guard text.count > limit else { return text }
        guard limit > 1 else { return String(text.prefix(max(0, limit))) }
        var kept = String(text.prefix(limit - 1))
        let next = text[text.index(text.startIndex, offsetBy: limit - 1)]
        if !next.isWhitespace, let space = kept.lastIndex(where: \.isWhitespace),
           kept.distance(from: kept.startIndex, to: space) > limit / 2 {
            kept = String(kept[..<space])
        }
        return kept.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:-"))) + "…"
    }

    /// A capital at the front, unless the first word has its own ("iPhone", "eSIM").
    static func capitalized(_ text: String) -> String {
        guard let first = text.first, first.isLowercase,
              let word = text.split(separator: " ").first, !word.contains(where: \.isUppercase) else { return text }
        return first.uppercased() + text.dropFirst()
    }

    private static let sentenceEnd = YapBridgePattern(
        #"(?<!\b[ap]\.m)(?<!\b(?:dr|mr|mrs|ms|st|vs|prof|jr|sr))(?:[.!?]+["”’)]*)\s+|\n+"#
    )

    /// The sentences of `text`, each with the mark it ends in. "2 p.m. with Dr. Shah" is one.
    static func sentences(_ text: String) -> [String] {
        let whole = text as NSString
        var out: [String] = []
        var start = 0
        for match in sentenceEnd.all(in: text) {
            let end = match.range.location + match.range.length
            out.append(whole.substring(with: NSRange(location: start, length: end - start)))
            start = end
        }
        out.append(whole.substring(from: start))
        return out.map(flat).filter { $0.contains { $0.isLetter || $0.isNumber } }
    }
}
