import Foundation

/// The files of the covers Yap composes for meetings: who may write one, and when it is
/// too late to.
///
/// Each cover is two files named after its meeting: `<meeting>.jpg`, the picture, and
/// `<meeting>.sig`, one line that says which picture it is. Drawing a cover takes a
/// moment and is done somewhere else. This is what makes sure that a cover whose meeting
/// was deleted in that moment is never written, and never put back:
///
/// - every meeting has a `Token`, and `remove` makes every token taken before it out of
///   date, at once and without waiting for anything;
/// - whoever wants a cover takes the token when it decides to (`token(for:)`), not when
///   the drawing gets its turn. A cover decided on before the meeting was deleted is too
///   late however long it took to get here;
/// - a cover is written only while the token it was asked for under still holds. The look
///   at the token and everything that touches the disk for it, from making the directory to
///   the last file, are one step that `remove` waits for: once a removal has returned, not
///   a byte of a cover asked for before it reaches the disk, under any name;
/// - a drawing that is still waiting its turn when its meeting goes never starts.
///
/// A cover asked for after a removal has a new token, and is drawn and kept.
///
/// `remove` is called on the main thread, so what it can wait for is small: one picture of
/// at most `maxPictureBytes` or so being written, or the removal of one cover. The picture
/// is drawn before that, and is written under another name in the same directory: if it
/// cannot be put in place with a rename there is no cover. The directory is gone through
/// with nothing held at all.
///
/// The directory never holds more than `maxImages` covers or `maxBytes` once a cover has
/// been made. The covers named to `keep` are the last ones to go: whoever composes covers
/// unasked names the ones it wants there, and names no more than there is room for, so that
/// none of them is found missing and composed again (`YapMeetingCoverSchedule`).
public actor YapMeetingCoverFiles {
    public static let directoryName = "meeting-covers"
    /// The same room the Mac's covers have (`YapArtworkCache`).
    public static let maxImages = 96
    public static let maxBytes = 48 * 1024 * 1024
    /// What a picture should take at most, so that `maxImages` of them fit in `maxBytes` with
    /// their lines, and the ones kept hold of never push each other out.
    public static let maxPictureBytes = maxBytes / maxImages - 1024
    /// How many covers of meetings `keep` holds on to at most, and how many of days
    /// `keep(days:)` does. Together they fit, so none of them ever makes room for another.
    public static let maxKept = 80
    public static let maxKeptDays = maxImages - maxKept
    /// What a picture is called until it is put in place: `<meeting>-<uuid>.part`, next
    /// to where it goes, so putting it there never crosses a volume.
    static let stagedExtension = "part"
    /// How long a picture can be on its way in. One found older than this was left by a
    /// run that ended before it got there, and is cleared out.
    static let stagedLifetime: TimeInterval = 600

    public nonisolated let directory: URL
    private nonisolated let imageLimit: Int
    private nonisolated let byteLimit: Int
    private nonisolated let ledger = Ledger()
    /// Held while the files of one cover are written or removed, so the two never overlap.
    /// Never held while the directory is read, or a picture drawn.
    private nonisolated let disk = NSLock()
    /// For the tests: called when the directory has been read and before anything is
    /// removed from it.
    private nonisolated let pruneScanned: (@Sendable () -> Void)?
    /// For the tests: called when a cover is drawn and about to be written, with nothing held.
    private nonisolated let willWrite: (@Sendable () -> Void)?
    /// Writes a picture under the name it has until it is put in place.
    private nonisolated let stage: @Sendable (Data, URL) throws -> Void
    /// Puts a written picture in place: `rename`, except in the tests. Zero when it did.
    private nonisolated let place: @Sendable (String, String) -> Int32
    private var flights: [String: Flight] = [:]
    /// The cover being drawn, or the last one that was. One at a time, in the order they
    /// were asked for: a list of forty meetings is not forty megapixel canvases at once,
    /// and of two covers for one meeting the one asked for last is the one that stays.
    private var lastFlight: Task<URL?, Never>?
    private var flightCount = 0

    /// What a meeting's covers are made under. Out of date once the meeting's cover has
    /// been removed.
    public struct Token: Equatable, Sendable {
        let epoch: Int
        let generation: Int
    }

    private struct Flight {
        var number: Int
        var name: String
        var token: Token
        var task: Task<URL?, Never>
    }

    /// What is read without waiting for the actor: each meeting's token, and which
    /// picture its file is. Its lock is never held while a file is touched.
    private final class Ledger: @unchecked Sendable {
        private let lock = NSLock()
        private var epoch = 0
        private var generations: [String: Int] = [:]
        private var records: [String: String?] = [:]
        private var kept: [String] = []
        private var keptDays: [String] = []

        func keep(_ names: [String]) {
            lock.withLock { kept = names }
        }

        func keepDays(_ names: [String]) {
            lock.withLock { keptDays = names }
        }

        /// The most wanted first: the meetings and moments, then the days.
        func keptNames() -> [String] {
            lock.withLock { kept + keptDays }
        }

        func token(_ name: String) -> Token {
            lock.withLock { Token(epoch: epoch, generation: generations[name] ?? 0) }
        }

        private func holds(_ token: Token, _ name: String) -> Bool {
            token.epoch == epoch && token.generation == (generations[name] ?? 0)
        }

        func isCurrent(_ token: Token, _ name: String) -> Bool {
            lock.withLock { holds(token, name) }
        }

        func ifCurrent(_ token: Token, _ name: String, _ body: () -> Void) -> Bool {
            lock.withLock {
                guard holds(token, name) else { return false }
                body()
                return true
            }
        }

        /// What is known of a meeting's cover, read from disk the first time. The
        /// reading is done with nothing held: whoever removes a cover does not wait
        /// for it.
        func record(_ name: String, read: () -> String?) -> String? {
            let (known, readAt) = lock.withLock { (records[name], epoch) }
            if let known { return known }
            let found = read()
            return lock.withLock {
                // Written or removed while it was read: that is what is true now.
                if let known = records[name] { return known }
                // Every cover was removed meanwhile, the one that was read among them.
                guard epoch == readAt else { return nil }
                records[name] = .some(found)
                return found
            }
        }

        /// Notes which picture the file is now. Not for a cover that has been removed
        /// since `token`.
        func setRecord(_ record: String, _ name: String, under token: Token) {
            lock.withLock {
                if holds(token, name) { records[name] = .some(record) }
            }
        }

        func forgetRecord(_ name: String) {
            lock.withLock { records[name] = .some(nil) }
        }

        /// The meeting's cover is gone: whatever was started for it is too late, and it
        /// is known to have none.
        func invalidate(_ name: String) {
            lock.withLock {
                generations[name] = (generations[name] ?? 0) + 1
                records[name] = .some(nil)
            }
        }

        func invalidateAll() {
            lock.withLock {
                epoch += 1
                generations.removeAll()
                records.removeAll()
            }
        }
    }

    public init(directory: URL) {
        self.directory = directory
        imageLimit = Self.maxImages
        byteLimit = Self.maxBytes
        pruneScanned = nil
        willWrite = nil
        stage = { try $0.write(to: $1) }
        place = { rename($0, $1) }
    }

    /// For the tests: a directory with less room, a look at the pruning and at the writing,
    /// and a picture that cannot be put in place.
    init(
        directory: URL,
        maxImages: Int = YapMeetingCoverFiles.maxImages,
        maxBytes: Int = YapMeetingCoverFiles.maxBytes,
        pruneScanned: (@Sendable () -> Void)? = nil,
        willWrite: (@Sendable () -> Void)? = nil,
        stage: (@Sendable (Data, URL) throws -> Void)? = nil,
        place: (@Sendable (String, String) -> Int32)? = nil
    ) {
        self.directory = directory
        imageLimit = max(1, maxImages)
        byteLimit = max(1, maxBytes)
        self.pruneScanned = pruneScanned
        self.willWrite = willWrite
        self.stage = stage ?? { try $0.write(to: $1) }
        self.place = place ?? { rename($0, $1) }
    }

    // MARK: - Names

    /// The file name a meeting's cover goes under. A meeting recorded here is
    /// `iphone-<uuid>`, which is a file name already; an id with anything else in it is
    /// named by its hash, so no id ever becomes a path. A file name is its own file name.
    public nonisolated static func fileName(for meetingID: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        if !meetingID.isEmpty, meetingID.count <= 80, meetingID.allSatisfy(allowed.contains) {
            return meetingID
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in meetingID.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "m-" + String(hash, radix: 16)
    }

    public nonisolated func coverURL(for meetingID: String) -> URL {
        directory.appendingPathComponent(Self.fileName(for: meetingID) + ".jpg", isDirectory: false)
    }

    public nonisolated func recordURL(for meetingID: String) -> URL {
        directory.appendingPathComponent(Self.fileName(for: meetingID) + ".sig", isDirectory: false)
    }

    // MARK: - Reading

    /// The line that says which picture a meeting's cover is, or `nil` when it has no
    /// cover. Read from disk once and remembered.
    public nonisolated func record(for meetingID: String) -> String? {
        ledger.record(Self.fileName(for: meetingID)) {
            guard FileManager.default.fileExists(atPath: coverURL(for: meetingID).path),
                  let data = try? Data(contentsOf: recordURL(for: meetingID)), data.count <= 128,
                  let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
            return text
        }
    }

    // MARK: - Still Wanted

    /// Taken when something is to be made from a meeting's cover (the cover itself, or a
    /// decoded copy of it), and looked at again before what was made is kept.
    public nonisolated func token(for meetingID: String) -> Token {
        ledger.token(Self.fileName(for: meetingID))
    }

    public nonisolated func isCurrent(_ token: Token, for meetingID: String) -> Bool {
        ledger.isCurrent(token, Self.fileName(for: meetingID))
    }

    /// Runs `keep` only if the meeting's cover has not been removed since `token` was
    /// taken; a removal that comes while `keep` runs counts as coming after it. `keep`
    /// must be short, and must not ask this for anything.
    @discardableResult
    public nonisolated func ifCurrent(_ token: Token, for meetingID: String, _ keep: () -> Void) -> Bool {
        ledger.ifCurrent(token, Self.fileName(for: meetingID), keep)
    }

    // MARK: - Writing

    /// Draws a meeting's cover and keeps it, and returns where it is. `nil` when it could
    /// not be drawn or saved, or when the meeting's cover was removed after `token` was
    /// taken: then nothing was written.
    ///
    /// - Parameters:
    ///   - signature: which picture this is. Several asking for the same one share one
    ///     drawing of it.
    ///   - record: the line kept next to the picture.
    ///   - token: taken when the cover was decided on. Without one, it is decided on now.
    ///   - draw: the picture's bytes. Run off this actor; `Task.isCancelled` is true in
    ///     it once the cover is no longer wanted.
    public func make(
        meetingID: String,
        signature: String,
        record: String,
        token given: Token? = nil,
        draw: @escaping @Sendable () async -> Data?
    ) async -> URL? {
        let name = Self.fileName(for: meetingID)
        let token = given ?? ledger.token(name)
        guard ledger.isCurrent(token, name) else { return nil }
        let key = "\(name)|\(signature)"
        // A drawing started before a removal is not this cover's, though it has its name.
        if let running = flights[key], running.token == token {
            return await running.task.value
        }
        let before = lastFlight
        flightCount += 1
        let number = flightCount
        let task = Task<URL?, Never> {
            // The one before is drawn, and written, first.
            _ = await before?.value
            return await self.compose(name: name, token: token, record: record, draw: draw)
        }
        flights[key] = Flight(number: number, name: name, token: token, task: task)
        lastFlight = task
        let made = await task.value
        // Only its own entry: after a removal there may be a newer drawing under the key.
        if flights[key]?.number == number {
            flights[key] = nil
        }
        return made
    }

    private func compose(
        name: String,
        token: Token,
        record: String,
        draw: @escaping @Sendable () async -> Data?
    ) async -> URL? {
        // Removed while this waited its turn: it is not drawn at all.
        guard !Task.isCancelled, ledger.isCurrent(token, name) else { return nil }
        let drawing = Task.detached(priority: .utility) { await draw() }
        let data = await withTaskCancellationHandler {
            await drawing.value
        } onCancel: {
            drawing.cancel()
        }
        guard let data, let url = write(data, record: record, name: name, token: token) else { return nil }
        prune(keeping: name)
        return url
    }

    /// Writes a cover's two files, unless its meeting's cover was removed after `token`
    /// was taken. `remove` waits for this, and this for `remove`: a cover is either written
    /// and then removed, or nothing of it is written, not the directory either.
    private nonisolated func write(_ data: Data, record: String, name: String, token: Token) -> URL? {
        // One that has no room at all would have to go again at once.
        guard data.count <= byteLimit else { return nil }
        willWrite?()
        return disk.withLock {
            // Before anything is on disk. A look at the token before `disk` was held would say
            // nothing: a removal can come in between, and has then gone through already.
            guard ledger.isCurrent(token, name) else { return nil }
            let fileManager = FileManager.default
            // Written under another name first, in the directory it is for: putting it in
            // place is then a rename within one volume, and nobody reads half a picture. One
            // that cannot be written there, or cannot be put in place, is no cover.
            let staged = directory.appendingPathComponent(
                "\(name)-\(UUID().uuidString).\(Self.stagedExtension)", isDirectory: false
            )
            // Whatever comes of it: in place it is no longer under this name.
            defer { try? fileManager.removeItem(at: staged) }
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                try stage(data, staged)
            } catch {
                return nil
            }
            let url = directory.appendingPathComponent(name + ".jpg", isDirectory: false)
            let line = directory.appendingPathComponent(name + ".sig", isDirectory: false)
            // Over the cover that was there, in one step. If that fails, the cover that
            // was there is still the cover.
            guard place(staged.path, url.path) == 0 else { return nil }
            do {
                try Data(record.utf8).write(to: line, options: .atomic)
            } catch {
                // The new picture next to the old one's line would be told wrong.
                try? fileManager.removeItem(at: url)
                try? fileManager.removeItem(at: line)
                ledger.forgetRecord(name)
                return nil
            }
            ledger.setRecord(record, name, under: token)
            return url
        }
    }

    // MARK: - Kept

    /// The covers that are the last to make room, the most wanted first: the ones composed
    /// unasked. This takes the place of what was named before. No more than `maxKept` of
    /// them are held on to.
    public nonisolated func keep(_ meetingIDs: [String]) {
        ledger.keep(meetingIDs.prefix(Self.maxKept).map(Self.fileName(for:)))
    }

    /// The same for the covers of days, beside the ones of meetings: no more than
    /// `maxKeptDays`.
    public nonisolated func keep(days ids: [String]) {
        ledger.keepDays(ids.prefix(Self.maxKeptDays).map(Self.fileName(for:)))
    }

    // MARK: - Removing

    /// The meeting was deleted: its cover goes with it, now, and one that was asked for
    /// before this is never written, wherever its drawing has got to.
    public nonisolated func remove(meetingID: String) {
        let name = Self.fileName(for: meetingID)
        disk.withLock {
            // The files first, then the token: whoever takes a token after this finds
            // no file to read, and whoever took one before it is too late.
            try? FileManager.default.removeItem(at: coverURL(for: meetingID))
            try? FileManager.default.removeItem(at: recordURL(for: meetingID))
            ledger.invalidate(name)
        }
        // What is being drawn for it need not be finished. Nothing depends on this
        // getting there in time: the token is what keeps a late cover out.
        Task { await self.cancelStaleFlights() }
    }

    public nonisolated func removeAll() {
        disk.withLock {
            try? FileManager.default.removeItem(at: directory)
            ledger.invalidateAll()
        }
        Task { await self.cancelStaleFlights() }
    }

    private func cancelStaleFlights() {
        for (key, flight) in flights where !ledger.isCurrent(flight.token, flight.name) {
            flight.task.cancel()
            flights[key] = nil
        }
    }

    /// The drawings asked for and not finished yet.
    public func pendingCount() -> Int {
        flights.count
    }

    /// How many covers are on disk.
    public nonisolated func count() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.filter { $0.hasSuffix(".jpg") }.count
    }

    /// Removes covers until at most `maxImages` and `maxBytes` are left, whichever they are.
    /// The one that was just made has the first place, then the ones named to `keep`, the
    /// most wanted first, and then the others, the ones made last first.
    ///
    /// The directory is read with nothing held: `remove` never waits for that. Each
    /// cover that goes is removed in a step of its own.
    private nonisolated func prune(keeping made: String) {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        var covers: [(name: String, used: Date, bytes: Int)] = []
        var lines: [String: Int] = [:]
        var strays: [URL] = []
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            switch file.pathExtension {
            case "jpg":
                let values = try? file.resourceValues(forKeys: Set(keys))
                covers.append((name, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0))
            case "sig":
                lines[name] = (try? file.resourceValues(forKeys: Set(keys)))?.fileSize ?? 0
                // A signature with no picture says nothing. Looked at again when it goes.
                strays.append(file)
            case Self.stagedExtension:
                // A picture on its way in, unless it has been for too long.
                let written = (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
                if written < Date(timeIntervalSinceNow: -Self.stagedLifetime) {
                    strays.append(file)
                }
            default:
                // Nothing but covers belongs here.
                strays.append(file)
            }
        }
        pruneScanned?()
        for stray in strays {
            let name = stray.deletingPathExtension().lastPathComponent
            disk.withLock {
                if stray.pathExtension != "sig"
                    || !fileManager.fileExists(atPath: directory.appendingPathComponent(name + ".jpg").path) {
                    try? fileManager.removeItem(at: stray)
                }
            }
        }
        // A cover is its picture and its line.
        for index in covers.indices { covers[index].bytes += lines[covers[index].name] ?? 0 }
        guard covers.count > imageLimit || covers.reduce(0, { $0 + $1.bytes }) > byteLimit else { return }
        let rank = Dictionary(
            ([made] + ledger.keptNames()).enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first }
        )
        // A picture that takes more than its share, from a build that let it, is held on to no
        // longer: it goes before the others do, and is composed again smaller. The ones that
        // stay in their share all fit, so none of them goes, is missed, and comes back.
        func place(_ cover: (name: String, used: Date, bytes: Int)) -> Int {
            cover.name == made || cover.bytes <= Self.maxPictureBytes + 1024 ? rank[cover.name] ?? .max : .max
        }
        covers.sort {
            let (first, second) = (place($0), place($1))
            return first != second ? first < second : $0.used > $1.used
        }
        var count = 0
        var bytes = 0
        for cover in covers {
            if count < imageLimit && bytes + cover.bytes <= byteLimit {
                count += 1
                bytes += cover.bytes
            } else {
                disk.withLock {
                    try? fileManager.removeItem(at: directory.appendingPathComponent(cover.name + ".jpg"))
                    try? fileManager.removeItem(at: directory.appendingPathComponent(cover.name + ".sig"))
                    ledger.forgetRecord(cover.name)
                }
            }
        }
    }
}

