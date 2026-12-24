import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Who may look into a Dimension.
public enum YapDimensionAccess: String, Codable, CaseIterable, Sendable {
    case personal
    case group
    case `public`

    public var label: String {
        switch self {
        case .personal: return "Personal"
        case .group: return "Group"
        case .public: return "Public"
        }
    }

    public var symbol: String {
        switch self {
        case .personal: return "lock"
        case .group: return "person.2"
        case .public: return "globe"
        }
    }

    public var explanation: String {
        switch self {
        case .personal: return "Only you, on this device."
        case .group: return "The contacts you choose. End-to-end encrypted, also on the Mac that hosts it."
        case .public: return "Anybody nearby can see what’s in it, and your name on it."
        }
    }
}

/// What a room looks like, for those who may look into the Dimension.
public struct YapSpaceLook: Codable, Equatable, Sendable {
    static let maxPhotos = 40
    public var splat: YapSpaceAsset?
    /// One after another, for a walk through the room without a splat.
    public var photos: [YapSpaceAsset]

    public init(splat: YapSpaceAsset? = nil, photos: [YapSpaceAsset] = []) {
        self.splat = splat
        self.photos = photos
    }

    var isValid: Bool {
        photos.count <= Self.maxPhotos && photos.allSatisfy { $0.isValid && $0.format.isPicture }
            && (splat.map { $0.isValid && $0.format == .splat } ?? true)
    }
}

public struct YapDimension: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    static let maxMembers = 64
    static let maxPins = 500

    public let id: UUID
    public let space: String
    public let access: YapDimensionAccess
    /// The Yapper ID of whoever made it. Only they change who is in it.
    public let owner: String
    public internal(set) var name: String
    /// The Yapper IDs of a group, with that of the owner.
    public internal(set) var members: [String]
    public internal(set) var look: YapSpaceLook?
    /// Another key with every one: whoever was taken out cannot read what comes after.
    public internal(set) var epoch: Int
    public internal(set) var revision: Int
    public internal(set) var changedAt: Date

    var isValid: Bool {
        !name.isEmpty && name == YapperName.name(name) && members.count <= Self.maxMembers && Set(members).count == members.count
            && members.contains(owner) && (access == .group || members == [owner]) && (1...1_000_000).contains(epoch)
            && (1...1_000_000).contains(revision) && look?.isValid != false
    }

    /// Whoever may see it may put something into it, but into what is public only its owner.
    func mayWrite(_ author: String) -> Bool { access == .public ? author == owner : members.contains(author) }
}

/// What a Dimension is made of, before it is sealed.
struct YapDimensionContents: Codable, Equatable, Sendable, YapperSecret {
    var about: YapSpaceSigned
    var pins: [YapSpaceSigned]
}

/// A Dimension as it goes from one device to another and as a host has it. Of one that is not public nobody can
/// tell what it is called, whose it is, who is in it or how many: the keys in it are for nobody by name.
public struct YapDimensionParcel: Codable, Equatable, Sendable {
    static let maxBytes = 2 * 1_024 * 1_024
    /// As many keys as there are, up to the next of these, the rest being noise.
    static let paddedCounts = [4, 8, 16, 32, 65]

    struct Wrap: Codable, Equatable, Sendable {
        let tag: Data
        let key: Data
    }

    let id: UUID
    let space: String
    let access: YapDimensionAccess
    let epoch: Int
    let wraps: [Wrap]
    /// Sealed, unless it is public.
    let contents: Data

    var context: Data { Self.context(id, space, access, epoch) }

    static func context(_ id: UUID, _ space: String, _ access: YapDimensionAccess, _ epoch: Int) -> Data {
        YapSpaces.label("dimension") + YapSpaces.bytes(id) + Data("\(space)/\(access.rawValue)/\(epoch)".utf8)
    }

    /// The key as one person can take it out. Only the owner and that person can work out which one it is.
    private static func wrap(_ key: SymmetricKey, for shared: SymmetricKey, _ context: Data) throws -> Wrap {
        let mine = YapSpaces.derive(shared, "dimension-wrap", context)
        return Wrap(tag: tag(shared, context), key: try YapSpaces.seal(YapSpaces.bytes(key), mine, context))
    }

