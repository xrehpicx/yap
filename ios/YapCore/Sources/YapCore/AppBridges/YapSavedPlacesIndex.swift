import Foundation

// Places worth going to: from a Maps link, a reel, the text in a photo or something said.
// Kept on this iPhone only, in a file of their own. Nothing is looked up: a link is read for
// what is in it, and never opened.

// MARK: - A Place

/// A place as it was found, before it is on the shelf.
public struct YapPlaceCandidate: Equatable, Sendable {
    public var name: String
    public var latitude: Double?
    public var longitude: Double?
    public var addressHint: String?

    /// `nil` without a name, an address or a position. Half a position, or one that is not on
    /// Earth, is none.
    public init?(name: String?, latitude: Double? = nil, longitude: Double? = nil, addressHint: String? = nil) {
        let address = YapBridgeText.line(addressHint, limit: 240)
        let isPlaced = YapPlaceGeometry.isValid(latitude, longitude)
        self.latitude = isPlaced ? latitude : nil
        self.longitude = isPlaced ? longitude : nil
        let position = isPlaced ? YapPlaceGeometry.text(latitude ?? 0, longitude ?? 0) : nil
        guard let name = YapBridgeText.line(name, limit: 160) ?? address ?? position else { return nil }
        self.name = name
        self.addressHint = address == name ? nil : address
    }
}

public struct YapSavedPlace: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    /// Both or neither.
    public var latitude: Double?
    public var longitude: Double?
    public var addressHint: String?
    /// The moment it came up in.
    public var sourceMomentID: UUID?
    /// Who said to go there.
    public var recommendedBySpeaker: String?
    public var savedAt: Date

    public init(
        id: UUID = UUID(),
        candidate: YapPlaceCandidate,
        sourceMomentID: UUID? = nil,
        recommendedBySpeaker: String? = nil,
        savedAt: Date
    ) {
        self.id = id
        name = candidate.name
        latitude = candidate.latitude
        longitude = candidate.longitude
        addressHint = candidate.addressHint
        self.sourceMomentID = sourceMomentID
        self.recommendedBySpeaker = YapBridgeText.line(recommendedBySpeaker, limit: 80)
        self.savedAt = savedAt
    }

    /// Read from disk as carefully as from a link.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let candidate = YapPlaceCandidate(
            name: try c.decode(String.self, forKey: .name),
            latitude: try c.decodeIfPresent(Double.self, forKey: .latitude),
            longitude: try c.decodeIfPresent(Double.self, forKey: .longitude),
            addressHint: try c.decodeIfPresent(String.self, forKey: .addressHint)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: c, debugDescription: "A place without a name")
        }
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            candidate: candidate,
            sourceMomentID: try c.decodeIfPresent(UUID.self, forKey: .sourceMomentID),
            recommendedBySpeaker: try c.decodeIfPresent(String.self, forKey: .recommendedBySpeaker),
            savedAt: try c.decode(Date.self, forKey: .savedAt)
        )
    }

    /// Directions from here, in Apple Maps.
    public var appleMapsDirectionsURL: URL {
        directions("https://maps.apple.com/", [("daddr", destination)])
    }

    /// Directions from here, in Google Maps, or on its website where it is not installed.
    public var googleMapsDirectionsURL: URL {
        directions("https://www.google.com/maps/dir/", [("api", "1"), ("destination", destination)])
    }

    /// The position when it is known. The words otherwise, for Maps to look up.
    private var destination: String {
        if let latitude, let longitude { return YapPlaceGeometry.text(latitude, longitude) }
        return [name, addressHint].compactMap { $0 }.joined(separator: ", ")
    }

    private func directions(_ base: String, _ query: [(String, String)]) -> URL {
        // Letters, digits and "-._~," only: `URLComponents` would leave a "+" as it is, and
        // Maps reads that as a space.
        var allowed = CharacterSet(charactersIn: "-._~,")
        allowed.insert(charactersIn: "a"..."z")
        allowed.insert(charactersIn: "A"..."Z")
        allowed.insert(charactersIn: "0"..."9")
        let items = query.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
        return URL(string: base + "?" + items.joined(separator: "&"))!
    }
}

