import CryptoKit
import Foundation

/// Where the trace is kept: `ambient/trace/<day>/seg-<HH>-<id>`, one line an event:
///
///     <event id> TAB <rev> TAB <expires> TAB <payload>
///
/// The first three are in the clear, so one event or one hour can be forgotten, and what has had
/// its time goes, while the rest stays locked. With the Ambient Vault on a segment begins with a
/// line `# TAB <envelope>`: its key, wrapped for the Secure Enclave with no Touch ID, as a moment's
/// is. Each payload is sealed with the segment and the event's id as additional data.
///
/// Every segment belongs to one hour and one launch: a key is never needed again to go on writing.
///
/// The named places and what was forgotten are sealed with it (`AmbientTraceSideFile`), and not read
/// again without a finger. Until then no place has a name here.
///
/// When something readable cannot be sealed although the vault is on, that is said (`cannotLock`),
/// and nothing more is kept, shown or opened until it worked. It is tried again each time there is
/// something to write.
///
/// Any thread. All of it happens on one queue, in the order it was asked for.
final class AmbientTraceStore: @unchecked Sendable {
    typealias Event = AmbientTraceEvent

    /// Yap's own. A test never gets near it.
    static let shared = TestDataGuard.isRunningUnderXCTest
        ? AmbientTraceStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("yap-trace-\(UUID().uuidString)"))
        : AmbientTraceStore()
    static let didChange = Notification.Name("yap.trace.didChange")
    /// More than a busy day makes. What comes after that is not kept.
    static let maxEventsPerDay = 2_000

    /// What may be shown.
    struct Snapshot: Equatable, Sendable {
        /// Earliest first. Nothing that is locked.
        var events: [Event] = []
        /// How many events each day (`yyyy-MM-dd`) has that are locked: a count, and no more.
        var locked: [String: Int] = [:]
        var places: [AmbientTracePlaceName] = []
        /// There are places, and it takes Touch ID to say which.
        var placesLocked = false
        /// The vault is on, and something could not be sealed. It may be on disk as it was.
        var cannotLock = false
        /// Every day in either of the two.
        var days: Set<String> = []
    }

    /// A place, and what this Mac recognises it by. The tokens never leave this Mac.
    struct SavedPlace: Codable, Equatable, Sendable {
        var name: AmbientTracePlaceName
        var tokens: [String] = []
    }

    /// What came in could not be kept now, and may be sent again.
    struct NotKept: Error {}

    private struct Segment {
        var day: String
        var name: String
        var envelope: AmbientVaultEnvelope?
        var lines: [Line]
    }

    private struct Line {
        var id: String
        var rev: Double
        var expires: Double
        var payload: String

        var text: String { "\(id)\t\(rev)\t\(Int(expires))\t\(payload)\n" }

        init(id: String, rev: Double, expires: Double, payload: String) {
            (self.id, self.rev, self.expires, self.payload) = (id, rev, expires, payload)
        }

        init?(_ text: Substring) {
            let parts = text.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, let rev = Double(parts[1]), let expires = Double(parts[2]) else { return nil }
            self.init(id: String(parts[0]), rev: rev, expires: expires, payload: String(parts[3]))
        }
    }

    let root: URL
    private let backend: AmbientVaultKeyBackend
    private let keys: AmbientTraceKeyProvider
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let queue = DispatchQueue(label: "yap.trace.store", qos: .utility)

    // On `queue` only.
    /// On until the settings have been read, so nothing is ever written readable by mistake.
    private var vaultOn = true
    private var retentionDays = 7
    private var loaded = false
    /// Everything readable: without the vault all of it, with it the day that was unlocked.
    private var events: [String: Event] = [:]
    private var unlockedDay: String?
    private var forgotten = AmbientTraceForgotten()
    /// Every place without the vault, and with it only while they are unlocked.
    private var savedPlaces: [SavedPlace] = []
    private var placesOpen = false
    /// The sealed rows whose contents are in memory, so that a new row can take their place.
    private var openRows: Set<String> = []
    /// The newest change to each place that a row was written for while they were locked.
    private var sealedRevs: [String: Double] = [:]
    /// Nil when it is there and cannot be read: nobody knows then where nothing may be noted.
    private var recognition: AmbientTraceRecognition? = AmbientTraceRecognition()
    /// The segment being written for each hour, and its key while it is sealed.
    private var writing: [String: (name: String, key: SymmetricKey?)] = [:]
    /// The events of the days being written: the newest `rev` there is a line for, by their ids.
    private var written: [String: [String: Double]] = [:]
    private var lastRev: Double = 0
    /// Sealing failed with the vault on. What could not be saved for it waits in memory.
    private var cannotSeal = false
    private var unsavedPlaces: [SavedPlace] = []
    private var isForgottenUnsaved = false
    private var announcing = false

    init(
        root: URL = Paths.support.appendingPathComponent("ambient/trace", isDirectory: true),
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared,
        keys: AmbientTraceKeyProvider = KeychainTraceKey.shared, calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.backend = backend
        self.keys = keys
        self.calendar = calendar
        self.now = now
    }

    // MARK: - Settings

    /// The settings as they are now. Coming on, the vault seals what is there, which takes only the
    /// public key; what was readable in memory is let go of first. Going to `session` removes every
    /// file.
    func configure(vaultOn: Bool, retentionDays: Int) {
        queue.async { [self] in
            let first = !loaded
            let turnedOn = vaultOn && !self.vaultOn
            let changed = first || vaultOn != self.vaultOn || retentionDays != self.retentionDays
            guard changed else { return }
            if vaultOn != self.vaultOn { writing = [:] }
            let isSession = retentionDays == 0
            if isSession, !first, self.retentionDays != 0 { load() }
            self.vaultOn = vaultOn
            self.retentionDays = retentionDays
            let hadFailed = cannotSeal
            cannotSeal = false
            if first { loadSideFiles() }
            if vaultOn { lockSideFiles() } else { reopenSideFiles() }
            if isSession {
                removeEveryDay()
                // Memory is not what the vault is for: there is nothing on this Mac to unlock. A day
                // that could not be removed is sealed, or it is said that it cannot be.
                if vaultOn {
                    events = [:]
                    sealAll()
                }
                loaded = true
            } else {
                if vaultOn {
                    events = [:]
                    unlockedDay = nil
                }
                load()
                if turnedOn || (vaultOn && (first || hadFailed)) { sealAll() }
            }
            pruneNow()
            announce()
        }
    }

    /// Waits for everything asked for so far (tests, and quitting).
    func flush() { queue.sync {} }

    // MARK: - Reading

    func snapshot() -> Snapshot {
        queue.sync {
            let events = visible().sorted { ($0.start, $0.id) < ($1.start, $1.id) }, locked = lockedCounts()
            return Snapshot(
                events: events, locked: locked, places: savedPlaces.map(\.name).filter { !$0.deleted },
                placesLocked: arePlacesLocked && !cannotSeal, cannotLock: cannotSeal,
                days: Set(locked.keys).union(events.lazy.filter { $0.kind != .place }.map { self.hour(of: $0).day }))
        }
    }

    private func visible() -> [Event] {
        let time = now().timeIntervalSince1970
        let names = Dictionary(
            savedPlaces.filter { !$0.name.deleted }.map { ($0.name.id, $0.name.label) }, uniquingKeysWith: { first, _ in first })
        return events.values.filter { $0.expires > time && !forgotten.covers($0) }.map { event in
            // Noted while the places were locked.
            guard event.place?.label == AmbientTracePlaces.locked, let id = event.place?.placeId, let name = names[id]
            else { return event }
            var event = event
            event.place?.label = name
            return event
        }
    }

    private func lockedCounts() -> [String: Int] {
        guard retentionDays != 0 else { return [:] }
        var counts: [String: Int] = [:]
        for day in dayNames() where day != unlockedDay {
            var ids: Set<String> = []
            for segment in segments(on: day) where segment.envelope != nil || vaultOn { ids.formUnion(segment.lines.map(\.id)) }
            if !ids.isEmpty { counts[day] = ids.count }
        }
        return counts
    }

    /// Opens one day for looking at, with Touch ID. Off the main thread: it waits for the finger.
    func unlock(day: String, reason: String) throws {
        // The finger is waited for with the queue free, or the main thread could be waiting for it.
        let (sealed, rows) = try queue.sync {
            try sealBeforeOpening()
            return (segments(on: day), sealedRows())
        }
        var opened: [Event] = []
        for segment in sealed {
            guard let envelope = segment.envelope else {
                opened += segment.lines.compactMap(Self.decode)
                continue
            }
            let key = try backend.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: 30)
            opened += segment.lines.compactMap { Self.open($0, in: segment, key: key) }
        }
        let keys = try unwrap(rows, reason: reason)
        queue.sync {
            unlockedDay = day
            if vaultOn { events = [:] }
            do { try openSideFiles(keys) } catch {
                // The day is shown all the same.
                Log.info("trace: could not open the places (code=\(AmbientVault.failureCode(error)))")
            }
            for event in opened { keep(event) }
            // Forgotten while it was locked, when only its hour could be seen.
            let gone = Set(events.values.filter(forgotten.covers).map(\.id))
            if !gone.isEmpty { drop { line, _ in gone.contains(line.id) } }
            announce()
        }
    }

    /// Opens the named places alone, with Touch ID.
    func unlockPlaces(reason: String) throws {
        let rows = try queue.sync {
            try sealBeforeOpening()
            return sealedRows()
        }
        let keys = try unwrap(rows, reason: reason)
        try queue.sync {
            defer { announce() }
            try openSideFiles(keys)
        }
    }

    /// Lets go of the day that was unlocked, and of the places.
    func relock() {
        queue.async { [self] in
            guard unlockedDay != nil || (vaultOn && placesOpen) else { return }
            if vaultOn { letGoOfPlaces() }
            unlockedDay = nil
            // Without the vault, only what is not sealed.
            loadEvents()
            announce()
        }
    }

    // MARK: - Writing

    /// Adds these or puts them in place of what had their ids. Returns at once.
    func write(_ new: [Event]) {
        queue.async { [self] in
            sealAgain()
            for event in new {
                var event = event
                // One after the other, whatever the clock does, so "since then" misses nothing.
                event.rev = max(event.rev, lastRev + 0.001)
                lastRev = event.rev
                _ = try? put(event)
            }
            announce()
        }
    }

    /// False for an event that is not for keeping, now or later. Throws when it is, and could not be.
    @discardableResult
    private func put(_ raw: Event) throws -> Bool {
        guard let event = AmbientTraceSanitizer.event(raw), event.expires > now().timeIntervalSince1970, !forgotten.covers(event)
        else { return false }
        guard loaded, !cannotSeal else { throw NotKept() }
        let hour = self.hour(of: event)
        guard retentionDays != 0 else { return keep(event) }
        do {
            let line = try JSONEncoder.trace.encode(event)
            let folder = try SessionFolder.create(at: root.appendingPathComponent(hour.day, isDirectory: true))
            let slot = "\(hour.day)/\(hour.hour)"
            var known = written[hour.day] ?? revs(on: hour.day)
            guard known[event.id] != nil || known.count < Self.maxEventsPerDay else { return false }
            known[event.id] = max(event.rev, known[event.id] ?? 0)
            var text = ""
            if writing[slot] == nil {
                let name = "seg-\(hour.hour)-\(UUID().uuidString.prefix(8).lowercased())"
                var key: SymmetricKey?
                if vaultOn {
                    let new = SymmetricKey(size: .bits256)
                    text = try header(for: new, day: hour.day, name: name)
                    key = new
                }
                writing[slot] = (name, key)
            }
            guard let target = writing[slot] else { throw NotKept() }
            let payload = try target.key.map { try Self.seal(line, id: event.id, day: hour.day, name: target.name, key: $0) }
                ?? String(decoding: line, as: UTF8.self)
            text += Line(id: event.id, rev: event.rev, expires: event.expires, payload: payload).text
            try folder.append(Data(text.utf8), to: target.name, sync: false)
            written[hour.day] = known
        } catch {
            // Nothing readable is written instead.
            writing["\(hour.day)/\(hour.hour)"] = nil
            Log.info("trace: an event was not kept (code=\(AmbientVault.failureCode(error)))")
            throw error
        }
        if !vaultOn || unlockedDay == hour.day { keep(event) }
        return true
    }

    private func revs(on day: String) -> [String: Double] {
        Dictionary(segments(on: day).flatMap { $0.lines.map { ($0.id, $0.rev) } }, uniquingKeysWith: max)
    }

    /// Whether there is a line for it, sealed or not. An iPhone sends everything again when not all of
    /// it could be kept.
    private func isWritten(_ event: Event) -> Bool {
        let day = hour(of: event).day
        if written[day] == nil { written[day] = revs(on: day) }
        return written[day]?[event.id].map { $0 >= event.rev } ?? false
    }

    /// In memory, unless something newer is there.
    @discardableResult
    private func keep(_ event: Event) -> Bool {
        guard event.rev >= (events[event.id]?.rev ?? 0) else { return false }
        events[event.id] = event
        return true
    }

    // MARK: - Forgetting

    /// Works while the vault is locked, and is passed on to paired iPhones.
    func forget(ids: [String]) {
        queue.sync {
            let ids = Set(ids)
            forgotten.add(ids: Array(ids), at: now().timeIntervalSince1970)
            erase { line, _ in ids.contains(line.id) }
        }
    }

    /// Forgets everything that reaches into this stretch, which may not end later than now: what comes
    /// after it is kept again. Of what is locked only the hour it began
    /// in and when it last changed are known, so more may go than has to, and never less.
    func forget(_ range: AmbientTraceRange) {
        queue.sync {
            let range = AmbientTraceRange(from: range.from, to: min(range.to, now().timeIntervalSince1970.rounded(.up)))
            guard range.to > range.from else { return }
            forgotten.add(ranges: [range], at: now().timeIntervalSince1970)
            erase { [self] line, segment in covers(line, segment, [range]) }
        }
    }

    func forgetAll() { forget(AmbientTraceRange(from: 0, to: now().timeIntervalSince1970.rounded(.up))) }

    /// Whether an event with this id and time was forgotten, here or on a paired iPhone.
    func isForgotten(id: String, start: Double, end: Double?) -> Bool {
        queue.sync {
            forgotten.ids[id] != nil || forgotten.ranges.keys.contains { start < $0.to && (end ?? .infinity) > $0.from }
        }
    }

    private func covers(_ line: Line, _ segment: Segment, _ ranges: [AmbientTraceRange]) -> Bool {
        if segment.envelope == nil, let event = Self.decode(line) { return forgotten.covers(event) }
        guard let began = start(of: segment) else { return true }
        return ranges.contains { began < $0.to && line.rev >= $0.from }
    }

    private func erase(_ isGone: (Line, Segment) -> Bool) {
        events = events.filter { !forgotten.covers($0.value) }
        saveForgotten()
        drop(isGone)
        announce()
    }

    /// Takes lines out of every segment that has them, and the segment with its last one.
    private func drop(_ isGone: (Line, Segment) -> Bool) {
        for day in dayNames() {
            // It may hold the same lines.
            if let folder = try? SessionFolder(root).openSubfolder(day) { try? removeDrafts(in: folder) }
            for segment in segments(on: day) {
                let kept = segment.lines.filter { !isGone($0, segment) }
                guard kept.count < segment.lines.count else { continue }
                rewrite(segment, lines: kept)
            }
        }
    }

    private func rewrite(_ segment: Segment, lines: [Line]) {
        written[segment.day] = nil
        do {
            let folder = try SessionFolder(root.appendingPathComponent(segment.day, isDirectory: true))
            guard !lines.isEmpty else {
                writing = writing.filter { $0.value.name != segment.name }
                return try folder.remove(segment.name)
            }
            let head = try segment.envelope.map(Self.header) ?? ""
            try folder.write(Data((head + lines.map(\.text).joined()).utf8), to: segment.name)
        } catch {
            Log.info("trace: a segment could not be changed (code=\(AmbientVault.failureCode(error)))")
        }
    }

    // MARK: - Retention

    /// Whole days past their time go, and of the others every event past its own.
    func prune() {
        queue.async { [self] in
            sealAgain()
            pruneNow()
            announce()
        }
    }

    private func pruneNow() {
        let time = now()
        forgotten.expire(at: time.timeIntervalSince1970)
        events = events.filter { $0.value.expires > time.timeIntervalSince1970 }
        guard retentionDays != 0 else { return }
        let today = calendar.startOfDay(for: time)
        if let oldest = calendar.date(byAdding: .day, value: -retentionDays, to: today) {
            for day in dayNames() where (date(of: day) ?? .distantPast) < oldest { remove(day: day) }
            events = events.filter { $0.value.start >= oldest.timeIntervalSince1970 }
        }
        drop { line, _ in line.expires <= time.timeIntervalSince1970 }
        // No key is kept for longer than its hour can still be written to.
        let recent = Set((0..<2).compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }.map(dayName))
        written = written.filter { recent.contains($0.key) }
        writing = writing.filter { slot, _ in recent.contains(String(slot.prefix(10))) }
    }

    private func removeEveryDay() {
        (writing, written) = ([:], [:])
        for day in dayNames() { remove(day: day) }
    }

    private func remove(day: String) {
        written[day] = nil
        do {
            let folder = try SessionFolder(root)
            if let inside = folder.subfolder(day) { for name in try inside.names() { try inside.remove(name) } }
            // Not through a link: what is left is an empty folder of this name, or nothing.
            rmdir(root.appendingPathComponent(day, isDirectory: true).path)
        } catch {
            Log.info("trace: a day could not be removed (code=\(AmbientVault.failureCode(error)))")
        }
    }

    // MARK: - The vault

    /// Seals every readable segment with the public key alone, and the lists. Returns how many
    /// segments there were, and throws when anything is left readable.
    @discardableResult
    func encryptAll() throws -> Int {
        try queue.sync {
            defer { announce() }
            let count = try sealEverything()
            letGoOfPlaces()
            return count
        }
    }

    /// One thing that cannot be sealed does not keep the others readable.
    private func sealEverything() throws -> Int {
        var failure: Error?
        var count = 0
        do { try sealSideFiles() } catch { failure = error }
        do { count = try seal() } catch { failure = failure ?? error }
        cannotSeal = vaultOn && failure != nil
        if let failure { throw failure }
        return count
    }

    /// After it failed.
    private func sealAgain() {
        guard cannotSeal else { return }
        _ = try? sealEverything()
        if !cannotSeal {
            Log.info("trace: sealed at last")
            announce()
        }
    }

    /// With the vault on nothing is shown that could be read without a finger.
    private func sealBeforeOpening() throws {
        guard vaultOn else { return }
        do { if cannotSeal { _ = try sealEverything() } else { try sealSideFiles() } } catch {
            sealingFailed(error)
            announce()
            throw error
        }
    }

    private func sealingFailed(_ error: Error) {
        cannotSeal = vaultOn
        Log.info("trace: could not seal (code=\(AmbientVault.failureCode(error)))")
    }

    /// Opens every sealed segment for good (Touch ID, once for all of them).
    @discardableResult
    func decryptAll(reason: String) throws -> Int {
        // As in `unlock`, the finger is waited for with the queue free.
        let (found, rows) = queue.sync { (dayNames().flatMap { segments(on: $0) }, sealedRows()) }
        let sealed = found.compactMap { segment in segment.envelope.map { (segment.day + "/" + segment.name, $0) } }
        var keys: [String: SymmetricKey] = [:]
        for (name, envelope) in sealed {
            keys[name] = try backend.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: 30)
        }
        let rowKeys = try unwrap(rows, reason: reason)
        return try queue.sync {
            // With the vault still on the lists stay sealed: only the days are asked for here.
            try openSideFiles(rowKeys)
            if vaultOn { letGoOfPlaces() }
            announce()
            return keys.isEmpty ? 0 : try openForGood { keys[$0.day + "/" + $0.name] }
        }
    }

    /// Seals every segment that is readable, and removes what a write that was cut short left behind.
    /// Returns only when nothing readable is left. What cannot be looked into may be readable, so it
    /// counts as that, and does not keep the others from being sealed.
    private func seal() throws -> Int {
        var count = 0
        var failure: Error?
        func attempt(_ body: () throws -> Void) { do { try body() } catch { failure = failure ?? error } }
        for day in try days() {
            attempt {
                let folder = try SessionFolder(root).openSubfolder(day)
                attempt { try removeDrafts(in: folder) }
                for name in try folder.names().sorted() where name.hasPrefix("seg-") {
                    attempt {
                        let segment = Self.segment(try folder.read(name), day: day, name: name)
                        guard segment.envelope == nil else { return }
                        let key = SymmetricKey(size: .bits256)
                        var text = try header(for: key, day: day, name: name)
                        for var line in segment.lines {
                            line.payload = try Self.seal(Data(line.payload.utf8), id: line.id, day: day, name: name, key: key)
                            text += line.text
                        }
                        // In one step, so there is never a sealed copy and a readable one.
                        try folder.write(Data(text.utf8), to: name)
                        writing = writing.filter { $0.value.name != name }
                        count += 1
                    }
                }
            }
        }
        if count > 0 { wereConverted() }
        if let failure { throw failure }
        return count
    }

    private func removeDrafts(in folder: SessionFolder) throws {
        for name in try folder.names() where name.hasPrefix(".seg-") && name.hasSuffix(".tmp") { try folder.remove(name) }
    }

    private func wereConverted() {
        if vaultOn { events = [:] } else { loadEvents() }
        announce()
    }

    private func sealAll() {
        do { _ = try seal() } catch { sealingFailed(error) }
    }

    /// Makes every sealed segment there is a key for readable.
    private func openForGood(_ key: (Segment) -> SymmetricKey?) throws -> Int {
        var count = 0
        for day in dayNames() {
            for segment in segments(on: day) where segment.envelope != nil {
                guard let key = key(segment) else { continue }
                var text = ""
                for line in segment.lines {
                    guard let event = Self.open(line, in: segment, key: key) else { throw AmbientVaultError.decryptionFailed }
                    // Sent again by an iPhone while what was forgotten was locked.
                    if forgotten.covers(event) { continue }
                    text += Line(
                        id: line.id, rev: line.rev, expires: line.expires,
                        payload: String(decoding: try JSONEncoder.trace.encode(event), as: UTF8.self)).text
                }
                try SessionFolder(root.appendingPathComponent(day, isDirectory: true)).write(Data(text.utf8), to: segment.name)
                writing = writing.filter { $0.value.name != segment.name }
                count += 1
            }
        }
        if count > 0 { wereConverted() }
        return count
    }

    private static func session(_ day: String, _ name: String) -> String { "trace/\(day)/\(name)" }

    private func header(for key: SymmetricKey, day: String, name: String) throws -> String {
        guard backend.isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
        let (keyId, publicKey) = try backend.ensurePublicKey()
        return try Self.header(AmbientVaultCrypto.wrapDEK(
            key, for: publicKey, keyId: keyId, sessionId: Self.session(day, name)))
    }

    private static func header(_ envelope: AmbientVaultEnvelope) throws -> String {
        "#\t\(try JSONEncoder.trace.encode(envelope).base64EncodedString())\n"
    }

    private static func seal(_ payload: Data, id: String, day: String, name: String, key: SymmetricKey) throws -> String {
        try AmbientVaultCrypto.sealPayload(payload, using: key, sessionId: session(day, name), fileName: id).base64EncodedString()
    }

    private static func open(_ line: Line, in segment: Segment, key: SymmetricKey) -> Event? {
        guard let sealed = Data(base64Encoded: line.payload),
              let plain = try? AmbientVaultCrypto.openPayload(
                sealed, using: key, sessionId: session(segment.day, segment.name), fileName: line.id),
              let event = try? JSONDecoder().decode(Event.self, from: plain), event.id == line.id
        else { return nil }
        return event
    }

    // MARK: - Files

    private static func decode(_ line: Line) -> Event? {
        guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.payload.utf8)), event.id == line.id
        else { return nil }
        return event
    }

    private func load() {
        loaded = true
        loadEvents()
    }

    private func loadEvents() {
        events = [:]
        let tomorrow = now().timeIntervalSince1970 + 86_400
        for day in dayNames() {
            for segment in segments(on: day) {
                lastRev = max(lastRev, segment.lines.map(\.rev).filter { $0 < tomorrow }.max() ?? 0)
                guard !vaultOn, segment.envelope == nil else { continue }
                for event in segment.lines.compactMap(Self.decode) { keep(event) }
            }
        }
    }

    /// The days there are. Throws when that cannot be told: none is not the same.
    private func days() throws -> [String] {
        let folder: SessionFolder
        do { folder = try SessionFolder(root) } catch SessionFolder.Failure.io(ENOENT) { return [] }
        return try folder.names().filter { date(of: $0) != nil }.sorted()
    }

    /// The days that can be reached. Not to be relied on for there being nothing else.
    private func dayNames() -> [String] { (try? days()) ?? [] }

    /// The segments that can be read, and no word of the others.
    private func segments(on day: String) -> [Segment] {
        guard let folder = try? SessionFolder(root).subfolder(day), let names = try? folder.names() else { return [] }
        return names.filter { $0.hasPrefix("seg-") }.sorted().compactMap { name in
            (try? folder.read(name)).map { Self.segment($0, day: day, name: name) }
        }
    }

    private static func segment(_ data: Data, day: String, name: String) -> Segment {
        var rows = String(decoding: data, as: UTF8.self).split(separator: "\n")
        var envelope: AmbientVaultEnvelope?
        if let first = rows.first, first.hasPrefix("#\t") {
            rows.removeFirst()
            // Without its key nothing in it can be read, and still any of it can be forgotten.
            envelope = Data(base64Encoded: String(first.dropFirst(2)))
                .flatMap { try? JSONDecoder().decode(AmbientVaultEnvelope.self, from: $0) }
                ?? AmbientVaultEnvelope(sessionId: "", keyId: "", ephemeralPublicKey: Data(), wrappedDEK: Data(), createdAt: "")
        }
        return Segment(day: day, name: name, envelope: envelope, lines: rows.compactMap(Line.init))
    }

    // MARK: - Places and what was forgotten, on disk

    /// Reads what is not sealed.
    private func loadSideFiles() {
        var hasLocked = true
        do {
            for row in try AmbientTraceSideFile.forgotten.rows(in: root) where !row.isSealed {
                if let saved = try? JSONDecoder().decode(AmbientTraceForgotten.self, from: Data(row.text.utf8)) { remember(saved) }
            }
            hasLocked = try AmbientTraceSideFile.places.rows(in: root).contains { $0.isSealed }
            loadReadablePlaces()
        } catch {
            Log.info("trace: a list could not be read (code=\(AmbientVault.failureCode(error)))")
        }
        // Missing or damaged beside places that are locked, nobody knows what they say.
        recognition = try? AmbientTraceRecognition.load(from: root, keys: keys)
        if recognition == nil {
            if hasLocked { Log.info("trace: places cannot be recognised") } else { recognition = AmbientTraceRecognition() }
        }
        recognition?.learn(savedPlaces)
    }

    private func remember(_ saved: AmbientTraceForgotten) {
        forgotten.ids.merge(saved.ids) { min($0, $1) }
        forgotten.ranges.merge(saved.ranges) { min($0, $1) }
    }

    /// The newest of each place. One that came from an iPhone while they were locked says nothing of
    /// what this Mac recognises it by.
    private func merge(_ more: [SavedPlace]) {
        let all = savedPlaces + more
        savedPlaces = AmbientTraceMerge.places(all.map(\.name), [], now: now().timeIntervalSince1970).map { name in
            let known = all.filter { $0.name.id == name.id && !$0.tokens.isEmpty }.max { $0.name.rev < $1.name.rev }
            return SavedPlace(name: name, tokens: name.deleted ? [] : known?.tokens ?? [])
        }
    }

    private var arePlacesLocked: Bool {
        guard !placesOpen, let rows = try? AmbientTraceSideFile.places.rows(in: root) else { return false }
        return vaultOn ? !rows.isEmpty : rows.contains { $0.isSealed }
    }

    /// Seals them with the public key alone and lets go of the names, whether or not that worked.
    private func lockSideFiles() {
        do { try sealSideFiles() } catch { sealingFailed(error) }
        letGoOfPlaces()
    }

    /// The vault went off. What it never managed to seal can be read again, and what waited for it is
    /// written.
    private func reopenSideFiles() {
        loadReadablePlaces()
        if !unsavedPlaces.isEmpty { keep(unsavedPlaces) } else { saveRecognition() }
        unsavedPlaces = []
        if isForgottenUnsaved { saveForgotten() }
    }

    private func letGoOfPlaces() {
        // So that an iPhone telling of them again is not taken for news.
        for place in savedPlaces { sealedRevs[place.name.id] = max(sealedRevs[place.name.id] ?? 0, place.name.rev) }
        (savedPlaces, placesOpen) = ([], false)
        openRows = openRows.filter { !$0.hasPrefix("trace/\(AmbientTraceSideFile.places.name)/") }
        if !vaultOn { loadReadablePlaces() }
    }

    private func loadReadablePlaces() {
        for row in (try? AmbientTraceSideFile.places.rows(in: root)) ?? [] where !row.isSealed {
            if let saved = try? JSONDecoder().decode([SavedPlace].self, from: Data(row.text.utf8)) { merge(saved) }
        }
    }

    /// Both of them, also when one fails, and what could not be saved before. Returns only when
    /// nothing in either is readable.
    private func sealSideFiles() throws {
        // First, so there is no moment in which a place is locked and not recognised.
        if let rows = try? AmbientTraceSideFile.places.rows(in: root), !rows.isEmpty { saveRecognition(isSealing: true) }
        var failure: Error?
        for file in [AmbientTraceSideFile.places, .forgotten] {
            do {
                try file.removeDrafts(in: root)
                let rows = try file.rows(in: root)
                guard rows.contains(where: { !$0.isSealed }) else { continue }
                try file.save(rows.map { $0.isSealed ? $0 : try file.sealed(Data($0.text.utf8), with: backend) }, in: root)
                guard try file.rows(in: root).allSatisfy(\.isSealed) else { throw AmbientVaultError.plaintextNotRemoved }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
        guard vaultOn else { return }
        if !unsavedPlaces.isEmpty {
            // While they are open this takes the place of the rows they came from, so it has to be all
            // of them, and not the changed ones alone.
            if placesOpen { merge(unsavedPlaces) }
            try save(placesOpen ? savedPlaces : unsavedPlaces, to: .places, readable: false)
            unsavedPlaces = []
        }
        if isForgottenUnsaved {
            try save(forgotten, to: .forgotten, readable: false)
            isForgottenUnsaved = false
        }
    }

    private func sealedRows() -> [AmbientTraceSideFile.Row] {
        [AmbientTraceSideFile.places, .forgotten].flatMap { (try? $0.rows(in: root)) ?? [] }
            .filter { $0.id.map { !openRows.contains($0) } ?? false }
    }

    /// Waits for the finger, so not on the queue. A row that can never be opened is passed over, and
    /// does not keep the others shut.
    private func unwrap(_ rows: [AmbientTraceSideFile.Row], reason: String) throws -> [String: SymmetricKey] {
        var keys: [String: SymmetricKey] = [:]
        for row in rows {
            guard let envelope = row.envelope else { continue }
            do {
                keys[envelope.sessionId] = try backend.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: 30)
            } catch AmbientVaultError.keyMismatch, AmbientVaultError.corruptedEnvelope, AmbientVaultError.decryptionFailed {
                continue
            }
        }
        return keys
    }

    /// Takes in what the rows hold and writes it back as one: sealed, or readable with the vault off.
    private func openSideFiles(_ keys: [String: SymmetricKey]) throws {
        loadReadablePlaces()
        let places = try AmbientTraceSideFile.places.rows(in: root), lost = try AmbientTraceSideFile.forgotten.rows(in: root)
        for row in places {
            guard let id = row.id, let key = keys[id],
                  let saved = AmbientTraceSideFile.places.open([SavedPlace].self, row, key: key) else { continue }
            merge(saved)
            openRows.insert(id)
        }
        for row in lost {
            guard let id = row.id, let key = keys[id],
                  let saved = AmbientTraceSideFile.forgotten.open(AmbientTraceForgotten.self, row, key: key) else { continue }
            remember(saved)
            openRows.insert(id)
        }
        placesOpen = true
        // Every place is known now, so this is as well.
        if recognition == nil { recognition = AmbientTraceRecognition() }
        recognition?.learn(savedPlaces)
        let isReadable = !vaultOn
        // To be made readable, also a row whose contents were in memory already.
        func isChanged(_ row: AmbientTraceSideFile.Row) -> Bool { row.id.map { isReadable || keys[$0] != nil } ?? false }
        if places.contains(where: isChanged) { try save(savedPlaces, to: .places, readable: isReadable) }
        if lost.contains(where: isChanged) { try save(forgotten, to: .forgotten, readable: isReadable) }
        saveRecognition()
    }

    /// Writes this in place of the rows it already takes in, and beside the ones that are locked.
    private func save(_ value: some Encodable, to file: AmbientTraceSideFile, readable: Bool) throws {
        var rows = try file.rows(in: root).filter { row in
            // One that is readable is in memory, or it is sealed now. One that is damaged is neither,
            // and nothing is written over it.
            row.isSealed ? row.id.map { !openRows.contains($0) } ?? true : (vaultOn && !readable && !placesOpen) || file.isDamaged(row)
        }
        if readable {
            rows.append(try file.plain(value))
        } else {
            rows = try rows.map { $0.isSealed ? $0 : try file.sealed(Data($0.text.utf8), with: backend) }
            let row = try file.sealed(JSONEncoder.trace.encode(value), with: backend)
            // What is written while the places are locked is not kept in memory.
            if let id = row.id, file.name != AmbientTraceSideFile.places.name || placesOpen { openRows.insert(id) }
            rows.append(row)
        }
        try file.save(rows, in: root)
    }

    private func saveForgotten() {
        // In `session` there is nothing on disk to forget.
        guard retentionDays != 0 else { return }
        do {
            try save(forgotten, to: .forgotten, readable: !vaultOn)
            isForgottenUnsaved = false
        } catch {
            isForgottenUnsaved = true
            sealingFailed(error)
        }
    }

    /// Kept for as long as places are sealed, also when it is empty: that says there are no rules.
    private func saveRecognition(isSealing: Bool = false) {
        guard let recognition else { return }
        do {
            guard try isSealing || AmbientTraceSideFile.places.rows(in: root).contains(where: { $0.isSealed }) else {
                if let folder = try? SessionFolder(root), try folder.exists(AmbientTraceRecognition.fileName) {
                    try folder.remove(AmbientTraceRecognition.fileName)
                }
                return
            }
            if (try? AmbientTraceRecognition.load(from: root, keys: keys)) != recognition { try recognition.save(in: root, keys: keys) }
        } catch {
            Log.info("trace: could not save what places are recognised by")
        }
    }

    // MARK: - Days and hours

    private func hour(of event: Event) -> (day: String, hour: String) {
        let date = Date(timeIntervalSince1970: event.start)
        return (dayName(date), String(format: "%02d", calendar.component(.hour, from: date)))
    }

    func dayName(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func date(of day: String) -> Date? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard day.utf8.count == 10, parts.count == 3, let year = parts[0], let month = parts[1], let number = parts[2],
              let date = calendar.date(from: DateComponents(year: year, month: month, day: number)), dayName(date) == day
        else { return nil }
        return date
    }

    private func start(of segment: Segment) -> Double? {
        guard let day = date(of: segment.day), let hour = Int(segment.name.dropFirst(4).prefix(2)),
              let start = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)
        else { return nil }
        return start.timeIntervalSince1970
    }

    /// Once for however much changes before the main thread gets to it.
    private func announce() {
        guard !announcing else { return }
        announcing = true
        DispatchQueue.main.async { [weak self] in
            self?.queue.async { self?.announcing = false }
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    // MARK: - Places

    /// None while the vault keeps them locked.
    var places: [SavedPlace] { queue.sync { savedPlaces } }

    /// What to recognise places by and what to do there, locked or not. Nil when nobody knows.
    var recognised: [String: AmbientTraceRecognition.Rule]? { queue.sync { loaded ? recognition?.rules : nil } }

    /// Adds a place or changes one, also while they are locked. `tokens` nil leaves what it is
    /// recognised by.
    func savePlace(_ name: AmbientTracePlaceName, tokens: [String]? = nil) {
        queue.sync {
            guard loaded, var clean = AmbientTraceSanitizer.placeName(name) else { return }
            let known = savedPlaces.first { $0.name.id == clean.id }
            let last = max(known?.name.rev ?? 0, sealedRevs[clean.id] ?? 0, recognition?.rules[clean.id]?.rev ?? 0)
            clean.rev = max(now().timeIntervalSince1970, last + 0.001)
            keep([SavedPlace(name: clean, tokens: clean.deleted ? [] : tokens ?? known?.tokens ?? [])])
            announce()
        }
    }

    private func keep(_ changed: [SavedPlace]) {
        recognition?.learn(changed)
        saveRecognition(isSealing: vaultOn)
        do {
            if vaultOn, !placesOpen {
                try save(changed, to: .places, readable: false)
                for place in changed { sealedRevs[place.name.id] = place.name.rev }
            } else {
                merge(changed)
                try save(savedPlaces, to: .places, readable: !vaultOn)
            }
        } catch {
            if vaultOn {
                unsavedPlaces += changed
                // An iPhone tells of them again each time.
                for place in changed { sealedRevs[place.name.id] = place.name.rev }
            }
            sealingFailed(error)
        }
    }

    /// Forgets every stay at a place that may be read, for when the place itself is deleted.
    func forgetStays(at placeId: String) {
        forget(ids: queue.sync { events.values.filter { $0.place?.placeId == placeId }.map(\.id) })
    }

    // MARK: - Sync

    /// Takes in what a paired iPhone sent and answers with what changed here since.
    ///
    /// - Parameters:
    ///   - deviceId: the paired iPhone's own id. Events of any other device are not taken from it.
    ///   - keeps: whether Trace is on here, and events and places may be kept and sent. Forgetting always
    ///     works.
    /// - Throws: when an event that is for keeping could not be. The iPhone has to be told, or it would
    ///   never send it again. What it asked to be forgotten is forgotten, and that and the places it
    ///   sends each time.
    func exchange(
        _ request: AmbientTraceSyncRequest, deviceId: String, macId: String, macName: String, keeps: Bool,
        keepsDeviceEvents: Bool
    ) throws -> AmbientTraceSyncResponse {
        try queue.sync {
            defer { announce() }
            sealAgain()
            let time = now().timeIntervalSince1970
            let before = forgotten
            forgotten.add(ids: request.forgotten, ranges: request.forgottenRanges, at: time)
            if forgotten != before {
                let ids = Set(request.forgotten), ranges = request.forgottenRanges
                erase { [self] line, segment in ids.contains(line.id) || covers(line, segment, ranges) }
            }
            if keeps, loaded {
                // Only what is newer: an iPhone sends every place each time.
                let known = Dictionary(savedPlaces.map { ($0.name.id, $0.name.rev) }, uniquingKeysWith: max)
                    .merging(sealedRevs, uniquingKeysWith: max)
                let newer = request.places.filter { $0.rev > known[$0.id] ?? 0 }
                if !newer.isEmpty { keep(newer.map { SavedPlace(name: $0) }) }
            }
            if keeps {
                let limit = AmbientTraceSyncRequest.maxEvents
                for event in request.events.prefix(limit)
                where PhoneSyncText.sameID(event.deviceId, deviceId) && !event.deviceClass.isMac && event.start < time + 86_400
                    && (event.device == nil || keepsDeviceEvents) && event.rev > (events[event.id]?.rev ?? 0) && !isWritten(event)
                {
                    try put(event)
                }
            }
            pruneNow()

            var response = AmbientTraceSyncResponse(macId: macId, macName: macName, cursor: request.cursor)
            (response.forgotten, response.forgottenRanges) = forgotten.newest
            guard !vaultOn else {
                // Unlocked is for this screen, and not for an iPhone.
                response.locked = true
                return response
            }
            guard keeps else { return response }
            response.places = Array(savedPlaces.map(\.name).prefix(AmbientTraceSyncRequest.maxPlaces))
            // `session` never leaves this Mac's memory.
            guard retentionDays != 0 else { return response }
            let mine = visible().filter { $0.deviceId == macId && $0.rev > request.cursor }.sorted { $0.rev < $1.rev }
            // Half of what a body may hold: an event is a few hundred bytes, and places come too.
            var room = AmbientTraceSyncRequest.maxBodyBytes / 2
            for event in mine.prefix(AmbientTraceSyncRequest.maxEvents) {
                room -= (try? JSONEncoder.trace.encode(event).count) ?? 0
                guard room > 0 else { break }
                response.events.append(event)
                response.cursor = event.rev
            }
            response.more = response.events.count < mine.count
            return response
        }
    }
}

extension JSONEncoder {
    /// One line, with the keys in order.
    static var trace: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
