import Foundation

// Ambient Trace: a trace, not a recording. What was in front, where, and what this device made,
// as a few words and two times. Never a picture, a page, a link, a position or anything typed.
//
// The iPhone has the same types under `YapTrace*` (`ios/YapCore/Sources/YapCore/Trace`), and both
// test suites read `docs/fixtures/trace-v1.json`. Changing a key here means changing it there.
//
// Nothing gets in or out around the sanitizer: decoding cleans what was read, encoding cleans
// what is written, and what cannot be made clean throws.

struct AmbientTraceEvent: Identifiable, Equatable, Sendable {
    static let version = 1

    enum Kind: String, Codable, CaseIterable, Sendable {
        /// An app and what was open in it, on a Mac.
        case work
        /// A stay at a place.
        case place
        /// Something an iPhone made: a reference to it, never what is in it.
        case device
    }

    enum DeviceClass: String, Codable, CaseIterable, Sendable {
        case mac, macPortable, iphone, ipad

        var isMac: Bool { self == .mac || self == .macPortable }
    }

    enum Depth: String, Codable, CaseIterable, Sendable {
        case metadata, topic
    }

    enum Precision: String, Codable, CaseIterable, Sendable {
        case named, neighborhood, city, desk
    }

    enum DeviceEventType: String, Codable, CaseIterable, Sendable {
        case snap, scan, dictation, episode, meeting
    }

    struct Work: Equatable, Sendable {
        var appId: String
        var app: String
        /// The window or the document. Never set for a browser.
        var title: String?
        /// `github.com`, for a browser whose private windows Yap can tell apart.
        var host: String?
        /// One to three terms.
        var topic: String?
        var depth: Depth
        /// How many times it was left for a moment and come back to.
        var switches: Int

        init(
            appId: String, app: String, title: String? = nil, host: String? = nil, topic: String? = nil,
            depth: Depth = .metadata, switches: Int = 0
        ) {
            self.appId = appId
            self.app = app
            self.title = title
            self.host = host
            self.topic = topic
            self.depth = depth
            self.switches = switches
        }
    }

    struct Place: Equatable, Sendable {
        /// A `AmbientTracePlaceName`, when it is one the user named.
        var placeId: String?
        var label: String
        var precision: Precision
        /// The ids of the devices that were there.
        var devices: [String]

        init(placeId: String? = nil, label: String, precision: Precision, devices: [String]) {
            self.placeId = placeId
            self.label = label
            self.precision = precision
            self.devices = devices
        }
    }

    struct DeviceEvent: Equatable, Sendable {
        var type: DeviceEventType
        /// The id of the item in its own store.
        var ref: String?
        var count: Int?
        var words: Int?

        init(type: DeviceEventType, ref: String? = nil, count: Int? = nil, words: Int? = nil) {
            self.type = type
            self.ref = ref
            self.count = count
            self.words = words
        }
    }

    var v = AmbientTraceEvent.version
    /// Random, and never worked out from what the event says.
    var id: String
    var kind: Kind
    /// Whole seconds since 1970.
    var start: Double
    /// Nil while it goes on.
    var end: Double?
    /// When it last changed. The highest one with an id is the event.
    var rev: Double
    /// `start` and as long as the device it comes from keeps things.
    var expires: Double
    var deviceId: String
    var deviceName: String
    var deviceClass: DeviceClass
    var work: Work?
    var place: Place?
    var device: DeviceEvent?

    init(
        id: String = UUID().uuidString.lowercased(), kind: Kind, start: Double, end: Double? = nil, rev: Double,
        expires: Double, deviceId: String, deviceName: String, deviceClass: DeviceClass, work: Work? = nil,
        place: Place? = nil, device: DeviceEvent? = nil
    ) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.rev = rev
        self.expires = expires
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.deviceClass = deviceClass
        self.work = work
        self.place = place
        self.device = device
    }
}

/// A place the user named. What it takes to recognise it stays on the device that does: there is
/// nothing about where it is in here, and nothing here to work it out from.
struct AmbientTracePlaceName: Identifiable, Equatable, Sendable {
    enum Policy: String, Codable, CaseIterable, Sendable {
        case record
        /// Nothing at all is written there.
        case never
        /// Ambient and Trace pause there until it is left.
        case pause
    }

    var id: String
    /// Empty once it is deleted.
    var label: String
    /// An SF Symbol.
    var symbol: String
    var policy: Policy
    var rev: Double
    var deleted: Bool

    init(
        id: String = UUID().uuidString.lowercased(), label: String, symbol: String = AmbientTraceSanitizer.defaultSymbol,
        policy: Policy = .record, rev: Double, deleted: Bool = false
    ) {
        self.id = id
        self.label = label
        self.symbol = symbol
        self.policy = policy
        self.rev = rev
        self.deleted = deleted
    }
}

