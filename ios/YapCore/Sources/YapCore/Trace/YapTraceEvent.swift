import Foundation

// Ambient Trace: a trace, not a recording. What was in front, where, and what this device made,
// as a few words and two times. Never a picture, a page, a link, a position or anything typed.
//
// The Mac has the same types under `AmbientTrace*` (`native/Sources/yap-helper/Trace`), and both
// test suites read `docs/fixtures/trace-v1.json`. Changing a key here means changing it there.
//
// Nothing gets in or out around the sanitizer: decoding cleans what was read, encoding cleans
// what is written, and what cannot be made clean throws.

public struct YapTraceEvent: Identifiable, Equatable, Sendable {
    public static let version = 1

    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// An app and what was open in it, on a Mac.
        case work
        /// A stay at a place.
        case place
        /// Something this iPhone made: a reference to it, never what is in it.
        case device
    }

    public enum DeviceClass: String, Codable, CaseIterable, Sendable {
        case mac, macPortable, iphone, ipad

        public var isMac: Bool { self == .mac || self == .macPortable }
    }

    public enum Depth: String, Codable, CaseIterable, Sendable {
        case metadata, topic
    }

    public enum Precision: String, Codable, CaseIterable, Sendable {
        case named, neighborhood, city, desk
    }

    public enum DeviceEventType: String, Codable, CaseIterable, Sendable {
        case snap, scan, dictation, episode, meeting
    }

    public struct Work: Equatable, Sendable {
        public var appId: String
        public var app: String
        /// The window or the document. Never set for a browser.
        public var title: String?
        /// `github.com`, for a browser whose private windows Yap can tell apart.
        public var host: String?
        /// One to three terms.
        public var topic: String?
        public var depth: Depth
        /// How many times it was left for a moment and come back to.
        public var switches: Int

        public init(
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

    public struct Place: Equatable, Sendable {
        /// A `YapTracePlaceName`, when it is one the user named.
        public var placeId: String?
        public var label: String
        public var precision: Precision
        /// The ids of the devices that were there.
        public var devices: [String]

        public init(placeId: String? = nil, label: String, precision: Precision, devices: [String]) {
            self.placeId = placeId
            self.label = label
            self.precision = precision
            self.devices = devices
        }
    }

    public struct DeviceEvent: Equatable, Sendable {
        public var type: DeviceEventType
        /// The id of the item in its own store.
        public var ref: String?
        public var count: Int?
        public var words: Int?

        public init(type: DeviceEventType, ref: String? = nil, count: Int? = nil, words: Int? = nil) {
            self.type = type
            self.ref = ref
            self.count = count
            self.words = words
        }
    }

    public var v = YapTraceEvent.version
    /// Random, and never worked out from what the event says.
    public var id: String
    public var kind: Kind
    /// Whole seconds since 1970.
    public var start: Double
    /// Nil while it goes on.
    public var end: Double?
    /// When it last changed. The highest one with an id is the event.
    public var rev: Double
    /// `start` and as long as the device it comes from keeps things.
    public var expires: Double
    public var deviceId: String
    public var deviceName: String
    public var deviceClass: DeviceClass
    public var work: Work?
    public var place: Place?
    public var device: DeviceEvent?

    public init(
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
public struct YapTracePlaceName: Identifiable, Equatable, Sendable {
    public enum Policy: String, Codable, CaseIterable, Sendable {
        case record
        /// Nothing at all is written there.
        case never
        /// Ambient and Trace pause there until it is left.
        case pause
    }

    public var id: String
    /// Empty once it is deleted.
    public var label: String
    /// An SF Symbol.
    public var symbol: String
    public var policy: Policy
    public var rev: Double
    public var deleted: Bool

    public init(
        id: String = UUID().uuidString.lowercased(), label: String, symbol: String = YapTraceSanitizer.defaultSymbol,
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
public struct YapTraceRange: Codable, Equatable, Hashable, Sendable {
    public var from: Double
    public var to: Double

    public init(from: Double, to: Double) {
        self.from = from
        self.to = to
    }
}

// MARK: - The wire

/// `POST /v1/trace`, from a paired iPhone.
public struct YapTraceSyncRequest: Equatable, Sendable {
    public static let path = "/v1/trace"
    public static let maxBodyBytes = 256 * 1024
    public static let maxEvents = 500
    public static let maxForgotten = 1_000
    public static let maxPlaces = 100

    public var v = YapTraceEvent.version
    public var deviceId: String
    public var deviceName: String
    public var deviceClass: YapTraceEvent.DeviceClass
    /// The `cursor` of the last reply: only what changed after it is asked for. 0 asks for all.
    public var cursor: Double
    public var events: [YapTraceEvent]
    public var forgotten: [String]
    public var forgottenRanges: [YapTraceRange]
    public var places: [YapTracePlaceName]

    public init(
        deviceId: String, deviceName: String, deviceClass: YapTraceEvent.DeviceClass, cursor: Double = 0,
        events: [YapTraceEvent] = [], forgotten: [String] = [], forgottenRanges: [YapTraceRange] = [],
        places: [YapTracePlaceName] = []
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

public struct YapTraceSyncResponse: Equatable, Sendable {
    public var v = YapTraceEvent.version
    public var macId: String
    public var macName: String
    public var cursor: Double
    public var events: [YapTraceEvent]
    public var forgotten: [String]
    public var forgottenRanges: [YapTraceRange]
    public var places: [YapTracePlaceName]
    /// There is more after `cursor`.
    public var more: Bool
    /// The Ambient Vault is on, so what this Mac has is not said. `events` is empty.
    public var locked: Bool

    public init(
        macId: String, macName: String, cursor: Double = 0, events: [YapTraceEvent] = [], forgotten: [String] = [],
        forgottenRanges: [YapTraceRange] = [], places: [YapTracePlaceName] = [], more: Bool = false, locked: Bool = false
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

extension YapTraceEvent.Work: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case appId, app, title, host, topic, depth, switches
    }
}

extension YapTraceEvent.Place: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case placeId, label, precision, devices
    }
}

extension YapTraceEvent.DeviceEvent: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case type, ref, count, words
    }
}

extension YapTraceEvent: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, id, kind, start, end, rev, expires, deviceId, deviceName, deviceClass, work, place, device
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == Self.version else { throw YapTraceUnclean() }
        let raw = YapTraceEvent(
            id: try c.decode(String.self, forKey: .id), kind: try c.decode(Kind.self, forKey: .kind),
            start: try c.decode(Double.self, forKey: .start), end: try c.decodeIfPresent(Double.self, forKey: .end),
            rev: try c.decode(Double.self, forKey: .rev), expires: try c.decode(Double.self, forKey: .expires),
            deviceId: try c.decode(String.self, forKey: .deviceId),
            deviceName: try c.decode(String.self, forKey: .deviceName),
            deviceClass: try c.decode(DeviceClass.self, forKey: .deviceClass),
            work: try c.decodeIfPresent(Work.self, forKey: .work),
            place: try c.decodeIfPresent(Place.self, forKey: .place),
            device: try c.decodeIfPresent(DeviceEvent.self, forKey: .device))
        guard let clean = YapTraceSanitizer.event(raw) else { throw YapTraceUnclean() }
        self = clean
    }

    public func encode(to encoder: Encoder) throws {
        guard let clean = YapTraceSanitizer.event(self) else { throw YapTraceUnclean() }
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

extension YapTracePlaceName: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, label, symbol, policy, rev, deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = YapTracePlaceName(
            id: try c.decode(String.self, forKey: .id), label: try c.decode(String.self, forKey: .label),
            symbol: try c.decode(String.self, forKey: .symbol), policy: try c.decode(Policy.self, forKey: .policy),
            rev: try c.decode(Double.self, forKey: .rev),
            deleted: try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false)
        guard let clean = YapTraceSanitizer.placeName(raw) else { throw YapTraceUnclean() }
        self = clean
    }

    public func encode(to encoder: Encoder) throws {
        guard let clean = YapTraceSanitizer.placeName(self) else { throw YapTraceUnclean() }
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
public struct YapTraceUnclean: Error, Equatable {
    public init() {}
}

/// An entry that is not fit to keep is dropped on its own, and never the whole list with it.
struct YapTraceLossyList<Element: Decodable>: Decodable {
    private struct Entry: Decodable {
        var value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    var elements: [Element]

    init(from decoder: Decoder) throws {
        elements = try decoder.singleValueContainer().decode([Entry].self).compactMap(\.value)
    }
}

extension YapTraceSyncRequest: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, deviceId, deviceName, deviceClass, cursor, events, forgotten, forgottenRanges, places
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == YapTraceEvent.version else { throw YapTraceUnclean() }
        let id = YapTraceSanitizer.line(try c.decode(String.self, forKey: .deviceId), limit: YapTraceSanitizer.maxDevice)
        guard let id else { throw YapTraceUnclean() }
        self.init(
            deviceId: id,
            deviceName: YapTraceSanitizer.deviceName(try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""),
            deviceClass: try c.decode(YapTraceEvent.DeviceClass.self, forKey: .deviceClass),
            cursor: YapTraceSanitizer.cursor(try c.decodeIfPresent(Double.self, forKey: .cursor)),
            events: try c.decodeIfPresent(YapTraceLossyList<YapTraceEvent>.self, forKey: .events)?.elements ?? [],
            forgotten: YapTraceSanitizer.ids(try c.decodeIfPresent([String].self, forKey: .forgotten) ?? []),
            forgottenRanges: YapTraceSanitizer.ranges(
                try c.decodeIfPresent([YapTraceRange].self, forKey: .forgottenRanges) ?? []),
            places: try c.decodeIfPresent(YapTraceLossyList<YapTracePlaceName>.self, forKey: .places)?.elements ?? [])
    }
}

extension YapTraceSyncResponse: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, macId, macName, cursor, events, forgotten, forgottenRanges, places, more, locked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == YapTraceEvent.version else { throw YapTraceUnclean() }
        let id = YapTraceSanitizer.line(try c.decode(String.self, forKey: .macId), limit: YapTraceSanitizer.maxDevice)
        guard let id else { throw YapTraceUnclean() }
        let locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        let events = try c.decodeIfPresent(YapTraceLossyList<YapTraceEvent>.self, forKey: .events)?.elements ?? []
        self.init(
            macId: id, macName: YapTraceSanitizer.deviceName(try c.decodeIfPresent(String.self, forKey: .macName) ?? ""),
            cursor: YapTraceSanitizer.cursor(try c.decodeIfPresent(Double.self, forKey: .cursor)),
            events: locked ? [] : events,
            forgotten: YapTraceSanitizer.ids(try c.decodeIfPresent([String].self, forKey: .forgotten) ?? []),
            forgottenRanges: YapTraceSanitizer.ranges(
                try c.decodeIfPresent([YapTraceRange].self, forKey: .forgottenRanges) ?? []),
            places: try c.decodeIfPresent(YapTraceLossyList<YapTracePlaceName>.self, forKey: .places)?.elements ?? [],
            more: try c.decodeIfPresent(Bool.self, forKey: .more) ?? false, locked: locked)
    }
}
