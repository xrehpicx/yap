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
///     Trace/settings.json, places.json   readable once the iPhone was unlocked after starting
///     Trace/inbox/<id>.json              written while it may be locked, and unreadable then
///     Trace/days/<day>.json              readable only while it is unlocked
///     Trace/forgotten.json, sync.json    ids, times and nothing else
///
/// A visit can wake Yap with the iPhone locked, when no day can be opened. What is noted then waits
/// in the inbox, and `open` files it when somebody is looking.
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
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let lock = NSRecursiveLock()
    private var settingsValue = YapTraceSettings()
    private var placesFile = PlacesFile()
    private var forgottenFile = ForgottenFile()
    private var peers: [String: Peer] = [:]
    private var events: [String: YapTraceEvent] = [:]
    private var isOpen = false
    private var isOutOfBackups = false
    private var lastRev: Double = 0
    /// Called on any thread after something changed.
    public var onChange: (@Sendable () -> Void)?

    public static var defaultRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return (support ?? FileManager.default.temporaryDirectory).appendingPathComponent("Trace", isDirectory: true)
    }

    public init(
        root: URL = YapTraceStore.defaultRoot, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.calendar = calendar
        self.now = now
        settingsValue = read(YapTraceSettings.self, "settings.json") ?? YapTraceSettings()
        placesFile = read(PlacesFile.self, "places.json") ?? PlacesFile()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private var time: Double { now().timeIntervalSince1970 }

    // MARK: - Settings

    public var settings: YapTraceSettings { locked { settingsValue } }

    public func update(_ change: (inout YapTraceSettings) -> Void) {
        locked {
            var next = settingsValue
            change(&next)
            guard next != settingsValue else { return }
            if next.isOn, !settingsValue.isOn { next.since = time.rounded(.down) }
            let becameSession = next.isSession && !settingsValue.isSession
            // Switched off while somewhere: that is when the stay ended, as far as is known.
            if settingsValue.isOn, settingsValue.places, !(next.isOn && next.places) {
                if var stay = placesFile.current {
                    stay.end = max(stay.start, time)
                    write([stay])
                    placesFile.current = nil
                }
                endQuiet(at: time)
                savePlaces()
            }
            settingsValue = next
            write(next, "settings.json", .completeFileProtectionUntilFirstUserAuthentication)
            if becameSession {
                // What there is stays until Yap quits. None of it is left on disk.
                for name in ["days", "inbox", "forgotten.json", "sync.json"] { remove(name) }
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
    /// nothing, and may be tried again, when it is not.
    public func open() {
        let changed: Bool = locked {
            guard !settingsValue.isSession else {
                isOpen = true
                return false
            }
            if !isOpen {
                var found: [String: YapTraceEvent] = [:]
                for name in names(in: "days") {
                    guard let day = read([YapTraceEvent].self, "days/\(name)") else {
                        // Locked, and not damaged: it must not be written over.
                        if isProtected("days/\(name)") { return false }
                        continue
                    }
                    for event in day where event.rev >= (found[event.id]?.rev ?? 0) { found[event.id] = event }
                }
                forgottenFile = read(ForgottenFile.self, "forgotten.json") ?? ForgottenFile()
                peers = read([String: Peer].self, "sync.json") ?? [:]
                events.merge(found) { $0.rev >= $1.rev ? $0 : $1 }
                lastRev = max(lastRev, events.values.map(\.rev).filter { $0 < time + 86_400 }.max() ?? 0)
                isOpen = true
            }
            let waiting = names(in: "inbox")
            for name in waiting {
                if let event = read(YapTraceEvent.self, "inbox/\(name)") { keep(event) }
            }
            pruneNow()
            if !waiting.isEmpty {
                saveDays()
                // Only what is in its day by now.
                for name in waiting where !isProtected("inbox/\(name)") { remove("inbox/\(name)") }
            }
            return true
        }
        if changed { onChange?() }
    }

    // MARK: - Reading

    /// Everything that may be shown, earliest first. Empty before `open`.
    public var allEvents: [YapTraceEvent] {
        locked { YapTraceMerge.events(Array(events.values), forgotten: forgottenFile.forgotten, now: time) }
    }

    // MARK: - Writing

    /// Notes these, or puts them in place of what had their ids. Works with the iPhone locked.
    public func write(_ new: [YapTraceEvent]) {
        locked {
            guard settingsValue.isOn else { return }
            for event in new {
                var event = event
                event.rev = max(event.rev, lastRev + 0.001)
                guard let clean = YapTraceSanitizer.event(event), clean.expires > time,
                      !forgottenFile.forgotten.covers(clean)
                else { continue }
                lastRev = clean.rev
                keep(clean)
                guard !settingsValue.isSession, !isOpen else { continue }
                write(clean, "inbox/\(clean.id).json", .completeFileProtectionUnlessOpen)
            }
            if isOpen { saveDays() }
        }
        onChange?()
    }

    private func keep(_ event: YapTraceEvent) {
        if event.rev >= (events[event.id]?.rev ?? 0) { events[event.id] = event }
    }

    // MARK: - Forgetting

    public func forget(ids: [String]) {
        locked {
            for id in ids {
                if let ref = events[id]?.device?.ref { forgottenFile.refs[ref] = time }
            }
            forgottenFile.forgotten.add(ids: ids, at: time)
            erase()
        }
        onChange?()
    }

    /// Forgets everything that reaches into this stretch, up to now and no further.
    public func forget(_ range: YapTraceRange) {
        locked {
            let range = YapTraceRange(from: range.from, to: min(range.to, time.rounded(.up)))
            guard range.to > range.from else { return }
            forgottenFile.forgotten.add(ranges: [range], at: time)
            erase()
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
        write(forgottenFile, "forgotten.json", .completeFileProtection)
        for name in names(in: "inbox") {
            if let event = read(YapTraceEvent.self, "inbox/\(name)"), forgottenFile.forgotten.covers(event) { remove("inbox/\(name)") }
        }
        if isOpen { saveDays() }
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
        forgottenFile.forgotten.expire(at: time)
        forgottenFile.refs = forgottenFile.refs.filter { time - $0.value < YapTraceForgotten.lifetime }
        let today = calendar.startOfDay(for: now())
        let oldest = calendar.date(byAdding: .day, value: -max(1, settingsValue.retentionDays), to: today)?.timeIntervalSince1970 ?? 0
        events = events.filter { $0.value.expires > time && $0.value.start >= oldest }
    }

    /// Writes the days that are different and removes the ones with nothing in them.
    private func saveDays() {
        guard !settingsValue.isSession else { return }
        let days = Dictionary(grouping: events.values) { dayName($0.start) + ".json" }
        for name in names(in: "days") where days[name] == nil { remove("days/\(name)") }
        for (name, day) in days {
            let day = day.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            if read([YapTraceEvent].self, "days/\(name)") != day { write(day, "days/\(name)", .completeFileProtection) }
        }
    }

    private func dayName(_ seconds: Double) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: seconds))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: - Places

    public var places: [SavedPlace] { locked { placesFile.places.filter { !$0.name.deleted } } }

    /// The stay that goes on, if there is one.
    public var currentStay: YapTraceEvent? { locked { placesFile.current } }

    func setCurrentStay(_ event: YapTraceEvent?) {
        locked {
            guard placesFile.current != event else { return }
            placesFile.current = event
            savePlaces()
        }
    }

    /// From here on, or until here, nothing is noted because of where this iPhone is.
    func setQuiet(from start: Double) {
        locked {
            guard placesFile.quietSince == nil else { return }
            placesFile.quietSince = start
            savePlaces()
        }
    }

    func setQuiet(until end: Double) {
        locked {
            guard placesFile.quietSince != nil else { return }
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
            guard var clean = YapTraceSanitizer.placeName(name) else { return }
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
        var file = placesFile
        // `session` keeps the names, which are settings, and no visit.
        if settingsValue.isSession { file.current = nil }
        write(file, "places.json", .completeFileProtectionUntilFirstUserAuthentication)
    }

    // MARK: - What this iPhone made

    /// Brings the events about this iPhone's own items in line with the items there are: new ones
    /// are noted, and one whose item was deleted is forgotten, on a paired Mac as well.
    public func reconcile(_ made: [YapTraceDeviceEvents.Made], identity: YapTraceIdentity) {
        locked {
            guard isOpen, settingsValue.isOn, settingsValue.deviceEvents else { return }
            var known: [String: YapTraceEvent] = [:]
            for event in events.values where event.deviceId == identity.id {
                if let device = event.device, let ref = device.ref { known["\(device.type.rawValue)/\(ref)"] = event }
            }
            var changed: [YapTraceEvent] = []
            for item in made where item.start >= settingsValue.since && forgottenFile.refs[item.ref] == nil {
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
            if !changed.isEmpty { write(changed) }
            if !gone.isEmpty { forget(ids: gone.map(\.id)) }
        }
    }

    // MARK: - Sync

    /// What to send this Mac next. Nil when Trace may not be sent at all.
    func request(for mac: String, identity: YapTraceIdentity) -> (body: YapTraceSyncRequest, more: Bool)? {
        locked {
            guard isOpen, !settingsValue.isSession else { return nil }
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
            guard isOpen, !settingsValue.isSession else { return }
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
            write(peers, "sync.json", .completeFileProtection)
        }
        onChange?()
    }

    /// A Mac that is no longer paired: what it told goes.
    public func forgetMac(_ mac: String) {
        locked {
            guard let gone = peers.removeValue(forKey: mac) else { return }
            events = events.filter { $0.value.deviceId != gone.macId }
            guard isOpen, !settingsValue.isSession else { return }
            saveDays()
            write(peers, "sync.json", .completeFileProtection)
        }
        onChange?()
    }

    // MARK: - Files

    private func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    private func names(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
    }

    private func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        (try? Data(contentsOf: url(name))).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    /// It is there and cannot be read, as while the iPhone is locked.
    private func isProtected(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(name).path) && (try? Data(contentsOf: url(name))) == nil
    }

    private func remove(_ name: String) { try? FileManager.default.removeItem(at: url(name)) }

    private func write(_ value: some Encodable, _ name: String, _ protection: Data.WritingOptions) {
        do {
            let target = url(name)
            let folder = target.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            if !isOutOfBackups {
                // Before the first word is in it, at every launch: a restored folder is an ordinary one.
                var top = root
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try top.setResourceValues(values)
                isOutOfBackups = true
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(value)
            #if os(iOS)
            try data.write(to: target, options: [.atomic, protection])
            #else
            try data.write(to: target, options: .atomic)
            #endif
        } catch {
            YapDiagnosticLog.shared.log(.app, "trace.not_saved", ["code": (error as NSError).code])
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
