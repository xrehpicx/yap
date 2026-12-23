import Foundation
import YapCore

/// What of Trace is on. Kept with the trace and not in the App Group: no extension reads it.
public struct YapTraceSettings: Codable, Equatable, Sendable {
    public var isOn = false
    /// When it was last switched on. Nothing from before that is noted.
    public var since: Double = 0
    /// What `since` was before Privacy Lock last went off, for the visits that came in before it.
    var sinceBefore: Double?
    /// How often Privacy Lock had been on by `since`, and by `sinceBefore`. One that was on and off again
    /// with nobody here to see it is told by this.
    var lockGeneration: UInt64?
    var lockGenerationBefore: UInt64?
    public var places = false
    public var neighborhoodNames = false
    public var deviceEvents = true
    /// 7 or 30. 0 keeps Trace in memory until Yap quits, and nothing of it is written or sent.
    public var retentionDays = 7
    /// "Arrived at Office" among the day's moments.
    public var showsPlacesInAll = true
    public var showsWorkInAll = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isOn = try c.decodeIfPresent(Bool.self, forKey: .isOn) ?? false
        since = try c.decodeIfPresent(Double.self, forKey: .since) ?? 0
        sinceBefore = try c.decodeIfPresent(Double.self, forKey: .sinceBefore)
        lockGeneration = try c.decodeIfPresent(UInt64.self, forKey: .lockGeneration)
        lockGenerationBefore = try c.decodeIfPresent(UInt64.self, forKey: .lockGenerationBefore)
        places = try c.decodeIfPresent(Bool.self, forKey: .places) ?? false
        neighborhoodNames = try c.decodeIfPresent(Bool.self, forKey: .neighborhoodNames) ?? false
        deviceEvents = try c.decodeIfPresent(Bool.self, forKey: .deviceEvents) ?? true
        let days = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? 7
        retentionDays = [0, 7, 30].contains(days) ? days : 7
        showsPlacesInAll = try c.decodeIfPresent(Bool.self, forKey: .showsPlacesInAll) ?? true
        showsWorkInAll = try c.decodeIfPresent(Bool.self, forKey: .showsWorkInAll) ?? false
    }

    public var isSession: Bool { retentionDays == 0 }
    /// How long a new event is kept. In `session` it only has to outlast the day.
    public var lifetime: Double { Double(max(1, retentionDays)) * 86_400 }

    /// Privacy Lock was on: nothing from before now is noted any more, but for the visits that wait.
    mutating func beginAnew(at time: Double, lockGeneration generation: UInt64) {
        (sinceBefore, lockGenerationBefore) = (since, lockGeneration)
        (since, lockGeneration) = (time.rounded(.down), generation)
    }
}

/// The trace on this iPhone, in the app's own container: never the App Group, and in no backup.
///
///     Trace/settings.json, places.json
///     Trace/days/<day>.json
///     Trace/inbox/<id>.json              events noted while no day could be opened
///     Trace/visits/<time>.json           visits from while not even the places could be
///     Trace/visits/.on                   there for as long as visits are listened to. Without it none
///                                        are by a launch that cannot read the settings
///     Trace/forgotten.json, sync.json    ids, times and nothing else
///
/// None of it can be read while the iPhone is locked, and a visit can wake Yap then. What comes in
/// waits in one of the two, and `open` files it when somebody is looking.
///
/// Under Privacy Lock nothing is noted, told, sent or taken in, and nothing but the settings is in
/// memory. Its coming on writes nothing, not even that a stay is over. What was asked to be forgotten
/// still goes, out of the files it is in and with nothing else put into them, and what waits goes on
/// waiting. Nothing goes by itself then, however old it is.
///
/// It may also come on and go off again with Trace not there to see it, or not told. How often it has
/// been on is noted with the settings, the stay and each visit that waits, always while it is off. When
/// that is no longer the same, it is as if Trace had seen it: the stay is over and nothing goes on
/// across it.
///
/// A file that is damaged is not taken for an empty one. It is left as it is and nothing is written
/// over it, and Trace does without, or stands still, until somebody has it deleted. Nor is anything
/// written over one that cannot be read just now: what it was to say stays in memory until `open`.
/// Neither goes for being old, or because Trace keeps nothing any more: only when somebody asks.
///
/// Any thread.
public final class YapTraceStore: @unchecked Sendable {
    /// A place, and what this iPhone recognises it by. The tokens never leave it.
    public struct SavedPlace: Codable, Equatable, Sendable {
        public var name: YapTracePlaceName
        public var tokens: [String]

        public init(name: YapTracePlaceName, tokens: [String] = []) {
            self.name = name
            self.tokens = tokens
        }
    }

    private struct PlacesFile: Codable {
        var places: [SavedPlace] = []
        /// The stay that goes on, to be ended by a launch that cannot open its day.
        var current: YapTraceEvent?
        /// How often Privacy Lock had been on when that was noted. Any other number, or none: it was on since.
        var currentLockGeneration: UInt64?
        /// It is from a visit that waited since before a lock, and is over then unless another visit says
        /// when. For whoever finds it because Yap ended, or the lock came on, before that was noted.
        var currentIsOverAt: Double?

        mutating func setCurrent(_ stay: YapTraceEvent?, lockGeneration: UInt64? = nil, isOverAt: Double? = nil) {
            (current, currentLockGeneration, currentIsOverAt) = (stay, lockGeneration, isOverAt)
        }
        /// Times spent where nothing may be noted. What was made then is not noted afterwards either.
        var quiet: [YapTraceRange] = []
        var quietSince: Double?
    }

    private struct ForgottenFile: Codable {
        var forgotten = YapTraceForgotten()
        /// The items whose events were forgotten one by one, or they would be noted again.
        var refs: [String: Double] = [:]
    }

