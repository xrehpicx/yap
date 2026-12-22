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

/// The C calls the bridge files are made of. A folder is opened once, with no link anywhere on
/// the way to it, and everything after that is done by name in the open folder: a path could
/// lead somewhere else by then.
enum YapAppBridgeStorage {
    /// No file larger than this is read, and none is written.
    static let maxBytes = 2 * 1_024 * 1_024
    /// The kernel's number for `FileProtectionType.completeUnlessOpen`: closed to everyone while
    /// the iPhone is locked, Yap included. A store throws then.
    static let protectionClass: Int32 = 2

    /// The lock between threads. The one between processes is a lock on a file, and is taken
    /// inside this one.
    fileprivate static let threads = NSLock()

    /// A C call that gives -1 on failure, made again when a signal cut it short.
    @discardableResult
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

    /// `nil` when it fails for one of `reasons`.
    @discardableResult
    fileprivate static func call(unless reasons: POSIXErrorCode..., body: () -> Int32) throws -> Int32? {
        do { return try call(body) } catch let error as POSIXError where reasons.contains(error.code) { return nil }
    }

    /// The size of an open file. Throws when it is not a plain one.
    fileprivate static func size(of descriptor: Int32) throws -> Int {
        var info = stat()
        try call { fstat(descriptor, &info) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw YapAppBridgeStoreError.notAPlainFile }
        return Int(info.st_size)
    }

    // MARK: Folders

    /// The names on the way to a folder. The system's own two links are written out, because
    /// the paths it gives to apps begin with them; no other is allowed.
    private static func names(of folder: URL) throws -> [String] {
        var names = folder.absoluteURL.path.split(separator: "/").map(String.init).filter { $0 != "." }
        guard !names.contains("..") else { throw YapAppBridgeStoreError.notAPlainFile }
        if let first = names.first, first == "var" || first == "tmp" { names.insert("private", at: 0) }
        return names
    }

    /// Opens a folder of Yap's own, and makes it first when `creating`. `nil` when it is not
    /// there. Throws when any part of the path is a link, also one far above it.
    static func openFolder(_ url: URL, creating: Bool) throws -> Int32? {
        var there = try names(of: url)
        var missing: [String] = []
        while true {
            // The kernel looks at every part of the path (`_ANY`). Opening them one by one from
            // the top would do the same, but an app may not open the folders above its own.
            let path = "/" + there.joined(separator: "/")
            let opened = try call(unless: .ENOENT) { open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
            if let opened { return try makeFolders(missing.reversed(), in: opened) }
            guard creating, let last = there.popLast() else { return nil }
            missing.append(last)
        }
    }

    /// Goes down from an open folder, which it closes, making what is not there. `nil` when
    /// one was removed just after it was made.
    private static func makeFolders(_ names: [String], in top: Int32) throws -> Int32? {
        var folder = top
        for name in names {
            let parent = folder
            defer { close(parent) }
            // Another process may make it first: then that one is it. When the folder it goes in
            // is gone, neither call finds anything.
            try call(unless: .EEXIST, .ENOENT) { mkdirat(parent, name, 0o700) }
            guard let next = try call(unless: .ENOENT, body: {
                openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }) else { return nil }
            folder = next
        }
        return folder
    }

    /// Opens the file the lock is on, and makes it when it is not there. `nil` when the folder
    /// was removed in the meantime.
    ///
    /// Not with `O_CREAT` alone: when several processes make a file at the same moment, APFS
    /// tells some of them that it does not exist (ENOENT).
    static func openLock(_ name: String, in folder: Int32) throws -> Int32? {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        // Nobody deletes it, so the second time round it is there.
        for _ in 0..<10 {
            if let lock = try call(unless: .ENOENT, body: { openat(folder, name, flags) }) { return lock }
            if let lock = try call(unless: .EEXIST, .ENOENT, body: {
                openat(folder, name, flags | O_CREAT | O_EXCL, 0o600)
            }) { return lock }
        }
        return nil
    }

    // MARK: Files in an Open Folder

    /// `nil` when there is none. No more than one byte over `maxBytes` is read, and nothing of
    /// a file that is larger to begin with: it comes back empty and `isTooLarge`.
    fileprivate static func read(_ name: String, in folder: Int32) throws -> (data: Data, isTooLarge: Bool)? {
        guard let file = try call(unless: .ENOENT, body: {
            openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }) else { return nil }
        defer { close(file) }
        guard try size(of: file) <= maxBytes else { return (Data(), true) }
        let data = try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: maxBytes + 1) ?? Data()
        return (data, data.count > maxBytes)
    }