    private static func tag(_ shared: SymmetricKey, _ context: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: context, using: YapSpaces.derive(shared, "dimension-tag"))).prefix(12) + Data()
    }

    static func wraps(_ key: SymmetricKey, for dimension: YapDimension, _ people: [YapperCard], keys: YapperMeshKeys) throws -> [Wrap] {
        guard dimension.access != .public else { return [] }
        let context = context(dimension.id, dimension.space, dimension.access, dimension.epoch)
        var wraps = [try wrap(key, for: keys.ownDevicesKey(), context)]
        for member in dimension.members where member != dimension.owner {
            guard let card = people.first(where: { $0.yapperID == member }) else { throw YapSpaces.Failure.notAllowed }
            wraps.append(try wrap(key, for: keys.pairKey(with: card), context))
        }
        // A personal one looks like a small group.
        let count = paddedCounts.first { wraps.count <= $0 } ?? wraps.count
        while wraps.count < count { wraps.append(Wrap(tag: noise(12), key: noise(wraps[0].key.count))) }
        return wraps.sorted { $0.tag.lexicographicallyPrecedes($1.tag) }
    }

    private static func noise(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    init(_ dimension: YapDimension, wraps: [Wrap], contents: YapDimensionContents, key: SymmetricKey?) throws {
        id = dimension.id
        space = dimension.space
        access = dimension.access
        epoch = dimension.epoch
        self.wraps = wraps
        let plain = try YapSpaces.encode(contents)
        guard plain.count <= Self.maxBytes else { throw YapSpaces.Failure.tooLarge }
        if access == .public { self.contents = plain } else {
            guard let key else { throw YapSpaces.Failure.notAllowed }
            self.contents = try YapSpaces.seal(plain, key, Self.context(dimension.id, dimension.space, dimension.access, dimension.epoch))
        }
    }

    /// The key, for somebody who may have it. Nil when this is not for them, which says no more than that.
    func key(_ people: YapSpacePeople) -> SymmetricKey? {
        guard access != .public else { return nil }
        let context = context
        for shared in [people.keys.ownDevicesKey()] + people.contacts.compactMap({ try? people.keys.pairKey(with: $0) }) {
            let tag = Self.tag(shared, context)
            for wrap in wraps where wrap.tag == tag {
                if let key = try? YapSpaces.open(wrap.key, YapSpaces.derive(shared, "dimension-wrap", context), context), key.count == 32 {
                    return SymmetricKey(data: key)
                }
            }
        }
        return nil
    }

    func open(_ key: SymmetricKey?) throws -> YapDimensionContents {
        guard contents.count <= Self.maxBytes + 64 else { throw YapSpaces.Failure.tooLarge }
        if access == .public { return try YapSpaces.decode(YapDimensionContents.self, contents) }
        guard let key else { throw YapSpaces.Failure.notAllowed }
        return try YapSpaces.decode(YapDimensionContents.self, YapSpaces.open(contents, key, context))
    }
}

/// Who this device is and whom it knows, as long as Privacy Lock is off.
public struct YapSpacePeople: Sendable, YapperSecret {
    public let keys: YapperMeshKeys
    public let contacts: [YapperCard]
    public var me: String { keys.card.yapperID }

    public init(keys: YapperMeshKeys, contacts: [YapperCard]) {
        self.keys = keys
        self.contacts = contacts
    }
}

/// A Dimension that is open: what is in it, and what it takes to pass it on. A value with its rules, so that two
/// devices that have seen the same things have the same Dimension, in whatever order they came.
struct YapDimensionState: Sendable, YapperSecret {
    private(set) var dimension: YapDimension
    private(set) var ownerCard: YapperCard
    private(set) var pins: [UUID: YapSpacePin] = [:]
    /// The cards of those who wrote something, for their names.
    private(set) var cards: [String: YapperCard] = [:]
    private var about: YapSpaceSigned
    private var signed: [UUID: YapSpaceSigned] = [:]
    private(set) var key: SymmetricKey?
    private var wraps: [YapDimensionParcel.Wrap]

    private static func context(_ id: UUID, _ space: String) -> Data { YapSpaces.bytes(id) + Data(space.utf8) }

    // MARK: Made here