/// Which meetings get a cover composed without anybody asking for it.
///
/// Not all of them. There is room for `YapMeetingCoverFiles.maxImages` covers, and a
/// library can hold more meetings than that: composing a cover for every meeting that
/// has none would push out the cover composed a moment ago, find that one missing, and
/// compose it again, for as long as the app runs. So covers are composed for
///
/// - the newest `newestLimit` meetings that take one, which is what a list shows first;
/// - the meetings whose page was opened, the last `openedLimit` of them: an older
///   meeting gets its cover when it is looked at;
/// - the Ambient moments a list shows with a cover, the last `momentLimit` of them. There
///   are a great many moments, and most are only ever drawn on the timeline, without one;
/// - the days a page shows that have neither a photo nor a painted cover, the last `dayLimit`
///   of them.
///
/// Together that is exactly what the directory keeps hold of (`YapMeetingCoverFiles.keep`),
/// so a cover composed for one of them stays, and is not composed twice. A cover that is on
/// disk already is shown whether its meeting is one of these or not.
public struct YapMeetingCoverSchedule: Equatable, Sendable {
    public static let newestLimit = 40
    public static let openedLimit = 16
    public static let momentLimit = 24
    public static let dayLimit = YapMeetingCoverFiles.maxKeptDays

    /// The pages opened, the last one first.
    public private(set) var opened: [String] = []
    /// The Ambient moments a list shows, the ones it showed last first.
    public private(set) var listedMoments: [String] = []
    /// The days a page shows (`yyyy-MM-dd`), the ones it showed last first.
    public private(set) var shownDays: [String] = []