/// A stretch of time that was forgotten. What reaches into it is gone.
struct AmbientTraceRange: Codable, Equatable, Hashable, Sendable {
    var from: Double
    var to: Double

    init(from: Double, to: Double) {
        self.from = from
        self.to = to
    }
}

// MARK: - The wire

/// `POST /v1/trace`, from a paired iPhone.
struct AmbientTraceSyncRequest: Equatable, Sendable {
    static let path = "/v1/trace"
    static let maxBodyBytes = 256 * 1024
    static let maxEvents = 500
    static let maxForgotten = 1_000
    static let maxPlaces = 100

    var v = AmbientTraceEvent.version
    var deviceId: String
    var deviceName: String
    var deviceClass: AmbientTraceEvent.DeviceClass
    /// The `cursor` of the last reply: only what changed after it is asked for. 0 asks for all.
    var cursor: Double
    var events: [AmbientTraceEvent]
    var forgotten: [String]
    var forgottenRanges: [AmbientTraceRange]
    var places: [AmbientTracePlaceName]

    init(
        deviceId: String, deviceName: String, deviceClass: AmbientTraceEvent.DeviceClass, cursor: Double = 0,
        events: [AmbientTraceEvent] = [], forgotten: [String] = [], forgottenRanges: [AmbientTraceRange] = [],
        places: [AmbientTracePlaceName] = []
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.deviceClass = deviceClass
        self.cursor = cursor
        self.events = events
        self.forgotten = forgotten
        self.forgottenRanges = forgottenRanges
        self.places = places
    }
}

struct AmbientTraceSyncResponse: Equatable, Sendable {
    var v = AmbientTraceEvent.version
    var macId: String
    var macName: String
    var cursor: Double
    var events: [AmbientTraceEvent]
    var forgotten: [String]
    var forgottenRanges: [AmbientTraceRange]
    var places: [AmbientTracePlaceName]
    /// There is more after `cursor`.
    var more: Bool
    /// The Ambient Vault is on, so what this Mac has is not said. `events` is empty.
    var locked: Bool

    init(
        macId: String, macName: String, cursor: Double = 0, events: [AmbientTraceEvent] = [], forgotten: [String] = [],
        forgottenRanges: [AmbientTraceRange] = [], places: [AmbientTracePlaceName] = [], more: Bool = false, locked: Bool = false
    ) {
        self.macId = macId
        self.macName = macName
        self.cursor = cursor
        self.events = events
        self.forgotten = forgotten
        self.forgottenRanges = forgottenRanges
        self.places = places
        self.more = more
        self.locked = locked
    }
}

// MARK: - JSON

extension AmbientTraceEvent.Work: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case appId, app, title, host, topic, depth, switches
    }
}

extension AmbientTraceEvent.Place: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case placeId, label, precision, devices
    }
}

extension AmbientTraceEvent.DeviceEvent: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case type, ref, count, words
    }
}

extension AmbientTraceEvent: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, id, kind, start, end, rev, expires, deviceId, deviceName, deviceClass, work, place, device
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == Self.version else { throw AmbientTraceUnclean() }
        let raw = AmbientTraceEvent(
            id: try c.decode(String.self, forKey: .id), kind: try c.decode(Kind.self, forKey: .kind),
            start: try c.decode(Double.self, forKey: .start), end: try c.decodeIfPresent(Double.self, forKey: .end),
            rev: try c.decode(Double.self, forKey: .rev), expires: try c.decode(Double.self, forKey: .expires),
            deviceId: try c.decode(String.self, forKey: .deviceId),
            deviceName: try c.decode(String.self, forKey: .deviceName),
            deviceClass: try c.decode(DeviceClass.self, forKey: .deviceClass),
            work: try c.decodeIfPresent(Work.self, forKey: .work),
            place: try c.decodeIfPresent(Place.self, forKey: .place),
            device: try c.decodeIfPresent(DeviceEvent.self, forKey: .device))
        guard let clean = AmbientTraceSanitizer.event(raw) else { throw AmbientTraceUnclean() }
        self = clean
    }

    func encode(to encoder: Encoder) throws {
        guard let clean = AmbientTraceSanitizer.event(self) else { throw AmbientTraceUnclean() }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(clean.v, forKey: .v)
        try c.encode(clean.id, forKey: .id)
        try c.encode(clean.kind, forKey: .kind)
        try c.encode(clean.start, forKey: .start)
        try c.encodeIfPresent(clean.end, forKey: .end)
        try c.encode(clean.rev, forKey: .rev)
        try c.encode(clean.expires, forKey: .expires)
        try c.encode(clean.deviceId, forKey: .deviceId)
        try c.encode(clean.deviceName, forKey: .deviceName)
        try c.encode(clean.deviceClass, forKey: .deviceClass)
        try c.encodeIfPresent(clean.work, forKey: .work)
        try c.encodeIfPresent(clean.place, forKey: .place)
        try c.encodeIfPresent(clean.device, forKey: .device)
    }
}