    /// How far each Mac is.
    struct Peer: Codable, Equatable {
        /// Its changes up to here have been taken in.
        var cursor: Double = 0
        /// This iPhone's changes up to here have been sent.
        var sent: Double = 0
        /// What the Mac calls itself, in the events it makes.
        var macId = ""
    }

    public let root: URL
    private let folder: YapTraceFolder
    /// What the saved settings say of Privacy Lock: how often it was on so far, and nil while it is.
    /// Asked before anything is noted, shown or sent, so that it holds however and wherever it was
    /// switched on.
    private let unlockedGeneration: @Sendable () -> UInt64?
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let lock = NSRecursiveLock()
    private var settingsValue = YapTraceSettings()
    private var placesFile = PlacesFile()
    private var forgottenFile = ForgottenFile()
    private var peers: [String: Peer] = [:]
    private var events: [String: YapTraceEvent] = [:]
    /// The days are in memory. Nothing is noted or sent on the strength of that alone: it takes the
    /// places to know where nothing may be.
    private var isOpen = false
    private var isLocked = true
    /// Whether these are in memory. What could not be read must not be taken for empty, or be
    /// written over.
    private var hasSettings = false
    private var hasPlaces = false
    /// The files that are there and make no sense.
    private var damaged: Set<String> = []
    /// The files that say less than what is in memory, because they could not be written.
    private var unsaved: Set<String> = []
    /// Days that had their time and could not be looked into, so they are still there and not in
    /// memory. Nothing waits for them, nothing is written over them, and `pruneNow` tries again.
    private var overdue: Set<String> = []
    /// When Privacy Lock came on, or the settings could not say, for as long as the stay it ended is not
    /// noted as over. 0 when Yap was not there to see it. A stay is over then only if the count is still
    /// the same. In memory only: a time, and not of what.
    private var lockedAt: Double?
    private var isOutOfBackups = false
    private var lastRev: Double = 0
    /// Called on any thread after something changed.
    public var onChange: (@Sendable () -> Void)?

