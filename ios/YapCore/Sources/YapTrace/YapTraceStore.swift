import Foundation
import YapCore

/// What of Trace is on. Kept with the trace and not in the App Group: no extension reads it.
public struct YapTraceSettings: Codable, Equatable, Sendable {
    public var isOn = false
    /// When it was last switched on. Nothing from before that is noted.
    public var since: Double = 0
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
}

/// The trace on this iPhone, in the app's own container: never the App Group, and in no backup.
///
///     Trace/settings.json, places.json
///     Trace/days/<day>.json
///     Trace/inbox/<id>.json              events noted while no day could be opened
///     Trace/visits/<time>.json           visits from while not even the places could be. The folder
///                                        is there for as long as visits are listened to
///     Trace/forgotten.json, sync.json    ids, times and nothing else
///
/// None of it can be read while the iPhone is locked, and a visit can wake Yap then. What comes in
/// waits in one of the two, and `open` files it when somebody is looking.
///
/// Under Privacy Lock nothing is noted, told, sent or taken in, and nothing but the settings is in
/// memory. What was asked to be forgotten still goes.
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
    /// What the saved settings say of Privacy Lock. Asked before anything is noted, shown or sent, so
    /// that it holds however and wherever it was switched on.
    private let savedPrivacyLock: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let lock = NSRecursiveLock()
    private var settingsValue = YapTraceSettings()
    private var placesFile = PlacesFile()
    private var forgottenFile = ForgottenFile()
    private var peers: [String: Peer] = [:]
    private var events: [String: YapTraceEvent] = [:]
    private var isOpen = false
    private var isLocked = true
    /// Whether these are in memory. What could not be read must not be taken for empty, or be
    /// written over.
    private var hasSettings = false
    private var hasPlaces = false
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
        savedPrivacyLock: @escaping @Sendable () -> Bool, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        folder = YapTraceFolder(root: root)
        self.calendar = calendar
        self.savedPrivacyLock = savedPrivacyLock
        self.now = now
        isLocked = savedPrivacyLock()
        loadSettings()
        if !isLocked { loadPlaces() }
    }

    @discardableResult
    private func loadSettings() -> Bool {
        if !hasSettings, let found = load(YapTraceSettings(), "settings.json") { (settingsValue, hasSettings) = (found, true) }
        return hasSettings
    }

    @discardableResult
    private func loadPlaces() -> Bool {
        if !hasPlaces, let found = load(PlacesFile(), "places.json") { (placesFile, hasPlaces) = (found, true) }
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

    /// Coming on, the stay ends and everything goes out of memory, also in `session`, where there is
    /// no other copy. Going off, Trace begins anew: nothing is ever noted about the time between.
    public func setPrivacyLocked(_ next: Bool) {
        locked {
            guard next != isLocked else { return }
            if next { return lockNow() }
            guard !savedPrivacyLock() else { return }
            isLocked = false
            loadPlaces()
            guard loadSettings() else { return }
            // Switched off meanwhile: whatever kind of place this was no longer counts.
            if !(settingsValue.isOn && settingsValue.places), placesFile.quietSince != nil {
                endQuiet(at: time)
                savePlaces()
            }
            guard settingsValue.isOn else { return }
            settingsValue.since = time.rounded(.down)
            write(settingsValue, "settings.json")
            // Yap was not there when the lock came on. All that is known is when the stay was noted.
            if let stay = placesFile.current { endStay(stay, at: stay.rev) }
        }
        onChange?()
    }

    private func mayWork() -> Bool {
        if !isLocked, savedPrivacyLock() {
            lockNow()
            onChange?()
        }
        return !isLocked
    }

    private func lockNow() {
        if let stay = placesFile.current { endStay(stay, at: time) }
        isLocked = true
        letGo()
    }

    private func letGo() {
        events = [:]
        forgottenFile = ForgottenFile()
        peers = [:]
        placesFile = PlacesFile()
        (isOpen, hasPlaces) = (false, false)
    }

    private func endStay(_ stay: YapTraceEvent, at end: Double) {
        var stay = stay
        stay.end = max(stay.start, end)
        record([stay])
        placesFile.current = nil
        savePlaces()
    }

    /// Runs what deletes, which goes on under Privacy Lock: what there is is read for it and let go
    /// of again. Not at all when it cannot be read, or what was forgotten before would be lost.
    private func erasing(_ body: () -> Void) {
        guard loadPlaces(), load() else { return }
        body()
        if isLocked { letGo() }
    }

    // MARK: - Settings

    public var settings: YapTraceSettings { locked { settingsValue } }

    public func update(_ change: (inout YapTraceSettings) -> Void) {
        locked {
            guard loadSettings() else { return }
            var next = settingsValue
            change(&next)
            guard next != settingsValue else { return }
            if next.isOn, !settingsValue.isOn { next.since = time.rounded(.down) }
            let becameSession = next.isSession && !settingsValue.isSession
            // Switched off while somewhere: that is when the stay ended, as far as is known.
            if settingsValue.isOn, settingsValue.places, !(next.isOn && next.places) {
                if let stay = placesFile.current { endStay(stay, at: time) }
                endQuiet(at: time)
                savePlaces()
            }
            settingsValue = next
            write(next, "settings.json")
            if becameSession {
                // What there is stays until Yap quits. None of it is left on disk.
                for name in ["days", "inbox", "forgotten.json", "sync.json"] { folder.remove(name) }
                if !isLocked { isOpen = true }
                if placesFile.current != nil { savePlaces() }
            } else if !next.isSession, isOpen {
                saveDays()
            }
            pruneNow()
        }
        onChange?()
    }

    // MARK: - Opening

    /// Reads the days and files what waited in the inbox. Only while the iPhone is unlocked; does
    /// nothing, and may be tried again, when it is not. Under Privacy Lock nothing is read, and only
    /// the days that had their time go.
    public func open() {
        let changed: Bool = locked {
            guard loadSettings() else { return false }
            guard mayWork() else {
                pruneNow()
                return false
            }
            return loadPlaces() && load()
        }
        if changed { onChange?() }
    }

    /// Whether everything there is is in memory now.
    private func load() -> Bool {
        guard loadSettings() else { return false }
        guard !settingsValue.isSession else {
            isOpen = true
            return true
        }
        if !isOpen {
            // Being written when Yap ended.
            for kind in ["days", "inbox"] {
                for name in folder.names(in: kind) where name.hasPrefix(".") { folder.remove("\(kind)/\(name)") }
            }
            var found: [String: YapTraceEvent] = [:]
            for name in names(in: "days") {
                // Locked, and not empty: it must not be written over.
                guard let day = load([YapTraceEvent](), "days/\(name)") else { return false }
                for event in day where event.rev >= (found[event.id]?.rev ?? 0) { found[event.id] = event }
            }
            guard let forgotten = load(ForgottenFile(), "forgotten.json"), let known = load([String: Peer](), "sync.json")
            else { return false }
            (forgottenFile, peers) = (forgotten, known)
            events.merge(found) { $0.rev >= $1.rev ? $0 : $1 }
            lastRev = max(lastRev, events.values.map(\.rev).filter { $0 < time + 86_400 }.max() ?? 0)
            isOpen = true
        }
        var filed: [String] = []
        for name in names(in: "inbox") {
            guard case .data(let data) = folder.read("inbox/\(name)") else { continue }
            if let event = try? JSONDecoder().decode(YapTraceEvent.self, from: data) { keep(event) }
            filed.append(name)
        }
        pruneNow()
        // Only what is in its day by now.
        if !filed.isEmpty, saveDays() { for name in filed { folder.remove("inbox/\(name)") } }
        return true
    }

    // MARK: - Visits that wait

    /// The settings and the places can be read, so it is known what a visit is to them.
    var isReadable: Bool { locked { hasSettings && hasPlaces } }

    /// Whether visits are listened to, which can be told also when nothing here can be read.
    public private(set) var listensToVisits: Bool {
        get { folder.hasFolder("visits") }
        set {
            guard newValue != folder.hasFolder("visits") else { return }
            if newValue { try? folder.make("visits") } else { folder.remove("visits") }
        }
    }

    /// Started with the iPhone locked, and maybe for a visit.
    public var awaitsVisits: Bool { !isReadable && !isPrivacyLocked && listensToVisits }

    func setListensToVisits(_ isOn: Bool) { locked { listensToVisits = isOn } }

    /// Keeps a visit until it can be told which place it was to.
    func hold(_ visit: YapTraceVisit) {
        locked {
            guard mayWork() else { return }
            var visit = visit
            if visit.arrived == nil, visit.left == nil { visit.arrived = now() }
            // In the order they came in, also two at once.
            write(visit, "visits/\(String(format: "%014.0f-%04d", time * 1_000, names(in: "visits").count)).json")
        }
    }

    /// The visits that waited, the first one first. They are not kept any longer.
    func takeHeldVisits() -> [YapTraceVisit] {
        locked {
            guard hasSettings, hasPlaces else { return [] }
            return names(in: "visits").compactMap { name in
                guard case .data(let data) = folder.read("visits/\(name)") else { return nil }
                folder.remove("visits/\(name)")
                return mayWork() ? try? JSONDecoder().decode(YapTraceVisit.self, from: data) : nil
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
        locked { if mayWork() { record(new) } }
        onChange?()
    }

    private func record(_ new: [YapTraceEvent]) {
        guard settingsValue.isOn else { return }
        for event in new {
            var event = event
            event.rev = max(event.rev, lastRev + 0.001)
            guard let clean = YapTraceSanitizer.event(event), clean.expires > time, !forgottenFile.forgotten.covers(clean)
            else { continue }
            lastRev = clean.rev
            keep(clean)
            if !settingsValue.isSession, !isOpen { write(clean, "inbox/\(clean.id).json") }
        }
        if isOpen { saveDays() }
    }

    private func keep(_ event: YapTraceEvent) {
        if event.rev >= (events[event.id]?.rev ?? 0) { events[event.id] = event }
    }

    // MARK: - Forgetting

    public func forget(ids: [String]) {
        locked {
            erasing {
                for id in ids {
                    if let ref = events[id]?.device?.ref { forgottenFile.refs[ref] = time }
                }
                forgottenFile.forgotten.add(ids: ids, at: time)
                erase()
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
                erase()
            }
        }
        onChange?()
    }

    public func forgetAll() { forget(YapTraceRange(from: 0, to: time.rounded(.up))) }

    /// Forgets the stays at a place, for when the place itself is deleted.
    public func forgetStays(at placeId: String) {
        forget(ids: locked { events.values.filter { $0.place?.placeId == placeId }.map(\.id) })
    }

    private func erase() {
        events = events.filter { !forgottenFile.forgotten.covers($0.value) }
        if let current = placesFile.current, forgottenFile.forgotten.covers(current) {
            placesFile.current = nil
            savePlaces()
        }
        guard !settingsValue.isSession else { return }
        write(forgottenFile, "forgotten.json")
        saveDays()
    }

    // MARK: - Retention

    public func prune() {
        locked {
            pruneNow()
            if isOpen, !settingsValue.isSession { saveDays() }
        }
        onChange?()
    }

    private func pruneNow() {
        // Without the settings it is not known for how long.
        guard loadSettings() else { return }
        forgottenFile.forgotten.expire(at: time)
        forgottenFile.refs = forgottenFile.refs.filter { time - $0.value < YapTraceForgotten.lifetime }
        let today = calendar.startOfDay(for: now())
        let oldest = calendar.date(byAdding: .day, value: -max(1, settingsValue.retentionDays), to: today)?.timeIntervalSince1970 ?? 0
        events = events.filter { $0.value.expires > time && $0.value.start >= oldest }
        // By their names, so also what is not in memory.
        let first = dayName(oldest) + ".json"
        for name in names(in: "days") where name < first { folder.remove("days/\(name)") }
    }

    /// Writes the days that are different and removes the ones with nothing in them.
    @discardableResult
    private func saveDays() -> Bool {
        guard !settingsValue.isSession else { return true }
        var isSaved = true
        let days = Dictionary(grouping: events.values) { dayName($0.start) + ".json" }
        for name in names(in: "days") where days[name] == nil { folder.remove("days/\(name)") }
        for (name, day) in days {
            let day = day.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            if load([YapTraceEvent](), "days/\(name)") != day { isSaved = write(day, "days/\(name)") && isSaved }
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
    public var currentStay: YapTraceEvent? { locked { placesFile.current } }

    func setCurrentStay(_ event: YapTraceEvent?) {
        locked {
            guard mayWork(), placesFile.current != event else { return }
            placesFile.current = event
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

    private func savePlaces() {
        // Never what is left of it over what there is.
        guard hasPlaces else { return }
        var file = placesFile
        // `session` keeps the names, which are settings, and no visit.
        if settingsValue.isSession { file.current = nil }
        write(file, "places.json")
    }

    // MARK: - What this iPhone made

    /// Brings the events about this iPhone's own items in line with the items there are: new ones
    /// are noted, and one whose item was deleted is forgotten, on a paired Mac as well.
    public func reconcile(_ made: [YapTraceDeviceEvents.Made], identity: YapTraceIdentity) {
        locked {
            guard mayWork(), isOpen, settingsValue.isOn, settingsValue.deviceEvents else { return }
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
            if !gone.isEmpty { forget(ids: gone.map(\.id)) }
        }
    }

    // MARK: - Sync

    /// What to send this Mac next. Nil when Trace may not be sent at all.
    func request(for mac: String, identity: YapTraceIdentity) -> (body: YapTraceSyncRequest, more: Bool)? {
        locked {
            guard mayWork(), isOpen, !settingsValue.isSession else { return nil }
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
            return (body, body.events.count < mine.count)
        }
    }

    /// Takes in what a Mac answered to `request`.
    func apply(_ response: YapTraceSyncResponse, to request: YapTraceSyncRequest, mac: String) {
        locked {
            guard mayWork(), isOpen, !settingsValue.isSession else { return }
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
            if forgottenFile.forgotten != before { erase() }
            saveDays()
            peers[mac] = peer
            write(peers, "sync.json")
        }
        onChange?()
    }

    /// A Mac that is no longer paired: what it told goes.
    public func forgetMac(_ mac: String) {
        locked {
            erasing {
                guard let gone = peers.removeValue(forKey: mac) else { return }
                events = events.filter { $0.value.deviceId != gone.macId }
                guard !settingsValue.isSession else { return }
                saveDays()
                write(peers, "sync.json")
            }
        }
        onChange?()
    }

    // MARK: - Files

    private func names(in name: String) -> [String] {
        folder.names(in: name).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
    }

    /// `empty` when there is no such file or it is damaged, and nil when it cannot be read now.
    private func load<T: Decodable>(_ empty: T, _ name: String) -> T? {
        switch folder.read(name) {
        case .data(let data): return (try? JSONDecoder().decode(T.self, from: data)) ?? empty
        case .missing: return empty
        case .unreadable: return nil
        }
    }

    @discardableResult
    private func write(_ value: some Encodable, _ name: String) -> Bool {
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