enum YapPlaceGeometry {
    static func isValid(_ latitude: Double?, _ longitude: Double?) -> Bool {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite else { return false }
        // Zero, zero is in the sea, and what a link without a position says.
        return abs(latitude) <= 90 && abs(longitude) <= 180 && !(latitude == 0 && longitude == 0)
    }

    /// "37.77493,-122.41942": about a metre, with a point whatever the language.
    static func text(_ latitude: Double, _ longitude: Double) -> String {
        func number(_ value: Double) -> String {
            let rounded = (value * 100_000).rounded() / 100_000
            return String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), rounded == 0 ? 0 : rounded)
        }
        return "\(number(latitude)),\(number(longitude))"
    }

    private static let pair = YapBridgePattern(#"^\s*(?:loc:)?\s*([-+]?\d{1,3}(?:\.\d+)?)\s*,\s*([-+]?\d{1,3}(?:\.\d+)?)\s*$"#)

    /// "37.77,-122.41" and nothing else.
    static func position(_ text: String?) -> (latitude: Double, longitude: Double)? {
        guard let match = text.flatMap(pair.first(in:)), let latitude = match[1].flatMap(Double.init),
              let longitude = match[2].flatMap(Double.init), isValid(latitude, longitude) else { return nil }
        return (latitude, longitude)
    }

    /// Metres, along the surface.
    static func distance(_ a: (latitude: Double, longitude: Double), _ b: (latitude: Double, longitude: Double)) -> Double {
        let radians = Double.pi / 180
        let half = (
            latitude: sin((b.latitude - a.latitude) * radians / 2), longitude: sin((b.longitude - a.longitude) * radians / 2)
        )
        let h = half.latitude * half.latitude
            + cos(a.latitude * radians) * cos(b.latitude * radians) * half.longitude * half.longitude
        return 2 * 6_371_000 * asin(min(1, h.squareRoot()))
    }
}

// MARK: - Reading a Maps Link