    init(
        name: String, access: YapDimensionAccess, members: [YapperCard], space: String, people: YapSpacePeople, now: Date
    ) throws {
        let me = people.me
        let made = YapDimension(
            id: UUID(), space: space, access: access, owner: me, name: YapperName.name(name),
            members: access == .group ? [me] + members.map(\.yapperID).filter { $0 != me }.sorted() : [me], look: nil, epoch: 1, revision: 1,
            changedAt: now)
        guard made.isValid else { throw YapSpaces.Failure.malformed }
        dimension = made
        ownerCard = people.keys.card
        key = access == .public ? nil : SymmetricKey(size: .bits256)
        wraps = try key.map { try YapDimensionParcel.wraps($0, for: made, members, keys: people.keys) } ?? []
        about = try YapSpaceSigned(made, context: Self.context(made.id, space), keys: people.keys)
        cards[me] = people.keys.card
    }

    /// Only by its owner. With somebody taken out there is a new key, and what they could read before is all they have.
    mutating func change(
        name: String? = nil, members: [YapperCard]? = nil, look: YapSpaceLook?? = nil, people: YapSpacePeople, now: Date
    ) throws {
        guard dimension.owner == people.me else { throw YapSpaces.Failure.notAllowed }
        var next = dimension
        if let name { next.name = YapperName.name(name) }
        if let look { next.look = look }
        if let members, next.access == .group {
            next.members = [people.me] + members.map(\.yapperID).filter { $0 != people.me }.sorted()
        }
        next.revision += 1
        next.changedAt = now
        var key = key, wraps = wraps
        if next.members != dimension.members {
            next.epoch += 1
            let new = SymmetricKey(size: .bits256)
            key = new
            wraps = try YapDimensionParcel.wraps(new, for: next, members ?? [], keys: people.keys)
        }
        guard next.isValid else { throw YapSpaces.Failure.malformed }
        about = try YapSpaceSigned(next, context: Self.context(next.id, next.space), keys: people.keys)
        (dimension, self.key, self.wraps) = (next, key, wraps)
        dropStrangers()
    }

    /// One's own pin, new or as it is now.
    mutating func put(_ pin: YapSpacePin, people: YapSpacePeople) throws {
        guard pin.author == people.me, dimension.mayWrite(people.me), pins[pin.id].map({ $0.author == people.me }) ?? true
        else { throw YapSpaces.Failure.notAllowed }
        guard pin.isValid else { throw YapSpaces.Failure.malformed }
        guard pins[pin.id] != nil || pins.count < YapDimension.maxPins else { throw YapSpaces.Failure.full }
        signed[pin.id] = try YapSpaceSigned(pin, context: Self.context(dimension.id, dimension.space), keys: people.keys)
        pins[pin.id] = pin
        cards[people.me] = people.keys.card
    }

    // MARK: From somebody else

    /// Throws unless it is for this person and everything about it is signed by its owner.
    init(_ parcel: YapDimensionParcel, people: YapSpacePeople, key known: SymmetricKey? = nil) throws {
        let key = known ?? parcel.key(people)
        let contents = try parcel.open(key), context = Self.context(parcel.id, parcel.space)
        let dimension = try contents.about.read(YapDimension.self, context: context) { $0.changedAt }
        guard dimension.id == parcel.id, dimension.space == parcel.space, dimension.access == parcel.access, dimension.epoch == parcel.epoch,
              dimension.owner == contents.about.card.yapperID, dimension.isValid else { throw YapSpaces.Failure.notAuthentic }
        // The key is for whoever is in the group as its owner has it, and a card in it that nobody here knows is no reason to believe it.
        guard dimension.access == .public || dimension.members.contains(people.me),
              dimension.access != .personal || dimension.owner == people.me else { throw YapSpaces.Failure.notAllowed }
        self.dimension = dimension
        ownerCard = contents.about.card
        about = contents.about
        self.key = key
        wraps = parcel.wraps
        cards[dimension.owner] = contents.about.card
        take(contents.pins)
    }

    /// One at a time: one that is not right does not take the others with it.
    private mutating func take(_ pins: [YapSpaceSigned]) {
        let context = Self.context(dimension.id, dimension.space)
        for one in pins {
            guard let pin = try? one.read(YapSpacePin.self, context: context, writtenAt: { $0.changedAt }) else { continue }
            take(pin, one)
        }
    }