    public init() {}

    /// A meeting's page was opened. `true` when that changes which covers are wanted.
    @discardableResult
    public mutating func open(_ id: String) -> Bool {
        guard opened.first != id else { return false }
        opened.removeAll { $0 == id }
        opened.insert(id, at: 0)
        if opened.count > Self.openedLimit {
            opened.removeLast(opened.count - Self.openedLimit)
        }
        return true
    }

    /// A list shows these Ambient moments, in this order. `true` when that changes which
    /// covers are wanted: a row that comes back into view asks for nothing.
    @discardableResult
    public mutating func list(moments ids: [String]) -> Bool {
        var known = Set(listedMoments)
        // No further down than there is room for: with the thirtieth moment of a list let in,
        // showing that list twice would push its first ones out.
        let new = ids.prefix(Self.momentLimit).filter { known.insert($0).inserted }
        guard !new.isEmpty else { return false }
        listedMoments = Array((new + listedMoments).prefix(Self.momentLimit))
        return true
    }

    /// These days are on screen. They are the last ones to lose their place, the ones that
    /// were there already as well. `true` when that changes which covers are wanted.
    @discardableResult
    public mutating func show(days: [String]) -> Bool {
        let before = Set(shownDays)
        var seen = Set<String>()
        shownDays = Array((days + shownDays).filter { seen.insert($0).inserted }.prefix(Self.dayLimit))
        return Set(shownDays) != before
    }

    /// The meetings and moments a cover is composed for, the most wanted first: never more
    /// than `newestLimit + momentLimit + openedLimit`, however many there are.
    ///
    /// - Parameters:
    ///   - candidates: the meetings that take a composed cover and get one without being
    ///     opened, the newest first.
    ///   - moments: the listed Ambient moments (`listedMoments`) that take one.
    public func wanted(newestFirst candidates: [String], moments: [String] = []) -> [String] {
        var seen = Set(opened)
        return opened
            + candidates.prefix(Self.newestLimit).filter { seen.insert($0).inserted }
            + moments.prefix(Self.momentLimit).filter { seen.insert($0).inserted }
    }
}