extension AmbientTracePlaceName: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, label, symbol, policy, rev, deleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = AmbientTracePlaceName(
            id: try c.decode(String.self, forKey: .id), label: try c.decode(String.self, forKey: .label),
            symbol: try c.decode(String.self, forKey: .symbol), policy: try c.decode(Policy.self, forKey: .policy),
            rev: try c.decode(Double.self, forKey: .rev),
            deleted: try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false)
        guard let clean = AmbientTraceSanitizer.placeName(raw) else { throw AmbientTraceUnclean() }
        self = clean
    }

    func encode(to encoder: Encoder) throws {
        guard let clean = AmbientTraceSanitizer.placeName(self) else { throw AmbientTraceUnclean() }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(clean.id, forKey: .id)
        try c.encode(clean.label, forKey: .label)
        try c.encode(clean.symbol, forKey: .symbol)
        try c.encode(clean.policy, forKey: .policy)
        try c.encode(clean.rev, forKey: .rev)
        try c.encode(clean.deleted, forKey: .deleted)
    }
}

/// What was read or was about to be written is not something Trace keeps. Says nothing of what.
struct AmbientTraceUnclean: Error, Equatable {
    init() {}
}

/// An entry that is not fit to keep is dropped on its own, and never the whole list with it.
struct AmbientTraceLossyList<Element: Decodable>: Decodable {
    private struct Entry: Decodable {
        var value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    var elements: [Element]

    init(from decoder: Decoder) throws {
        elements = try decoder.singleValueContainer().decode([Entry].self).compactMap(\.value)
    }
}

extension AmbientTraceSyncRequest: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, deviceId, deviceName, deviceClass, cursor, events, forgotten, forgottenRanges, places
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == AmbientTraceEvent.version else { throw AmbientTraceUnclean() }
        let id = AmbientTraceSanitizer.line(try c.decode(String.self, forKey: .deviceId), limit: AmbientTraceSanitizer.maxDevice)
        guard let id else { throw AmbientTraceUnclean() }
        self.init(
            deviceId: id,
            deviceName: AmbientTraceSanitizer.deviceName(try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""),
            deviceClass: try c.decode(AmbientTraceEvent.DeviceClass.self, forKey: .deviceClass),
            cursor: AmbientTraceSanitizer.cursor(try c.decodeIfPresent(Double.self, forKey: .cursor)),
            events: try c.decodeIfPresent(AmbientTraceLossyList<AmbientTraceEvent>.self, forKey: .events)?.elements ?? [],
            forgotten: AmbientTraceSanitizer.ids(try c.decodeIfPresent([String].self, forKey: .forgotten) ?? []),
            forgottenRanges: AmbientTraceSanitizer.ranges(
                try c.decodeIfPresent([AmbientTraceRange].self, forKey: .forgottenRanges) ?? []),
            places: try c.decodeIfPresent(AmbientTraceLossyList<AmbientTracePlaceName>.self, forKey: .places)?.elements ?? [])
    }
}

extension AmbientTraceSyncResponse: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, macId, macName, cursor, events, forgotten, forgottenRanges, places, more, locked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == AmbientTraceEvent.version else { throw AmbientTraceUnclean() }
        let id = AmbientTraceSanitizer.line(try c.decode(String.self, forKey: .macId), limit: AmbientTraceSanitizer.maxDevice)
        guard let id else { throw AmbientTraceUnclean() }
        let locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        let events = try c.decodeIfPresent(AmbientTraceLossyList<AmbientTraceEvent>.self, forKey: .events)?.elements ?? []
        self.init(
            macId: id, macName: AmbientTraceSanitizer.deviceName(try c.decodeIfPresent(String.self, forKey: .macName) ?? ""),
            cursor: AmbientTraceSanitizer.cursor(try c.decodeIfPresent(Double.self, forKey: .cursor)),
            events: locked ? [] : events,
            forgotten: AmbientTraceSanitizer.ids(try c.decodeIfPresent([String].self, forKey: .forgotten) ?? []),
            forgottenRanges: AmbientTraceSanitizer.ranges(
                try c.decodeIfPresent([AmbientTraceRange].self, forKey: .forgottenRanges) ?? []),
            places: try c.decodeIfPresent(AmbientTraceLossyList<AmbientTracePlaceName>.self, forKey: .places)?.elements ?? [],
            more: try c.decodeIfPresent(Bool.self, forKey: .more) ?? false, locked: locked)
    }
}