    public static var defaultRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return (support ?? FileManager.default.temporaryDirectory).appendingPathComponent("Trace", isDirectory: true)
    }

    public init(
        root: URL = YapTraceStore.defaultRoot, calendar: Calendar = .current,
        unlockedGeneration: @escaping @Sendable () -> UInt64?, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        folder = YapTraceFolder(root: root)
        self.calendar = calendar
        self.unlockedGeneration = unlockedGeneration
        self.now = now
        isLocked = unlockedGeneration() == nil
        loadSettings()
        if isLocked { lockedAt = 0 } else { loadPlaces() }
    }

    @discardableResult
    private func loadSettings() -> Bool {
        if !hasSettings, let found = load(YapTraceSettings(), "settings.json") { (settingsValue, hasSettings) = (found, true) }
        return hasSettings
    }

    @discardableResult
    private func loadPlaces() -> Bool {
        if !hasPlaces, let found = load(PlacesFile(), "places.json") {
            (placesFile, hasPlaces) = (found, true)
            if found.currentIsOverAt != nil { lockedAt = lockedAt ?? 0 }
        }
        return hasPlaces
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private var time: Double { now().timeIntervalSince1970 }

    // MARK: - Privacy Lock

    /// Whether nothing may be noted or shown. Looks at the saved settings each time.
    public var isPrivacyLocked: Bool { locked { !mayWork() } }

    /// Coming on, everything goes out of memory, also in `session`, where there is no other copy, and
    /// nothing is written. Going off, the stay is over since it was last noted and Trace begins anew:
    /// nothing is ever noted about the time between.
    public func setPrivacyLocked(_ next: Bool) {
        locked {
            guard next != isLocked else { return }
            if next { return lockNow() }
            guard let generation = unlockedGeneration() else { return }
            isLocked = false
            loadPlaces()
            guard loadSettings() else { return }
            // Switched off meanwhile: whatever kind of place this was no longer counts.
            if !(settingsValue.isOn && settingsValue.places), placesFile.quietSince != nil {
                endQuiet(at: time)
                savePlaces()
            }
            // Also when Trace was switched off meanwhile.
            _ = endStayOfTheLock(generation)
            guard settingsValue.isOn, !isLockOn else { return }
            settingsValue.beginAnew(at: time, lockGeneration: generation)
            write(settingsValue, "settings.json")
        }
        onChange?()
    }

    private func mayWork() -> Bool {
        guard !isLocked else { return false }
        guard let generation = unlockedGeneration() else {
            lockNow()
            onChange?()
            return false
        }
        // On and off again, and this is the first to hear of it.
        let isAnew = hasSettings && settingsValue.isOn && settingsValue.lockGeneration != generation
        if isAnew {
            settingsValue.beginAnew(at: time, lockGeneration: generation)
            if isLockOn { unsaved.insert("settings.json") } else { write(settingsValue, "settings.json") }
        }
        guard endStayOfTheLock(generation) || isAnew else { return true }
        onChange?()
        // It may have come on while that was written.
        return mayWork()
    }

    /// Asked right before anything is written or goes by itself. Unlike `mayWork` it leaves what is in
    /// memory alone, so it can be asked in the middle of something.
    private var isLockOn: Bool { isLocked || unlockedGeneration() == nil }

    /// Writes nothing.
    private func lockNow() {
        lockedAt = lockedAt ?? time
        isLocked = true
        letGo()
    }

    private func letGo() {
        events = [:]
        forgottenFile = ForgottenFile()
        peers = [:]
        placesFile = PlacesFile()
        (isOpen, hasPlaces) = (false, false)
        damaged.formIntersection(["settings.json"])
        unsaved.formIntersection(["settings.json"])
        overdue = []
    }

    /// Says no, and leaves the stay as it is, when Privacy Lock came on before the end was noted.
    @discardableResult
    private func endStay(_ stay: YapTraceEvent, at end: Double) -> Bool {
        // It may be noted as over already, and the lock came on before the places said so too.
        if noted(from: stay.start, where: { $0.id == stay.id })?.end == nil {
            var stay = stay
            stay.end = max(stay.start, end)
            // Later than what a Mac was sent, also when that was before this launch.
            stay.rev = max(stay.rev, time)
            guard record([stay]) else { return false }
        }
        placesFile.setCurrent(nil)
        savePlaces()
        return true
    }

    /// The lock is off, and was on since the stay was noted. All that is known for certain is when that was,
    /// so the stay is over then. Says whether there was one to end. Tried again whenever something is to
    /// be done, when the places could not be read or the lock was on again.
    private func endStayOfTheLock(_ generation: UInt64) -> Bool {
        guard hasPlaces else { return false }
        guard let stay = placesFile.current else {
            lockedAt = nil
            return false
        }
        let isSameCount = placesFile.currentLockGeneration == generation
        guard lockedAt != nil || !isSameCount else { return false }
        // With another count the lock that was seen may not have been the first one since.
        let last = isSameCount ? max(stay.rev, lockedAt ?? 0) : stay.rev
        if endStay(stay, at: placesFile.currentIsOverAt ?? last) { lockedAt = nil }
        return true
    }

    /// Runs what deletes, which goes on under Privacy Lock: what there is is read for it and let go
    /// of again. Not at all when it cannot be read, or what was forgotten before would be lost. Places
    /// that are damaged are in nobody's way: they are not written.
    private func erasing(_ body: () -> Void) {
        // With the lock on, only from what is on disk: what is in memory alone is not to get there.
        _ = mayWork()
        defer { if isLocked { letGo() } }
        guard loadPlaces() || damaged.contains("places.json"), load() else { return }
        body()
    }

    // MARK: - Settings

    public var settings: YapTraceSettings { locked { settingsValue } }

    public func update(_ change: (inout YapTraceSettings) -> Void) {
        locked {
            guard loadSettings() else { return }
            let mayWork = mayWork()
            var next = settingsValue
            change(&next)
            guard next != settingsValue else { return }
            if next.isOn, !settingsValue.isOn {
                (next.since, next.sinceBefore) = (time.rounded(.down), nil)
                (next.lockGeneration, next.lockGenerationBefore) = (unlockedGeneration(), nil)
            }
            let wasSession = settingsValue.isSession
            // Switched off while somewhere: that is when the stay ended, as far as is known.
            if settingsValue.isOn, settingsValue.places, !(next.isOn && next.places) {
                if let stay = placesFile.current { endStay(stay, at: time) }
                endQuiet(at: time)
                savePlaces()
            }
            settingsValue = next
            // Before anything else: should Yap end here, nobody listens.
            if !keepsVisits { stopListening() }
            write(next, "settings.json")
            // Also under Privacy Lock, when nobody else would.
            if !keepsVisits { listensToVisits = false }
            if next.isSession, !wasSession {
                // What there is stays until Yap quits. None of it is left on disk.
                clearForSession()
                if mayWork { isOpen = true }
                if placesFile.current != nil { savePlaces() }
            } else if !next.isSession, isOpen {
                if wasSession, !isLockOn { write(forgottenFile, "forgotten.json") }
                saveDays()
            }
            pruneNow()
        }
        onChange?()
    }

    // MARK: - Opening

    /// Reads the days and files what waited in the inbox. Only while the iPhone is unlocked; does
    /// nothing, and may be tried again, when it is not. Under Privacy Lock nothing is read and nothing
    /// goes.
    public func open() {
        let changed: Bool = locked {
            guard loadSettings() else { return false }
            guard mayWork() else { return false }
            // Only what somebody changes just now is written under Privacy Lock.
            if unsaved.contains("settings.json") { write(settingsValue, "settings.json") }
            // What could not go when the settings changed.
            clearForSession()
            if !keepsVisits { listensToVisits = false }
            guard loadPlaces(), load(), mayWork() else { return false }
            saveAgain()
            return true
        }
        if changed { onChange?() }
    }

    /// Whether everything there is is in memory now.
    private func load() -> Bool {
        guard loadSettings() else { return false }
        guard isOnDisk else {
            isOpen = true
            return true
        }
        if !isOpen {
            for kind in ["days", "inbox"] { removeDrafts(in: kind) }
            let first = firstDay
            var found: [String: YapTraceEvent] = [:]
            var isWhole = true
            for name in names(in: "days") {
                // Locked or damaged, and not empty: it must not be written over.
                guard let day = load([YapTraceEvent](), "days/\(name)") else {
                    // One that had its time holds up nothing. It is only not to go unseen.
                    if name < first { overdue.insert(name) } else { isWhole = false }
                    continue
                }
                for event in day where event.rev >= (found[event.id]?.rev ?? 0) { found[event.id] = event }
            }
            guard isWhole, let forgotten = load(ForgottenFile(), "forgotten.json"), let known = load([String: Peer](), "sync.json")
            else { return false }
            (forgottenFile, peers) = (forgotten, known)
            // Forgotten while its day could not be written.
            for event in found.values where forgotten.forgotten.covers(event) {
                found[event.id] = nil
                unsaved.insert("days/\(dayName(event.start)).json")
            }
            events.merge(found) { $0.rev >= $1.rev ? $0 : $1 }
            lastRev = max(lastRev, events.values.map(\.rev).filter { $0 < time + 86_400 }.max() ?? 0)
            isOpen = true
        }
        var filed: [String] = []
        for name in names(in: "inbox") {
            guard case .value(let event) = look(YapTraceEvent.self, "inbox/\(name)") else { continue }
            if !forgottenFile.forgotten.covers(event) { keep(event) }
            filed.append(name)
        }
        pruneNow()
        // Only what is in its day by now. Under Privacy Lock it stays, and is filed again after it.
        if !filed.isEmpty, saveDays() {
            for name in filed {
                guard !isLockOn else { break }
                remove("inbox/\(name)")
            }
        }
        return true
    }

    /// What could not be written when it changed.
    private func saveAgain() {
        if unsaved.contains("places.json") { savePlaces() }
        guard isOpen, !settingsValue.isSession, !isLockOn else { return }
        if unsaved.contains("forgotten.json") { write(forgottenFile, "forgotten.json") }
        if unsaved.contains("sync.json") { savePeers() } else if unsaved.contains(where: { $0.hasPrefix("days/") }) { saveDays() }
    }

    // MARK: - Visits that wait

    /// The settings and the places can be read, so it is known what a visit is to them.
    var isReadable: Bool { locked { hasSettings && hasPlaces } }

    /// The places are in memory, and could not be written now: the iPhone was locked since they were
    /// read. What a visit comes to would be lost with Yap, so the visit itself waits on disk.
    var isClosed: Bool {
        locked {
            guard case .unreadable = look(PlacesFile.self, "places.json") else { return false }
            return true
        }
    }

    var hasHeldVisits: Bool { locked { !names(in: "visits").isEmpty } }

    private var keepsVisits: Bool { settingsValue.isOn && settingsValue.places && !settingsValue.isSession }

    private static let listening = "visits/.on"

    /// Whether visits are listened to, which can be told also when nothing here can be read. Only when
    /// it says so: a mark that could not be made, or is not as it was made, is none.
    public private(set) var listensToVisits: Bool {
        get { folder.isMarked(Self.listening) }
        set {
            if newValue {
                if !listensToVisits { try? folder.write(Data(), to: Self.listening) }
                return
            }
            stopListening()
            // What has to stay here is no reason to go on listening.
            removeDrafts(in: "visits")
            for name in names(in: "visits") { removeIfSound("visits/\(name)", YapTraceVisit.self) }
            folder.removeIfEmpty("visits")
        }
    }

    /// Tried again at every `open` for as long as visits are not to be listened to.
    private func stopListening() {
        if !folder.unmark(Self.listening) { YapDiagnosticLog.shared.log(.app, "trace.mark_stays", [:]) }
    }

    /// Started with the iPhone locked, and maybe for a visit. Damaged settings or places are not going
    /// to be read later, so nothing waits for that.
    public var awaitsVisits: Bool {
        !isReadable && !isPrivacyLocked && listensToVisits
            && locked { damaged.isDisjoint(with: ["settings.json", "places.json"]) }
    }

    func setListensToVisits(_ isOn: Bool) { locked { listensToVisits = isOn } }

    /// Keeps a visit until it can be told which place it was to.
    func hold(_ visit: YapTraceVisit) {
        locked {
            guard mayWork(), let generation = unlockedGeneration() else { return }
            var visit = visit
            visit.lockGeneration = generation
            if visit.arrived == nil, visit.left == nil { visit.arrived = now() }
            // In the order they came in, also two at once.
            write(visit, "visits/\(String(format: "%014.0f-%04d", time * 1_000, names(in: "visits").count)).json")
        }
    }

    struct HeldVisit {
        var visit: YapTraceVisit
        var at: Date
        /// Nothing from before this may be noted.
        var since: Date
        /// Privacy Lock was on since: all that is known of it is from before.
        var isFromBeforeLock: Bool
        /// It was on between this one and the one before.
        var isFirstAfterLock: Bool
    }

    /// Hands over the visits that waited, the first one first, and lets go of each once it was filed.
    /// Under Privacy Lock none is read. Coming on in between, it leaves the others where they are, and
    /// the one that was being filed as well: that one is handed over again after it.
    func fileHeldVisits(_ file: (HeldVisit) -> Void) {
        locked {
            guard mayWork(), hasSettings, hasPlaces, !isClosed else { return }
            // Two that do not say may have had a lock between them.
            func isSameCount(_ a: UInt64?, _ b: UInt64?) -> Bool { a != nil && a == b }
            var last: (lockGeneration: UInt64?, since: Double)?
            for name in names(in: "visits") {
                guard mayWork() else { return }
                guard case .value(let visit) = look(YapTraceVisit.self, "visits/\(name)") else { continue }
                guard mayWork() else { return }
                let at = (Double(name.prefix(14)) ?? 0) / 1_000, generation = visit.lockGeneration
                var since = settingsValue.since, isFromBeforeLock = false
                if let before = settingsValue.sinceBefore, at <= since {
                    let isBefore = generation != nil && generation == settingsValue.lockGenerationBefore
                    isFromBeforeLock = isBefore || generation != settingsValue.lockGeneration
                    // From between two locks, or after one that nobody saw. When that went off is not known,
                    // but it was off by the first visit after it.
                    since = isBefore ? before : last.flatMap { isSameCount($0.lockGeneration, generation) ? $0.since : nil } ?? at
                }
                let isFirst = last.map { !isSameCount($0.lockGeneration, generation) } ?? false
                last = (generation, since)
                file(HeldVisit(
                    visit: visit, at: Date(timeIntervalSince1970: at), since: Date(timeIntervalSince1970: since),
                    isFromBeforeLock: isFromBeforeLock, isFirstAfterLock: isFirst))
                // Maybe not all of it was noted.
                guard mayWork() else { return }
                remove("visits/\(name)")
            }
        }
    }

    // MARK: - Reading

    /// Everything that may be shown, earliest first. Empty before `open`, and under Privacy Lock.
    public var allEvents: [YapTraceEvent] {
        locked { !mayWork() ? [] : YapTraceMerge.events(Array(events.values), forgotten: forgottenFile.forgotten, now: time) }
    }

    // MARK: - Writing

    /// Notes these, or puts them in place of what had their ids. Works with the iPhone locked, and
    /// not under Privacy Lock.
    public func write(_ new: [YapTraceEvent]) {
        locked { if mayWork(), settingsValue.isOn { record(new) } }
        onChange?()
    }

    /// Says no when Privacy Lock came on before all of it was noted.
    @discardableResult
    private func record(_ new: [YapTraceEvent]) -> Bool {
        var noted: [YapTraceEvent] = []
        for event in new {
            var event = event
            event.rev = max(event.rev, lastRev + 0.001)
            guard let clean = YapTraceSanitizer.event(event), clean.expires > time, !forgottenFile.forgotten.covers(clean)
            else { continue }
            lastRev = clean.rev
            keep(clean)
            noted.append(clean)
        }
        if isOpen, saveDays() { return true }
        guard !settingsValue.isSession else { return true }
        // The ones whose day is not written.
        if isOpen { noted.removeAll { !unsaved.contains("days/\(dayName($0.start)).json") } }
        for event in noted {
            guard !isLockOn else { return false }
            write(event, "inbox/\(event.id).json")
        }
        return true
    }

    private func keep(_ event: YapTraceEvent) {
        if event.rev >= (events[event.id]?.rev ?? 0) { events[event.id] = event }
    }

    /// An event that begins then, also from before the days are in memory.
    private func noted(from start: Double, where isIt: (YapTraceEvent) -> Bool) -> YapTraceEvent? {
        if isOpen { return events.values.first(where: isIt) }
        var found: [YapTraceEvent] = []
        if case .value(let day) = look([YapTraceEvent].self, "days/\(dayName(start)).json") { found = day }
        for name in names(in: "inbox") {
            if case .value(let event) = look(YapTraceEvent.self, "inbox/\(name)") { found.append(event) }
        }
        return found.filter(isIt).max { $0.rev < $1.rev }
    }

    /// The id this stay has if it was noted before: a visit that Privacy Lock cut short is told again,
    /// and is still the same one.
    func idOfStay(like stay: YapTraceEvent) -> String? {
        locked {
            guard mayWork() else { return nil }
            return noted(from: stay.start) {
                $0.start == stay.start && $0.deviceId == stay.deviceId && $0.place != nil
                    && $0.place?.placeId == stay.place?.placeId && $0.place?.label == stay.place?.label
                    && $0.place?.precision == stay.place?.precision
            }?.id
        }
    }

    // MARK: - Forgetting

    public func forget(ids: [String]) { forget(ids: ids, isAsked: true) }

    private func forget(ids: [String], isAsked: Bool) {
        locked {
            erasing {
                for id in ids {
                    if let ref = events[id]?.device?.ref { forgottenFile.refs[ref] = time }
                }
                forgottenFile.forgotten.add(ids: ids, at: time)
                erase(isAsked: isAsked)
            }
        }
        onChange?()
    }

    /// Forgets everything that reaches into this stretch, up to now and no further.
    public func forget(_ range: YapTraceRange) {
        locked {
            let range = YapTraceRange(from: range.from, to: min(range.to, time.rounded(.up)))
            guard range.to > range.from else { return }
            erasing {
                forgottenFile.forgotten.add(ranges: [range], at: time)
                erase(isAsked: true)
            }
        }
        onChange?()
    }

    /// Everything, so also what waits and what is damaged. The named places stay, damaged or not.
    public func forgetAll() {
        locked {
            // Not some of it, when the rest cannot be reached.
            guard loadSettings() else { return }
            for name in names(in: "visits") { remove("visits/\(name)") }
            _ = load()
            removeDamaged { !["settings.json", "places.json"].contains($0) }
        }
        forget(YapTraceRange(from: 0, to: time.rounded(.up)))
    }

    /// Forgets the stays at a place, for when the place itself is deleted.
    public func forgetStays(at placeId: String) {
        forget(ids: locked { events.values.filter { $0.place?.placeId == placeId }.map(\.id) })
    }

    /// Under Privacy Lock only what somebody asked for here goes. The rest goes after it.
    private func erase(isAsked: Bool) {
        let forgotten = forgottenFile.forgotten
        events = events.filter { !forgotten.covers($0.value) }
        if let current = placesFile.current, forgotten.covers(current) {
            placesFile.setCurrent(nil)
            savePlaces(isAsked: isAsked)
        }
        guard isOnDisk else { return }
        guard isAsked || !isLockOn else {
            unsaved.insert("forgotten.json")
            return
        }
        write(forgottenFile, "forgotten.json")
        takeOut(isAsked: isAsked) { forgotten.covers($0) }
        saveDays()
    }

    /// Takes events out of the files they are in. A file with none of them is not touched, and nothing
    /// that is only in memory, or waits in the inbox, gets into one: that is for `saveDays`, which does
    /// nothing under Privacy Lock. Says whether they are gone from all that can be read.
    @discardableResult
    private func takeOut(isAsked: Bool, where isGone: (YapTraceEvent) -> Bool) -> Bool {
        var isDone = true
        for path in names(in: "days").map({ "days/\($0)" }) {
            guard case .value(let day) = look([YapTraceEvent].self, path), day.contains(where: isGone) else { continue }
            guard isAsked || !isLockOn else { return false }
            let left = day.filter { !isGone($0) }
            if left.isEmpty { remove(path) } else { isDone = write(left, path) && isDone }
        }
        for path in names(in: "inbox").map({ "inbox/\($0)" }) {
            guard case .value(let event) = look(YapTraceEvent.self, path), isGone(event) else { continue }
            guard isAsked || !isLockOn else { return false }
            remove(path)
        }
        return isDone
    }

    // MARK: - Retention

    public func prune() {
        locked {
            guard mayWork() else { return }
            pruneNow()
            if isOpen, !settingsValue.isSession { saveDays() }
        }
        onChange?()
    }

    private var oldest: Double {
        let today = calendar.startOfDay(for: now())
        return calendar.date(byAdding: .day, value: -max(1, settingsValue.retentionDays), to: today)?.timeIntervalSince1970 ?? 0
    }

    private var firstDay: String { dayName(oldest) + ".json" }

    /// Not under Privacy Lock: what has its time then goes when it is off. Nor does a file go that
    /// nobody could look into.
    private func pruneNow() {
        // Without the settings it is not known for how long.
        guard loadSettings(), !isLockOn else { return }
        forgottenFile.forgotten.expire(at: time)
        forgottenFile.refs = forgottenFile.refs.filter { time - $0.value < YapTraceForgotten.lifetime }
        let oldest = oldest, first = firstDay
        for (id, event) in events where event.expires <= time || event.start < oldest { events[id] = nil }
        // By their names, so also what is not in memory.
        let days = names(in: "days")
        overdue.formIntersection(days)
        for name in days {
            if name < first {
                if !removeIfSound("days/\(name)", [YapTraceEvent].self) { overdue.insert(name) }
            } else if overdue.contains(name), case .value(let day) = look([YapTraceEvent].self, "days/\(name)") {
                // Kept for longer since, it has its time again.
                for event in day where event.expires > time && !forgottenFile.forgotten.covers(event) { keep(event) }
                overdue.remove(name)
            }
        }
        let firstVisit = String(format: "%014.0f", oldest * 1_000)
        for name in names(in: "visits") where name < firstVisit { removeIfSound("visits/\(name)", YapTraceVisit.self) }
    }

    /// Whether there are days on disk to be read and written. In `session` there are none, but for the
    /// ones that Privacy Lock, which came first, has kept: somebody may want those forgotten.
    private var isOnDisk: Bool {
        !settingsValue.isSession || isLocked && !(names(in: "days").isEmpty && names(in: "inbox").isEmpty)
    }

    /// Takes off the disk what `session` keeps in memory only. What cannot go now goes at an `open`.
    private func clearForSession() {
        guard settingsValue.isSession, !isLockOn else { return }
        for name in names(in: "days") { removeIfSound("days/\(name)", [YapTraceEvent].self) }
        for name in names(in: "inbox") { removeIfSound("inbox/\(name)", YapTraceEvent.self) }
        for kind in ["days", "inbox"] {
            removeDrafts(in: kind)
            folder.removeIfEmpty(kind)
        }
        removeIfSound("forgotten.json", ForgottenFile.self)
        removeIfSound("sync.json", [String: Peer].self)
    }

    /// Writes the days that are different and removes the ones with nothing in them. Under Privacy Lock,
    /// which is looked at right before each, it does neither, whatever it is for.
    @discardableResult
    private func saveDays() -> Bool {
        guard isOnDisk else { return true }
        var isSaved = true
        let days = Dictionary(grouping: events.values) { dayName($0.start) + ".json" }
        for name in Set(names(in: "days")).union(days.keys) {
            let path = "days/\(name)"
            guard !overdue.contains(name) else {
                if days[name] != nil {
                    unsaved.insert(path)
                    isSaved = false
                }
                continue
            }
            let day = (days[name] ?? []).sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            switch look([YapTraceEvent].self, path) {
            case .value(let old) where old == day && !day.isEmpty: unsaved.remove(path)
            case .damaged where day.isEmpty: continue
            case .unreadable where day.isEmpty:
                unsaved.insert(path)
                isSaved = false
            default:
                guard !isLockOn else {
                    unsaved.insert(path)
                    isSaved = false
                    continue
                }
                if day.isEmpty { remove(path) } else { isSaved = write(day, path) && isSaved }
            }
        }
        return isSaved
    }

    private func dayName(_ seconds: Double) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: seconds))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: - Places

    /// None under Privacy Lock.
    public var places: [SavedPlace] { locked { mayWork() ? placesFile.places.filter { !$0.name.deleted } : [] } }

    /// The stay that goes on, if there is one.
    public var currentStay: YapTraceEvent? { locked { mayWork() ? placesFile.current : nil } }

    func setCurrentStay(_ event: YapTraceEvent?, isOverAt: Date? = nil) {
        locked {
            guard mayWork(), placesFile.current != event else { return }
            lockedAt = nil
            placesFile.setCurrent(
                event, lockGeneration: event == nil ? nil : settingsValue.lockGeneration, isOverAt: isOverAt?.timeIntervalSince1970)
            savePlaces()
        }
    }

    /// From here on, or until here, nothing is noted because of where this iPhone is.
    func setQuiet(from start: Double) {
        locked {
            guard mayWork(), placesFile.quietSince == nil else { return }
            placesFile.quietSince = start
            savePlaces()
        }
    }

    func setQuiet(until end: Double) {
        locked {
            guard mayWork(), placesFile.quietSince != nil else { return }
            endQuiet(at: end)
            savePlaces()
        }
    }

    private func endQuiet(at end: Double) {
        guard let since = placesFile.quietSince else { return }
        placesFile.quietSince = nil
        placesFile.quiet.removeAll { $0.to < time - YapTraceSanitizer.maxRetention }
        if end > since { placesFile.quiet.append(YapTraceRange(from: since, to: end)) }
    }

    private func isQuiet(_ start: Double, _ end: Double) -> Bool {
        placesFile.quietSince.map { end >= $0 } ?? false || placesFile.quiet.contains { start <= $0.to && end >= $0.from }
    }

    /// Adds a place or changes one. `tokens` nil leaves what it is recognised by.
    public func savePlace(_ name: YapTracePlaceName, tokens: [String]? = nil) {
        locked {
            guard mayWork(), loadPlaces(), var clean = YapTraceSanitizer.placeName(name) else { return }
            let known = placesFile.places.firstIndex { $0.name.id == clean.id }
            clean.rev = max(time, (known.map { placesFile.places[$0].name.rev } ?? 0) + 0.001)
            let tokens = clean.deleted ? [] : tokens ?? known.map { placesFile.places[$0].tokens } ?? []
            if let known {
                placesFile.places[known] = SavedPlace(name: clean, tokens: tokens)
            } else {
                placesFile.places.append(SavedPlace(name: clean, tokens: tokens))
            }
            savePlaces()
        }
        onChange?()
    }

    /// Not under Privacy Lock, unless somebody `isAsked` for the stay in it to be forgotten.
    private func savePlaces(isAsked: Bool = false) {
        // Never what is left of it over what there is.
        guard hasPlaces else { return }
        guard isAsked || !isLockOn else {
            unsaved.insert("places.json")
            return
        }
        var file = placesFile
        // `session` keeps the names, which are settings, and no visit.
        if settingsValue.isSession { file.setCurrent(nil) }
        write(file, "places.json")
    }

    // MARK: - What this iPhone made

    /// Brings the events about this iPhone's own items in line with the items there are: new ones
    /// are noted, and one whose item was deleted is forgotten, on a paired Mac as well.
    public func reconcile(_ made: [YapTraceDeviceEvents.Made], identity: YapTraceIdentity) {
        locked {
            guard mayWork(), isOpen, hasPlaces, settingsValue.isOn, settingsValue.deviceEvents else { return }
            var known: [String: YapTraceEvent] = [:]
            for event in events.values where event.deviceId == identity.id {
                if let device = event.device, let ref = device.ref { known["\(device.type.rawValue)/\(ref)"] = event }
            }
            var changed: [YapTraceEvent] = []
            for item in made where forgottenFile.refs[item.ref] == nil {
                // From while Trace was off, or before: not noted, and what was stays as it is.
                guard item.start >= settingsValue.since else {
                    known["\(item.type.rawValue)/\(item.ref)"] = nil
                    continue
                }
                let device = YapTraceEvent.DeviceEvent(type: item.type, ref: item.ref, count: item.count, words: item.words)
                let old = known.removeValue(forKey: "\(item.type.rawValue)/\(item.ref)")
                // One noted before the visit was told of goes again.
                if isQuiet(item.start, item.end) {
                    if let old { known["\(item.type.rawValue)/\(item.ref)"] = old }
                    continue
                }
                guard old?.device != device || old?.end != item.end.rounded(.down) else { continue }
                var event = YapTraceEvent(
                    kind: .device, start: item.start, end: item.end, rev: time, expires: item.start + settingsValue.lifetime,
                    deviceId: identity.id, deviceName: identity.name, deviceClass: identity.deviceClass, device: device)
                if let old { event.id = old.id }
                changed.append(event)
            }
            // A list that is only so long lets its oldest go: that is no reason to forget them.
            let oldest = Dictionary(grouping: made, by: \.type).mapValues { $0.map(\.start).min() ?? 0 }
            let gone = known.values.filter { event in
                event.device.map { event.start >= (oldest[$0.type] ?? 0).rounded(.down) } ?? false
            }
            if !changed.isEmpty { record(changed) }
            if !gone.isEmpty, mayWork() { forget(ids: gone.map(\.id), isAsked: false) }
        }
    }

    // MARK: - Sync

    /// What to send this Mac next. Nil when Trace may not be sent at all.
    func request(for mac: String, identity: YapTraceIdentity) -> (body: YapTraceSyncRequest, more: Bool)? {
        locked {
            guard mayWork(), isOpen, hasPlaces, !settingsValue.isSession else { return nil }
            let peer = peers[mac] ?? Peer()
            var body = YapTraceSyncRequest(
                deviceId: identity.id, deviceName: identity.name, deviceClass: identity.deviceClass, cursor: peer.cursor)
            (body.forgotten, body.forgottenRanges) = forgottenFile.forgotten.newest
            body.places = Array(placesFile.places.map(\.name).prefix(YapTraceSyncRequest.maxPlaces))
            let mine = allEvents.filter { $0.deviceId == identity.id && $0.rev > peer.sent }.sorted { $0.rev < $1.rev }
            var room = YapTraceSyncRequest.maxBodyBytes / 2
            for event in mine.prefix(YapTraceSyncRequest.maxEvents) {
                room -= (try? JSONEncoder().encode(event).count) ?? 0
                guard room > 0 else { break }
                body.events.append(event)
            }
            // It may have come on since, and then this is not what there is to say.
            guard mayWork() else { return nil }
            return (body, body.events.count < mine.count)
        }
    }

    /// Takes in what a Mac answered to `request`.
    func apply(_ response: YapTraceSyncResponse, to request: YapTraceSyncRequest, mac: String) {
        locked {
            guard mayWork(), isOpen, hasPlaces, !settingsValue.isSession else { return }
            var peer = peers[mac] ?? Peer()
            peer.macId = response.macId
            if let last = request.events.last { peer.sent = max(peer.sent, last.rev) }
            let before = forgottenFile.forgotten
            forgottenFile.forgotten.add(ids: response.forgotten, ranges: response.forgottenRanges, at: time)
            if response.locked {
                // Locked there is locked here: what it told before goes, and is asked for again once
                // it may be told.
                peer.cursor = 0
                events = events.filter { $0.value.deviceId != response.macId }
            } else {
                peer.cursor = max(peer.cursor, response.cursor)
                // A Mac speaks only for itself.
                for event in response.events where event.deviceId == response.macId && event.deviceClass.isMac { keep(event) }
            }
            let tokens = Dictionary(placesFile.places.map { ($0.name.id, $0.tokens) }, uniquingKeysWith: { first, _ in first })
            let merged = YapTraceMerge.places(placesFile.places.map(\.name), response.places, now: time)
                .map { SavedPlace(name: $0, tokens: $0.deleted ? [] : tokens[$0.id] ?? []) }
            if merged != placesFile.places {
                placesFile.places = merged
                savePlaces()
            }
            pruneNow()
            if forgottenFile.forgotten != before { erase(isAsked: false) }
            peers[mac] = peer
            savePeers()
        }
        onChange?()
    }

    /// A Mac that is no longer paired: what it told goes.
    public func forgetMac(_ mac: String) {
        locked {
            erasing {
                guard let gone = peers.removeValue(forKey: mac) else { return }
                events = events.filter { $0.value.deviceId != gone.macId }
                guard isOnDisk else { return }
                let isDone = takeOut(isAsked: true) { $0.deviceId == gone.macId }
                if isDone, var told = load([String: Peer](), "sync.json"), told.removeValue(forKey: mac) != nil {
                    write(told, "sync.json")
                }
                savePeers()
            }
        }
        onChange?()
    }

    /// The days first: a Mac is not asked again for what is before its cursor.
    private func savePeers() {
        if saveDays(), !isLockOn {
            write(peers, "sync.json")
        } else {
            unsaved.insert("sync.json")
        }
    }

    // MARK: - Damage

    /// Something is there that cannot be made sense of. Trace may be standing still because of it.
    public var isDamaged: Bool { locked { !damaged.isEmpty } }

    /// Deletes what makes no sense, for when somebody asked for that, and goes on with the rest.
    public func removeDamaged() {
        locked {
            let mayWork = mayWork()
            defer { if isLocked { letGo() } }
            removeDamaged { _ in true }
            // Settings that begin anew have Places off.
            if hasSettings, !keepsVisits { listensToVisits = false }
            guard hasSettings, mayWork, !isLockOn else { return }
            // What was read before the file was damaged is still here.
            write(settingsValue, "settings.json")
            savePlaces()
            if isOpen, !settingsValue.isSession {
                write(forgottenFile, "forgotten.json")
                savePeers()
            }
        }
        onChange?()
    }

    /// Reading goes on only once the last one found is gone, so more may turn up. No more than there
    /// are kinds of files.
    private func removeDamaged(_ isGone: (String) -> Bool) {
        for _ in 0..<8 {
            let found = damaged.filter(isGone)
            guard !found.isEmpty else { return }
            for name in found { remove(name) }
            guard loadSettings() else { continue }
            if !isLocked { loadPlaces() }
            // Whoever asked lets go of it again under Privacy Lock.
            _ = load()
        }
    }

    // MARK: - Files

    private enum Found<Value> {
        case value(Value), missing, damaged, unreadable
    }

    private func look<Value: Decodable>(_ type: Value.Type, _ name: String) -> Found<Value> {
        switch folder.read(name) {
        case .unreadable: return .unreadable
        case .data(let data) where !data.isEmpty:
            guard let value = try? JSONDecoder().decode(type, from: data) else {
                if damaged.insert(name).inserted { YapDiagnosticLog.shared.log(.app, "trace.damaged", ["files": damaged.count]) }
                return .damaged
            }
            damaged.remove(name)
            return .value(value)
        // With nothing in it there is nothing to lose.
        case .missing, .data:
            damaged.remove(name)
            return .missing
        }
    }

    private func remove(_ name: String) {
        folder.remove(name)
        damaged = damaged.filter { $0 != name && !$0.hasPrefix(name + "/") }
        unsaved = unsaved.filter { $0 != name && !$0.hasPrefix(name + "/") }
    }

    /// For what goes without anybody having asked for it: not when it is damaged or cannot be read, and
    /// not under Privacy Lock, which may have come on since the last one went. Says whether it is gone.
    @discardableResult
    private func removeIfSound<Value: Decodable>(_ name: String, _ type: Value.Type) -> Bool {
        guard !isLockOn else { return false }
        switch look(type, name) {
        case .damaged, .unreadable: return false
        case .value, .missing:
            remove(name)
            return true
        }
    }

    /// Being written when Yap ended. What they were to replace is still there. Not under Privacy Lock.
    private func removeDrafts(in kind: String) {
        for name in folder.names(in: kind) where name.hasPrefix(".") && name.hasSuffix(".tmp") {
            guard !isLockOn else { return }
            if folder.read("\(kind)/\(name)") != .unreadable { remove("\(kind)/\(name)") }
        }
    }

    private func names(in name: String) -> [String] {
        folder.names(in: name).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
    }

    /// `empty` only when there is no such file, and nil when it cannot be read or is damaged.
    private func load<Value: Decodable>(_ empty: Value, _ name: String) -> Value? {
        switch look(Value.self, name) {
        case .value(let value): return value
        case .missing: return empty
        case .damaged, .unreadable: return nil
        }
    }

    /// Never over a file that is damaged, and never over one that cannot be read, which may be.
    @discardableResult
    private func write<Value: Codable>(_ value: Value, _ name: String) -> Bool {
        let isSaved = replace(name, with: value)
        if isSaved { unsaved.remove(name) } else { unsaved.insert(name) }
        return isSaved
    }

    private func replace<Value: Codable>(_ name: String, with value: Value) -> Bool {
        switch look(Value.self, name) {
        case .damaged, .unreadable: return false
        case .value, .missing: break
        }
        do {
            if !isOutOfBackups {
                // Before the first word is in it, at every launch: a restored folder is an ordinary one.
                try folder.make()
                var top = root
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try top.setResourceValues(values)
                isOutOfBackups = true
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try folder.write(encoder.encode(value), to: name)
            return true
        } catch {
            YapDiagnosticLog.shared.log(
                .app, "trace.not_saved", ["code": (error as? YapTraceFolder.Failure).map { Int($0.code) } ?? (error as NSError).code])
            return false
        }
    }
}

/// Which device this is, as a paired Mac knows it.
public struct YapTraceIdentity: Equatable, Sendable {
    public var id: String
    public var name: String
    public var deviceClass: YapTraceEvent.DeviceClass

    public init(id: String, name: String, deviceClass: YapTraceEvent.DeviceClass) {
        self.id = id
        self.name = name
        self.deviceClass = deviceClass
    }
}