    /// Writes a file in one piece: a new one takes the place of the old when it is complete.
    fileprivate static func write(_ data: Data, to name: String, in folder: Int32) throws {
        // The same name each time, so one that was left behind does not stay. There is only one
        // writer: this is done under the lock.
        let draft = name + ".tmp"
        try remove(draft, in: folder)
        let file = try call { openat(folder, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        defer { close(file) }
        do {
            // Both before there is anything in it. A disk that knows neither is not an iPhone's.
            try call(unless: .ENOTSUP, .EINVAL, .ENOTTY) { fcntl(file, F_SETPROTECTIONCLASS, protectionClass) }
            let mark = try PropertyListSerialization.data(fromPropertyList: "com.apple.backupd", format: .binary, options: 0)
            try call(unless: .ENOTSUP) {
                mark.withUnsafeBytes { fsetxattr(file, notInBackups, $0.baseAddress, $0.count, 0, 0) }
            }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            try call { fsync(file) }
            try move(draft, to: name, in: folder)
        } catch {
            try? remove(draft, in: folder)
            throw error
        }
    }

    /// What `URLResourceValues.isExcludedFromBackup` sets, which only takes a path.
    private static let notInBackups = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Takes the place of what has the new name. Of a link, the link itself.
    fileprivate static func move(_ name: String, to other: String, in folder: Int32) throws {
        try call { renameat(folder, name, folder, other) }
    }

    /// Removes a file or a link, never what a link leads to. Does nothing when there is none.
    fileprivate static func remove(_ name: String, in folder: Int32) throws {
        try call(unless: .ENOENT) { unlinkat(folder, name, 0) }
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
        case list(Value, written: Data)
    }

    let url: URL
    var onDamage = Damage.setAside

    private var name: String { url.lastPathComponent }
    private var damagedName: String { name + ".damaged" }

    /// `nil` when there is no file. Throws when there is one that cannot be read right now
    /// (the iPhone is locked): it is not empty, and must not be replaced as if it were.
    func load() throws -> Value? {
        try locked { try list(in: $0) } ?? nil
    }

    /// Reads, changes and writes the list as one step. Nothing is written when `body`
    /// changed nothing, or throws. Throws when the change could not be kept.
    @discardableResult
    func update<Outcome>(default empty: Value, _ body: (inout Value) throws -> Outcome) throws -> Outcome {
        let outcome = try locked(creating: true) { folder in
            let before = try list(in: folder) ?? empty
            var value = before
            let outcome = try body(&value)
            if value != before { try save(value, in: folder) }
            return outcome
        }
        guard let outcome else { throw POSIXError(.ENOENT) }
        return outcome
    }

    func remove() throws {
        _ = try locked { folder in
            for file in [name, damagedName] { try YapAppBridgeStorage.remove(file, in: folder) }
        }
    }

    /// Goes on with what can be read, after a copy of the whole file was put aside. Does
    /// nothing when nothing is wrong with it.
    func recover(_ repair: (Value) -> Value) throws {
        _ = try locked { folder in
            switch try contents(in: folder) {
            case .nothing: return
            case .damaged: try setAside(in: folder)
            case .list(let value, let written):
                let repaired = repair(value)
                guard repaired != value else { return }
                // Written a second time and not moved: there must be a list at every moment.
                try YapAppBridgeStorage.write(written, to: damagedName, in: folder)
                try save(repaired, in: folder)
            }
        }
    }

    // MARK: Under the Lock

    /// Runs `body` with both locks held, and the folder open. `nil` when there is no folder.
    private func locked<Outcome>(creating: Bool = false, _ body: (Int32) throws -> Outcome) throws -> Outcome? {
        YapAppBridgeStorage.threads.lock()
        defer { YapAppBridgeStorage.threads.unlock() }
        // More than once only when the folder is removed while it is being opened.
        for _ in 0..<10 {
            guard let folder = try YapAppBridgeStorage.openFolder(url.deletingLastPathComponent(), creating: creating) else {
                if creating { continue }
                return nil
            }
            defer { close(folder) }
            guard let lock = try YapAppBridgeStorage.openLock(name + ".lock", in: folder) else { continue }
            defer { close(lock) }
            _ = try YapAppBridgeStorage.size(of: lock)
            try YapAppBridgeStorage.call { flock(lock, LOCK_EX) }
            defer { flock(lock, LOCK_UN) }
            return try body(folder)
        }
        throw POSIXError(.ENOENT)
    }

    private func list(in folder: Int32) throws -> Value? {
        switch try contents(in: folder) {
        case .nothing: return nil
        case .list(let value, _): return value
        case .damaged:
            guard onDamage == .setAside else { throw YapAppBridgeStoreError.needsRecovery }
            try setAside(in: folder)
            return nil
        }
    }

    private func setAside(in folder: Int32) throws {
        try YapAppBridgeStorage.move(name, to: damagedName, in: folder)
    }

    private func contents(in folder: Int32) throws -> Contents {
        guard let file = try YapAppBridgeStorage.read(name, in: folder) else { return .nothing }
        guard !file.isTooLarge, let value = try? JSONDecoder().decode(Value.self, from: file.data) else { return .damaged }
        return .list(value, written: file.data)
    }

    private func save(_ value: Value, in folder: Int32) throws {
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
        try YapAppBridgeStorage.write(data, to: name, in: folder)
    }
}

/// Reads an array entry by entry: one bad entry, or one from a newer Yap, does not cost the list.
enum YapBoundedList {
    private struct Anything: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// Every entry that can be read, and how many cannot. All are looked at, so none is lost
    /// without being counted. Throws for a list of more than `longest`, before any of it is
    /// looked at: it is none of Yap's.
    static func read<Element: Decodable>(
        _ type: Element.Type, from decoder: Decoder, longest: Int
    ) throws -> (elements: [Element], unreadable: Int) {
        var container = try decoder.unkeyedContainer()
        guard let count = container.count, count <= longest else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Too many entries")
        }
        var elements: [Element] = []
        var unreadable = 0
        while !container.isAtEnd {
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