public enum YapMapsLinkParser {
    private static let googleHost = YapBridgePattern(#"^(?:www\.|maps\.)?google\.(?:com|[a-z]{2}|com?\.[a-z]{2})$"#)
    private static let pin = YapBridgePattern(#"!3d(-?\d{1,3}(?:\.\d+)?)!4d(-?\d{1,3}(?:\.\d+)?)"#)
    private static let view = YapBridgePattern(#"/@(-?\d{1,3}(?:\.\d+)?),(-?\d{1,3}(?:\.\d+)?)"#)
    private static let shortHosts: Set<String> = ["maps.app.goo.gl", "goo.gl", "maps.apple"]

    /// A short link: the place is not in it, only where to ask. The app may follow it, with
    /// the user's say, and pass on where it leads.
    public static func isShortLink(_ url: URL) -> Bool {
        guard isWeb(url), let host = url.host?.lowercased() else { return false }
        return shortHosts.contains(host) || (host == "maps.apple.com" && url.path.hasPrefix("/p/"))
    }

    /// The place in an Apple Maps or Google Maps link. `nil` for any other link, and for one
    /// with no place in it.
    public static func place(from url: URL) -> YapPlaceCandidate? {
        guard isWeb(url), let host = url.host?.lowercased(),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let query = Query(parts)
        if host == "maps.apple.com" { return apple(query) }
        guard googleHost.matches(host) else { return nil }
        let isMaps = host.hasPrefix("maps.") || parts.path == "/maps" || parts.path.hasPrefix("/maps/")
        return isMaps ? google(query, path: parts.percentEncodedPath) : nil
    }

    private static func isWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && url.absoluteString.utf8.count <= YapBridgeText.linkLimit
    }

    private struct Query {
        private var values: [String: String] = [:]

        init(_ parts: URLComponents) {
            for item in parts.percentEncodedQueryItems ?? [] {
                guard let value = item.value.map(YapMapsLinkParser.decoded), !value.isEmpty else { continue }
                if values[item.name.lowercased()] == nil { values[item.name.lowercased()] = value }
            }
        }

        /// The first of `names` that is there.
        subscript(_ names: String...) -> String? {
            names.lazy.compactMap { values[$0] }.first
        }
    }

    /// In both, a "+" is a space.
    private static func decoded(_ text: String) -> String {
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    private static func apple(_ query: Query) -> YapPlaceCandidate? {
        let words = query["q", "name", "daddr"]
        // `sll` is only where the search was made from: near the place, not at it.
        let position = YapPlaceGeometry.position(query["ll", "coordinate"]) ?? YapPlaceGeometry.position(words)
        return candidate(words, position, address: query["address"])
    }

    private static func google(_ query: Query, path: String) -> YapPlaceCandidate? {
        let folders = path.split(separator: "/").map(String.init)
        var words = query["q", "query", "destination", "daddr"]
        if let index = folders.firstIndex(where: { $0 == "place" || $0 == "search" }), index + 1 < folders.count,
           !folders[index + 1].hasPrefix("@"), !folders[index + 1].hasPrefix("data=") {
            words = decoded(folders[index + 1])
        }
        func position(_ pattern: YapBridgePattern) -> (latitude: Double, longitude: Double)? {
            // The last pin is the place itself; any before it are stops on the way.
            guard let match = pattern.all(in: path.removingPercentEncoding ?? path).last else { return nil }
            return YapPlaceGeometry.position("\(match[1] ?? ""),\(match[2] ?? "")")
        }
        // The pin first: what follows the @ is only the middle of the map.
        return candidate(
            words, position(pin) ?? YapPlaceGeometry.position(words) ?? YapPlaceGeometry.position(query["ll"]) ?? position(view),
            address: nil
        )
    }

    private static func candidate(
        _ words: String?, _ position: (latitude: Double, longitude: Double)?, address: String?
    ) -> YapPlaceCandidate? {
        YapPlaceCandidate(
            name: YapPlaceGeometry.position(words) == nil ? words : nil,
            latitude: position?.latitude, longitude: position?.longitude, addressHint: address
        )
    }
}

// MARK: - The Shelf

/// The saved places, each once.
public struct YapSavedPlacesIndex: YapAppBridgeList {
    /// Past this many the ones saved longest ago go.
    public static let limit = 1_000
    /// Two places of the same name this close are one: a link's pin and a map's middle are
    /// seldom the same spot. Two branches of a café further apart are two.
    static let sameNameMetres = 150.0
    /// One known only by its position, this close to another, is that other one.
    static let samePositionMetres = 25.0

    /// Oldest first.
    private var entries: [YapSavedPlace]

    public init(places: [YapSavedPlace] = []) {
        entries = []
        for place in places.sorted(by: Self.isEarlier) { save(place) }
    }

    public init(from decoder: Decoder) throws {
        // Each was looked for among the others when it was saved: not again on every read.
        let saved = try YapBoundedList.read(YapSavedPlace.self, from: decoder, longest: Self.limit * 4).elements
        entries = saved.sorted(by: Self.isEarlier).suffix(Self.limit)
    }

    public func encode(to encoder: Encoder) throws {
        try entries.encode(to: encoder)
    }

    public var count: Int { entries.count }

    mutating func forgetOldest(_ count: Int) {
        entries.removeFirst(min(count, entries.count))
    }

    /// Newest first. None under Privacy Lock.
    public func places(isPrivacyLocked: Bool) -> [YapSavedPlace] {
        isPrivacyLocked ? [] : entries.reversed()
    }

    /// Puts a place on the shelf and returns it as it is there. One that is there already
    /// keeps its id, its name and when it was saved, and gains what it did not have.
    @discardableResult
    public mutating func save(_ place: YapSavedPlace) -> YapSavedPlace {
        if let index = match(for: place) {
            var known = entries[index]
            if known.latitude == nil {
                known.latitude = place.latitude
                known.longitude = place.longitude
            }
            if Self.isNameless(known) { known.name = place.name }
            known.addressHint = known.addressHint ?? place.addressHint
            known.sourceMomentID = known.sourceMomentID ?? place.sourceMomentID
            known.recommendedBySpeaker = known.recommendedBySpeaker ?? place.recommendedBySpeaker
            entries[index] = known
            return known
        }
        entries.insert(place, at: entries.firstIndex { Self.isEarlier(place, $0) } ?? entries.count)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        return place
    }

    @discardableResult
    public mutating func remove(id: UUID) -> Bool {
        let before = entries.count
        entries.removeAll { $0.id == id }
        return entries.count != before
    }

    private static func isEarlier(_ a: YapSavedPlace, _ b: YapSavedPlace) -> Bool {
        (a.savedAt, a.id.uuidString) < (b.savedAt, b.id.uuidString)
    }

    // MARK: The Same Place

    /// The entry `place` is, the nearest when there are several.
    private func match(for place: YapSavedPlace) -> Int? {
        if let index = entries.firstIndex(where: { $0.id == place.id }) { return index }
        let name = Self.key(place.name)
        return entries.indices.compactMap { index in
            Self.separation(entries[index], place, name: name).map { (index, $0) }
        }
        .min { $0.1 < $1.1 }?.0
    }

    /// How far apart two entries for one place are, in metres. `nil` when they are two places.
    /// `name` is the key of `b`'s.
    private static func separation(_ a: YapSavedPlace, _ b: YapSavedPlace, name: String) -> Double? {
        if let from = position(a), let to = position(b) {
            // The distance first: it is quick to work out, and rules out nearly all.
            let metres = YapPlaceGeometry.distance(from, to)
            guard metres <= sameNameMetres else { return nil }
            if key(a.name) == name { return metres }
            return (isNameless(a) || isNameless(b)) && metres <= samePositionMetres ? metres : nil
        }
        guard key(a.name) == name else { return nil }
        // Without two positions the name decides, unless the addresses say otherwise.
        if let one = a.addressHint.map(key), let other = b.addressHint.map(key),
           !one.contains(other), !other.contains(one) { return nil }
        return sameNameMetres
    }

    private static func position(_ place: YapSavedPlace) -> (latitude: Double, longitude: Double)? {
        guard let latitude = place.latitude, let longitude = place.longitude else { return nil }
        return (latitude, longitude)
    }

    private static func isNameless(_ place: YapSavedPlace) -> Bool {
        YapPlaceGeometry.position(place.name) != nil
    }

    /// "The Café Réveille" and "cafe reveille" are one name.
    private static func key(_ name: String) -> String {
        var words = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            .split { !($0.isLetter || $0.isNumber) }
        if words.count > 1, words[0] == "the" { words.removeFirst() }
        // A name made of nothing but marks is still a name of its own.
        return words.isEmpty ? name : words.joined(separator: " ")
    }
}

/// The shelf on disk. Every call throws when the file cannot be read or written, so a place
/// is never said to be saved when it is not.
public final class YapSavedPlacesStore: Sendable {
    private let file: YapAppBridgeFile<YapSavedPlacesIndex>

    public init(directory: URL) {
        file = YapAppBridgeFile(url: directory.appendingPathComponent("saved-places.json"))
    }

    public func places(isPrivacyLocked: Bool) throws -> [YapSavedPlace] {
        guard !isPrivacyLocked else { return [] }
        return try file.load()?.places(isPrivacyLocked: false) ?? []
    }

    @discardableResult
    public func save(_ place: YapSavedPlace) throws -> YapSavedPlace {
        try file.update(default: YapSavedPlacesIndex()) { $0.save(place) }
    }

    @discardableResult
    public func remove(id: UUID) throws -> Bool {
        try file.update(default: YapSavedPlacesIndex()) { $0.remove(id: id) }
    }

    public func removeAll() throws {
        try file.remove()
    }
}
