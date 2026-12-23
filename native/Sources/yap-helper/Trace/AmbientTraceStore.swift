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
        /// Every day in either of the two.
        var days: Set<String> = []
    }

    /// A place, and what this Mac recognises it by. The tokens never leave this Mac.
    struct SavedPlace: Codable, Equatable, Sendable {
        var name: AmbientTracePlaceName
        var tokens: [String] = []
    }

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
    private var savedPlaces: [SavedPlace] = []
    /// The segment being written for each hour, and its key while it is sealed.
    private var writing: [String: (name: String, key: SymmetricKey?)] = [:]
    /// The ids of the events of the days being written.
    private var written: [String: Set<String>] = [:]
    private var lastRev: Double = 0
    private var announcing = false

    init(
        root: URL = Paths.support.appendingPathComponent("ambient/trace", isDirectory: true),
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared, calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.backend = backend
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
            if isSession {
                loadSideFiles()
                removeEveryDay()
                // Memory is not what the vault is for: there is nothing on this Mac to unlock.
                if vaultOn { events = [:] }
                loaded = true
            } else {
                if vaultOn {
                    events = [:]
                    unlockedDay = nil
                }
                load()
                if turnedOn || (first && vaultOn) { sealAll() }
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
                days: Set(locked.keys).union(events.lazy.filter { $0.kind != .place }.map { self.hour(of: $0).day }))
        }
    }

    private func visible() -> [Event] {
        let time = now().timeIntervalSince1970
        return events.values.filter { $0.expires > time && !forgotten.covers($0) }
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
        let sealed = queue.sync { segments(on: day) }
        var opened: [Event] = []
        for segment in sealed {
            guard let envelope = segment.envelope else {
                opened += segment.lines.compactMap(Self.decode)
                continue
            }
            let key = try backend.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: 30)
            opened += segment.lines.compactMap { Self.open($0, in: segment, key: key) }
        }
        queue.sync {
            unlockedDay = day
            if vaultOn { events = [:] }
            for event in opened { keep(event) }
            // Forgotten while it was locked, when only its hour could be seen.
            let gone = Set(events.values.filter(forgotten.covers).map(\.id))
            if !gone.isEmpty { drop { line, _ in gone.contains(line.id) } }
            announce()
        }
    }

    /// Lets go of the day that was unlocked.
    func relock() {
        queue.async { [self] in
            guard unlockedDay != nil else { return }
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
            for event in new {
                var event = event
                // One after the other, whatever the clock does, so "since then" misses nothing.
                event.rev = max(event.rev, lastRev + 0.001)
                lastRev = event.rev
                _ = put(event)
            }
            announce()
        }
    }

    @discardableResult
    private func put(_ raw: Event) -> Bool {
        guard loaded, let event = AmbientTraceSanitizer.event(raw), event.expires > now().timeIntervalSince1970,
              !forgotten.covers(event)
        else { return false }
        let hour = self.hour(of: event)
        guard retentionDays != 0 else { return keep(event) }
        do {
            let line = try JSONEncoder.trace.encode(event)
            let folder = try SessionFolder.create(at: root.appendingPathComponent(hour.day, isDirectory: true))
            let slot = "\(hour.day)/\(hour.hour)"
            var ids = written[hour.day] ?? Set(segments(on: hour.day).flatMap { $0.lines.map(\.id) })
            guard ids.contains(event.id) || ids.count < Self.maxEventsPerDay else { return false }
            ids.insert(event.id)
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
            guard let target = writing[slot] else { return false }
            let payload = try target.key.map { try Self.seal(line, id: event.id, day: hour.day, name: target.name, key: $0) }
                ?? String(decoding: line, as: UTF8.self)
            text += Line(id: event.id, rev: event.rev, expires: event.expires, payload: payload).text
            try folder.append(Data(text.utf8), to: target.name, sync: false)
            written[hour.day] = ids
        } catch {
            // Nothing readable is written instead.
            writing["\(hour.day)/\(hour.hour)"] = nil
            Log.info("trace: an event was not kept (code=\(AmbientVault.failureCode(error)))")
            return false
        }
        if !vaultOn || unlockedDay == hour.day { keep(event) }
        return true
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
            for segment in segments(on: day) {
                let kept = segment.lines.filter { !isGone($0, segment) }
                guard kept.count < segment.lines.count else { continue }
                rewrite(segment, lines: kept)
            }
        }
    }

    private func rewrite(_ segment: Segment, lines: [Line]) {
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
        writing = [:]
        for day in dayNames() { remove(day: day) }
    }

    private func remove(day: String) {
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

    /// Seals every readable segment with the public key alone. Returns how many there were.
    @discardableResult
    func encryptAll() throws -> Int { try queue.sync { try seal() } }

    /// Opens every sealed segment for good (Touch ID, once for all of them).
    @discardableResult
    func decryptAll(reason: String) throws -> Int {
        // As in `unlock`, the finger is waited for with the queue free.
        let sealed = queue.sync { dayNames().flatMap { segments(on: $0) } }.compactMap { segment in
            segment.envelope.map { (segment.day + "/" + segment.name, $0) }
        }
        var keys: [String: SymmetricKey] = [:]
        for (name, envelope) in sealed {
            keys[name] = try backend.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: 30)
        }
        return keys.isEmpty ? 0 : try queue.sync { try convert { keys[$0.day + "/" + $0.name] } }
    }

    private func seal() throws -> Int { try convert(opening: nil) }

    private func sealAll() {
        do { _ = try seal() } catch {
            Log.info("trace: could not seal what was there (code=\(AmbientVault.failureCode(error)))")
        }
    }

    /// Seals what is readable or, given `key`, opens for good every segment that has one.
    private func convert(opening key: ((Segment) -> SymmetricKey?)?) throws -> Int {
        var count = 0
        for day in dayNames() {
            for segment in segments(on: day) where (segment.envelope == nil) == (key == nil) {
                let folder = try SessionFolder(root.appendingPathComponent(day, isDirectory: true))
                var text: String
                if key == nil {
                    let key = SymmetricKey(size: .bits256)
                    text = try header(for: key, day: day, name: segment.name)
                    for var line in segment.lines {
                        line.payload = try Self.seal(
                            Data(line.payload.utf8), id: line.id, day: day, name: segment.name, key: key)
                        text += line.text
                    }
                } else {
                    guard let key = key?(segment) else { continue }
                    text = ""
                    for line in segment.lines {
                        guard let event = Self.open(line, in: segment, key: key) else { throw AmbientVaultError.decryptionFailed }
                        text += Line(
                            id: line.id, rev: line.rev, expires: line.expires,
                            payload: String(decoding: try JSONEncoder.trace.encode(event), as: UTF8.self)).text
                    }
                }
                // In one step, so there is never a sealed copy and a readable one.
                try folder.write(Data(text.utf8), to: segment.name)
                writing = writing.filter { $0.value.name != segment.name }
                count += 1
            }
        }
        if count > 0 {
            if vaultOn { events = [:] } else { loadEvents() }
            announce()
        }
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
        guard !loaded else {
            loadEvents()
            return
        }
        loadSideFiles()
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

    private func dayNames() -> [String] {
        guard let folder = try? SessionFolder(root), let names = try? folder.names() else { return [] }
        return names.filter { date(of: $0) != nil }.sorted()
    }

    private func segments(on day: String) -> [Segment] {
        guard let folder = try? SessionFolder(root).subfolder(day), let names = try? folder.names() else { return [] }
        return names.filter { $0.hasPrefix("seg-") }.sorted().compactMap { name in
            guard let data = try? folder.read(name) else { return nil }
            var rows = String(decoding: data, as: UTF8.self).split(separator: "\n")
            var envelope: AmbientVaultEnvelope?
            if let first = rows.first, first.hasPrefix("#\t") {
                rows.removeFirst()
                // Without its key nothing in it can be read, and still any of it can be forgotten.
                envelope = Data(base64Encoded: String(first.dropFirst(2)))
                    .flatMap { try? JSONDecoder().decode(AmbientVaultEnvelope.self, from: $0) }
                    ?? AmbientVaultEnvelope(
                        sessionId: "", keyId: "", ephemeralPublicKey: Data(), wrappedDEK: Data(), createdAt: "")
            }
            return Segment(day: day, name: name, envelope: envelope, lines: rows.compactMap(Line.init))
        }
    }

    private func loadSideFiles() {
        guard let folder = try? SessionFolder(root) else { return }
        if let data = try? folder.read("forgotten.json"),
           let saved = try? JSONDecoder().decode(AmbientTraceForgotten.self, from: data) { forgotten = saved }
        if let data = try? folder.read("places.json"),
           let saved = try? JSONDecoder().decode([SavedPlace].self, from: data) { savedPlaces = saved }
    }

    private func saveForgotten() {
        // In `session` there is nothing on disk to forget.
        guard retentionDays != 0 else { return }
        save(forgotten, to: "forgotten.json")
    }

    private func save(_ value: some Encodable, to name: String) {
        do { try SessionFolder.create(at: root).write(JSONEncoder.trace.encode(value), to: name) } catch {
            Log.info("trace: could not save (code=\(AmbientVault.failureCode(error)))")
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

    var places: [SavedPlace] { queue.sync { savedPlaces } }

    /// Adds a place or changes one. `tokens` nil leaves what it is recognised by.
    func savePlace(_ name: AmbientTracePlaceName, tokens: [String]? = nil) {
        queue.sync {
            guard var clean = AmbientTraceSanitizer.placeName(name) else { return }
            let known = savedPlaces.firstIndex { $0.name.id == clean.id }
            clean.rev = max(now().timeIntervalSince1970, (known.map { savedPlaces[$0].name.rev } ?? 0) + 0.001)
            let tokens = clean.deleted ? [] : tokens ?? known.map { savedPlaces[$0].tokens } ?? []
            if let known {
                savedPlaces[known] = SavedPlace(name: clean, tokens: tokens)
            } else {
                savedPlaces.append(SavedPlace(name: clean, tokens: tokens))
            }
            save(savedPlaces, to: "places.json")
            announce()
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
    ///   - keeps: whether Trace is on here, and events may be kept and sent. Forgetting always works.
    func exchange(
        _ request: AmbientTraceSyncRequest, deviceId: String, macId: String, macName: String, keeps: Bool,
        keepsDeviceEvents: Bool
    ) -> AmbientTraceSyncResponse {
        queue.sync {
            let time = now().timeIntervalSince1970
            let before = forgotten
            forgotten.add(ids: request.forgotten, ranges: request.forgottenRanges, at: time)
            if forgotten != before {
                let ids = Set(request.forgotten), ranges = request.forgottenRanges
                erase { [self] line, segment in ids.contains(line.id) || covers(line, segment, ranges) }
            }
            if !request.places.isEmpty {
                let merged = AmbientTraceMerge.places(savedPlaces.map(\.name), request.places, now: time)
                let tokens = Dictionary(savedPlaces.map { ($0.name.id, $0.tokens) }, uniquingKeysWith: { first, _ in first })
                let next = merged.map { SavedPlace(name: $0, tokens: $0.deleted ? [] : tokens[$0.id] ?? []) }
                if next != savedPlaces, keeps {
                    savedPlaces = next
                    save(savedPlaces, to: "places.json")
                }
            }
            if keeps, loaded {
                let limit = AmbientTraceSyncRequest.maxEvents
                for event in request.events.prefix(limit)
                where PhoneSyncText.sameID(event.deviceId, deviceId) && !event.deviceClass.isMac && event.start < time + 86_400
                    && (event.device == nil || keepsDeviceEvents) && event.rev > (events[event.id]?.rev ?? 0)
                {
                    put(event)
                }
            }
            pruneNow()
            announce()

            var response = AmbientTraceSyncResponse(macId: macId, macName: macName, cursor: request.cursor)
            (response.forgotten, response.forgottenRanges) = forgotten.newest
            response.places = Array(savedPlaces.map(\.name).prefix(AmbientTraceSyncRequest.maxPlaces))
            guard !vaultOn else {
                response.locked = true
                return response
            }
            // `session` never leaves this Mac's memory.
            guard keeps, retentionDays != 0 else { return response }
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
