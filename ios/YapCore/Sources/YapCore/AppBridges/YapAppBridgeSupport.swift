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

public enum YapAppBridgeStoreError: Error, Equatable, Sendable {
    /// Part of the file cannot be read, and going on without it could do harm. It stays as it
    /// is until the user says to go on.
    case needsRecovery
    /// A link, a folder or a device where a file or folder of Yap's own should be.
    case notAPlainFile
}

/// What a bridge file holds: a list, oldest first, that can do without its oldest entries.
protocol YapAppBridgeList: Codable, Equatable, Sendable {
    var count: Int { get }
    mutating func forgetOldest(_ count: Int)
}

enum YapAppBridgeStorage {
    /// No file larger than this is read, and none is written.
    static let maxBytes = 2 * 1_024 * 1_024
    /// In one piece, and closed to everyone while the iPhone is locked, Yap included: a store
    /// throws then.
    static let writing: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]

    /// The lock between threads. The one between processes is a lock on a file, and is taken
    /// inside this one.
    fileprivate static let threads = NSLock()

    /// A C call that gives -1 on failure, made again when a signal cut it short.
    fileprivate static func call(_ body: () -> Int32) throws -> Int32 {
        while true {
            let result = body()
            if result >= 0 { return result }
            switch errno {
            case EINTR: continue
            // What `O_NOFOLLOW` and `O_DIRECTORY` say of a link.
            case ELOOP, ENOTDIR: throw YapAppBridgeStoreError.notAPlainFile
            default: throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// `nil` when there is nothing by that name.
    fileprivate static func openIfThere(_ body: () -> Int32) throws -> Int32? {
        do { return try call(body) } catch let error as POSIXError where error.code == .ENOENT { return nil }
    }

    /// The size of an open file. Throws when it is not a plain one.
    fileprivate static func size(of descriptor: Int32) throws -> Int {
        var info = stat()
        _ = try call { fstat(descriptor, &info) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw YapAppBridgeStoreError.notAPlainFile }
        return Int(info.st_size)
    }
}

/// A small list kept as JSON, left out of backups, so it stays on this iPhone.
///
/// The app, its intents and its extensions may all have a store on the same file. Everything
/// done with it is done under two locks, one between threads and one between processes, so none
/// writes over what another has just written. The second is on a file next to the list, which
/// is never deleted: whoever waits for it must be waiting for the same file.
struct YapAppBridgeFile<Value: YapAppBridgeList>: Sendable {
    /// What becomes of a file that is not a list, or is too large to be one of Yap's.
    enum Damage: Sendable {
        /// It is kept under another name and the list starts anew.
        case setAside
        /// It stays, and nothing works until `recover`: starting anew would do harm.
        case refuse
    }

    private enum Contents {
        case nothing, damaged
        case list(Value)
    }

    let url: URL
    var onDamage = Damage.setAside

    private var damagedURL: URL {
        url.appendingPathExtension("damaged")
    }

    /// `nil` when there is no file. Throws when there is one that cannot be read right now
    /// (the iPhone is locked): it is not empty, and must not be replaced as if it were.
    func load() throws -> Value? {
        try locked { try list(in: $0) } ?? nil
    }

    /// Reads, changes and writes the list as one step. Nothing is written when `body`
    /// changed nothing, or throws. Throws when the change could not be kept.
    @discardableResult
    func update<Outcome>(default empty: Value, _ body: (inout Value) throws -> Outcome) throws -> Outcome {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outcome = try locked { folder in
            let before = try list(in: folder) ?? empty
            var value = before
            let outcome = try body(&value)
            if value != before { try save(value) }
            return outcome
        }
        guard let outcome else { throw POSIXError(.ENOENT) }
        return outcome
    }

    func remove() throws {
        _ = try locked { _ in
            for file in [url, damagedURL] where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Goes on with what can be read, after a copy of the whole file was put aside. Does
    /// nothing when nothing is wrong with it.
    func recover(_ repair: (Value) -> Value) throws {
        _ = try locked { folder in
            switch try contents(in: folder) {
            case .nothing: return
            case .damaged: try setAside()
            case .list(let value):
                let repaired = repair(value)
                guard repaired != value else { return }
                // Written a second time and not moved: there must be a list at every moment.
                try Data(contentsOf: url).write(to: damagedURL, options: YapAppBridgeStorage.writing)
                try save(repaired)
            }
        }
    }

    // MARK: Under the Lock

    /// Runs `body` with both locks held, and the folder open. `nil` when there is no folder.
    private func locked<Outcome>(_ body: (Int32) throws -> Outcome) throws -> Outcome? {
        YapAppBridgeStorage.threads.lock()
        defer { YapAppBridgeStorage.threads.unlock() }
        let path = url.deletingLastPathComponent().path
        guard let folder = try YapAppBridgeStorage.openIfThere({
            open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }) else { return nil }
        defer { close(folder) }
        // Opened in the folder that was just looked at, whatever its path leads to by now.
        let lock = try YapAppBridgeStorage.call {
            openat(folder, url.lastPathComponent + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        }
        defer { close(lock) }
        _ = try YapAppBridgeStorage.size(of: lock)
        _ = try YapAppBridgeStorage.call { flock(lock, LOCK_EX) }
        defer { flock(lock, LOCK_UN) }
        return try body(folder)
    }

    private func list(in folder: Int32) throws -> Value? {
        switch try contents(in: folder) {
        case .nothing: return nil
        case .list(let value): return value
        case .damaged:
            guard onDamage == .setAside else { throw YapAppBridgeStoreError.needsRecovery }
            try setAside()
            return nil
        }
    }

    private func setAside() throws {
        try? FileManager.default.removeItem(at: damagedURL)
        try FileManager.default.moveItem(at: url, to: damagedURL)
    }

    private func contents(in folder: Int32) throws -> Contents {
        guard let file = try YapAppBridgeStorage.openIfThere({
            openat(folder, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }) else { return .nothing }
        defer { close(file) }
        let limit = YapAppBridgeStorage.maxBytes
        // The size first: a file that is too large is not read at all.
        guard try YapAppBridgeStorage.size(of: file) <= limit else { return .damaged }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, let value = try? JSONDecoder().decode(Value.self, from: data) else { return .damaged }
        return .list(value)
    }

    private func save(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var value = value
        var data = try encoder.encode(value)
        // Yap must be able to read what it writes, so the oldest go until it fits.
        while data.count > YapAppBridgeStorage.maxBytes {
            guard value.count > 1 else { throw POSIXError(.EFBIG) }
            value.forgetOldest(max(1, value.count / 20))
            data = try encoder.encode(value)
        }
        try data.write(to: url, options: YapAppBridgeStorage.writing)
        // An atomic write makes a new file, so this is said again each time.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
    }
}

/// Reads an array entry by entry: one bad entry, or one from a newer Yap, does not cost the list.
enum YapBoundedList {
    private struct Anything: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// The last `limit` entries, and how many of them could not be read. Throws for a list
    /// many times too long, before any of it is looked at: it is none of Yap's.
    static func read<Element: Decodable>(
        _ type: Element.Type, from decoder: Decoder, limit: Int
    ) throws -> (elements: [Element], unreadable: Int) {
        var container = try decoder.unkeyedContainer()
        let count = container.count ?? 0
        guard count <= limit * 4 else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Too many entries")
        }
        for _ in 0..<max(0, count - limit) { _ = try container.decode(Anything.self) }
        var elements: [Element] = []
        var unreadable = 0
        while !container.isAtEnd, elements.count + unreadable < limit {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                _ = try container.decode(Anything.self)
                unreadable += 1
            }
        }
        return (elements, unreadable)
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
    /// No link that is longer is read or kept.
    static let linkLimit = 8_192

    /// `text` cut to a size that is safe to work on, before anything else is done with it. One
    /// character can be made of any number of parts, so the parts are counted: eight for each
    /// character of `limit`. Space in front does not count.
    static func bounded(_ text: String, limit: Int) -> String {
        let parts = limit * 8
        guard text.utf8.count > parts else { return text }
        let start = text.unicodeScalars.drop { $0.properties.isWhitespace }
        return String(String.UnicodeScalarView(start.prefix(parts)))
    }

    /// `bounded`, and no more than `limit` characters.
    static func input(_ text: String, limit: Int) -> String {
        String(bounded(text, limit: limit).prefix(limit))
    }

    /// One line, single spaces, nothing unprintable.
    static func flat(_ text: String) -> String {
        text.split { $0.isWhitespace || $0.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) }
            .joined(separator: " ")
    }

    /// `flat` and at most `limit` characters, or `nil` when there is nothing left.
    static func line(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let line = capped(flat(bounded(text, limit: limit)), at: limit)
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