    private mutating func take(_ pin: YapSpacePin, _ one: YapSpaceSigned) {
        guard pin.author == one.card.yapperID, dimension.mayWrite(pin.author), pin.isValid else { return }
        if let mine = pins[pin.id], let had = signed[pin.id] {
            // Of two by one author the later one. At the same time on two devices, any rule will do that both follow.
            guard mine.author == pin.author else { return }
            guard (pin.revision, one.signature.base64EncodedString()) > (mine.revision, had.signature.base64EncodedString()) else { return }
        } else { guard self.pins.count < YapDimension.maxPins else { return } }
        self.pins[pin.id] = pin
        signed[pin.id] = one
        cards[pin.author] = one.card
    }

    /// What two devices have of one Dimension, put together. Whether anything here is another now.
    @discardableResult
    mutating func merge(_ other: YapDimensionState) -> Bool {
        guard other.dimension.id == dimension.id, other.dimension.owner == dimension.owner, other.dimension.space == dimension.space,
              other.dimension.access == dimension.access else { return false }
        let before = (dimension, pins)
        let theirs = (other.dimension.revision, other.about.signature.base64EncodedString())
        if theirs > (dimension.revision, about.signature.base64EncodedString()) {
            (dimension, ownerCard, about, key, wraps) = (other.dimension, other.ownerCard, other.about, other.key, other.wraps)
            dropStrangers()
        }
        for (id, pin) in other.pins { if let one = other.signed[id] { take(pin, one) } }
        return before.0 != dimension || before.1 != pins
    }

    /// Whoever is not in the group any more has nothing in it any more.
    private mutating func dropStrangers() {
        pins = pins.filter { dimension.mayWrite($0.value.author) }
        signed = signed.filter { pins[$0.key] != nil }
    }

    /// Those that were only here as long as their author was.
    mutating func letGo(_ isGone: (YapSpacePin) -> Bool) {
        for (id, pin) in pins where isGone(pin) { (pins[id], signed[id]) = (nil, nil) }
    }

    // MARK: Passing on

    /// - Parameter isWanted: which pins go along.
    func parcel(_ isWanted: (YapSpacePin) -> Bool = { _ in true }) throws -> YapDimensionParcel {
        let kept = pins.values.filter(isWanted).sorted { $0.id.uuidString < $1.id.uuidString }.compactMap { signed[$0.id] }
        return try YapDimensionParcel(dimension, wraps: wraps, contents: .init(about: about, pins: kept), key: key)
    }

    /// Every file that is needed to show it.
    func assets(_ isWanted: (YapSpacePin) -> Bool = { _ in true }) -> Set<YapSpaceAsset> {
        var assets = Set(pins.values.filter { !$0.isRemoved && isWanted($0) }.compactMap(\.content.asset))
        if let look = dimension.look { assets.formUnion(look.photos + [look.splat].compactMap { $0 }) }
        return assets
    }

    // MARK: Being there

    /// Says that a person is in the Space now, to those who can look into this Dimension and to nobody else.
    struct Beat: Codable, Equatable, Sendable {
        let author: String
        let at: Date
        let isLeaving: Bool
    }

    func beat(people: YapSpacePeople, isLeaving: Bool = false, now: Date) throws -> Data {
        guard let key, dimension.access == .group else { throw YapSpaces.Failure.notAllowed }
        let context = Self.context(dimension.id, dimension.space) + YapSpaces.label("beat")
        let one = try YapSpaceSigned(Beat(author: people.me, at: now, isLeaving: isLeaving), context: context, keys: people.keys)
        return try YapSpaces.seal(YapSpaces.encode(one), key, context)
    }

    func read(beat data: Data, now: Date) -> Beat? {
        let context = Self.context(dimension.id, dimension.space) + YapSpaces.label("beat")
        guard data.count <= 4_096, let key, let plain = try? YapSpaces.open(data, key, context),
              let one = try? YapSpaces.decode(YapSpaceSigned.self, plain),
              let beat = try? one.read(Beat.self, context: context, writtenAt: { $0.at }),
              beat.author == one.card.yapperID, dimension.members.contains(beat.author),
              abs(now.timeIntervalSince(beat.at)) < YapSpacePresence.lifetime else { return nil }
        return beat
    }
}
