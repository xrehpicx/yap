import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What becomes of the photos a splat was made from. Asked once, with the first answer chosen already.
public enum YapSplatPhotoChoice: String, Codable, CaseIterable, Sendable {
    /// So that a better trainer can make the room again.
    case keepEncrypted
    case discard

    public static let preselected = YapSplatPhotoChoice.keepEncrypted

    public var label: String {
        switch self {
        case .keepEncrypted: return "Keep, encrypted"
        case .discard: return "Don’t keep"
        }
    }

    public var explanation: String {
        switch self {
        case .keepEncrypted: return "On this Mac only. A better trainer can rebuild the room from them later."
        case .discard: return "Yap keeps the 3D room and none of its photos."
        }
    }
}

/// Whether this device may show others anything at all. One function decides, and nobody else starts a host.
public enum YapSpaceHosting {
    /// What cannot be told counts as a reason not to.
    public static func isAllowed(isPrivacyLocked: Bool?, isGhost: Bool?, isHostOn: Bool?) -> Bool {
        isPrivacyLocked == false && isGhost == false && isHostOn == true
    }
}

/// A Space as the screen has it.
public struct YapSpaceRoom: Identifiable, Equatable, Sendable {
    public let space: YapSpace
    /// Made here: this device has the key it is signed with.
    public let isMine: Bool
    /// Passed on to whoever is near while this device hosts.
    public let isShared: Bool
    public var dimensions: [YapDimension]
    public var id: String { space.id }
}

/// A Space that somebody nearby shows, and that is not kept here yet.
public struct YapSpaceOffer: Identifiable, Equatable, Sendable {
    public let space: YapSpace
    /// Those this person may look into.
    public let dimensions: Int
    public var id: String { space.id }
}

/// Everything a host tells whoever asks. All of it is open or sealed for others: it may be read by anybody.
public struct YapSpaceCatalog: Codable, Equatable, Sendable {
    static let maxBytes = 16 * 1_024 * 1_024
    static let maxSpaces = 64
    static let maxParcels = 512

    struct Entry: Codable, Equatable, Sendable {
        let record: YapSpaceRecord
        let lease: YapSpaceLease
    }

    struct Beat: Codable, Equatable, Sendable {
        let dimension: UUID
        let data: Data
    }

    var spaces: [Entry]
    var parcels: [YapDimensionParcel]
    var beats: [Beat]

    public var data: Data { get throws { try YapSpaces.encode(self) } }
    public var spaceIDs: Set<String> { Set(spaces.compactMap { (try? $0.record.read())?.id }) }

    public init(data: Data) throws {
        guard data.count <= Self.maxBytes else { throw YapSpaces.Failure.tooLarge }
        self = try YapSpaces.decode(Self.self, data)
        guard spaces.count <= Self.maxSpaces, parcels.count <= Self.maxParcels, beats.count <= Self.maxParcels
        else { throw YapSpaces.Failure.tooLarge }
    }

    init(spaces: [Entry], parcels: [YapDimensionParcel], beats: [Beat]) {
        self.spaces = spaces
        self.parcels = parcels
        self.beats = beats
    }
}

/// The Spaces on this device: what is kept, what may be shown to others, and what of theirs is taken in.
///
/// Everything goes through one lock and through `YapSpaceGate`, which is asked before anything is read and again
/// before anything is given out. `lock()` leaves nothing in memory. Files are sealed with a key from the Keychain.
public final class YapSpaceEngine: @unchecked Sendable {
    public static let keychainService = "com.yap-dictate.spaces"
    static let keyAccount = "file-key"
    static let indexName = "spaces.sealed"
    private static let assetPrefix = "a-"

    private struct Kept: Codable {
        var record: YapSpaceRecord
        /// Only where it was made.
        var key: Data?
        /// Signs the leases of this device for this Space.
        var carrier: Data
        var isShared: Bool
        /// The name of a first Dimension that waits for this person to have a Yapper ID.
        var first: String?
    }

    private struct Index: Codable {
        struct Dimension: Codable {
            var parcel: YapDimensionParcel
            var key: Data?
        }

        var owner: String?
        var spaces: [Kept] = []
        var dimensions: [Dimension] = []
        var isHostOn = false
        var splatPhotos: YapSplatPhotoChoice?
        /// Photos a splat was made from, by dimension. They stay on this device.
        var sources: [UUID: [YapSpaceAsset]] = [:]
        /// Raw LiDAR + RGB scan capture bundles (`.yapscan`), by Space ID. They stay encrypted on this device.
        var scanBundles: [String: YapSpaceAsset]?
        /// Device-local encrypted visual + HMAC place signatures for instant Space recognition. Never synced.
        var signatures: [String: YapSpaceSignature]?
        var tables: [YapTableRecord] = []
        /// Dimensions that were deleted here, so that a host does not bring them back.
        var removed: Set<UUID> = []
    }

    private struct Session {
        var index: Index
        var key: SymmetricKey
        var people: YapSpacePeople?
        var spaces: [String: YapSpace] = [:]
        var dimensions: [UUID: YapDimensionState] = [:]
    }

    private let gate: YapSpaceGate
    private let files: YapSpaceFiling
    private let secrets: YapperSecretStoring
    private let people: @Sendable () throws -> YapSpacePeople?
    private let clock: @Sendable () -> Date
    private let mutex = NSRecursiveLock()

    // All of this under `mutex`.
    private var session: Session?
    private var presence = YapSpacePresence()
    /// The Spaces this person is in now.
    private var here: Set<String> = []
    /// What others show now. In memory only.
    private var nearby: [String: (entry: YapSpaceCatalog.Entry, space: YapSpace, parcels: [UUID: YapDimensionParcel])] = [:]
    private var beats: [UUID: [String: Data]] = [:]
    private var changed: (@Sendable () -> Void)?

    /// - Parameter people: reads the vault. Nil for somebody without a Yapper ID, and throws under Privacy Lock.
    public init(
        gate: YapSpaceGate, files: YapSpaceFiling, secrets: YapperSecretStoring, people: @escaping @Sendable () throws -> YapSpacePeople?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.gate = gate
        self.files = files
        self.secrets = secrets
        self.people = people
        clock = now
    }

    public func observe(_ body: (@Sendable () -> Void)?) { mutex.withLock { changed = body } }

    private var now: Date { YapSpaces.whole(clock()) }

    // MARK: - Privacy Lock

    /// When this returns nothing is in memory, and nothing is given out until `unlock`.
    public func lock() {
        gate.say(true)
        mutex.withLock { drop() }
    }

    public func unlock() { gate.say(false) }

    private func drop() {
        session = nil
        nearby = [:]
        beats = [:]
        here = []
        presence = YapSpacePresence()
    }

    /// Somebody made a Yapper ID, or a contact came or went. What is only in memory stays.
    public func reloadPeople() {
        mutex.withLock {
            guard !gate.isLocked, let old = session, let now = try? people() else { return }
            guard old.people?.me != now.me || old.people?.contacts != now.contacts, var next = try? load() else { return }
            if old.people?.me == now.me {
                for (id, state) in old.dimensions where next.dimensions[id]?.merge(state) == nil { next.dimensions[id] = state }
            }
            session = next
        }
    }

    /// Whether anything is held in memory. For tests.
    var isHolding: Bool { mutex.withLock { session != nil || !nearby.isEmpty || !beats.isEmpty } }

    /// Every use of what is kept goes through here, and is thrown away when the lock came on meanwhile.
    private func perform<T>(saves: Bool = false, _ body: (inout Session) throws -> T) throws -> T {
        let (value, tell) = try mutex.withLock { () -> (T, (@Sendable () -> Void)?) in
            guard !gate.isLocked else {
                drop()
                throw YapSpaces.Failure.locked
            }
            var session = try self.session ?? load()
            let isGiven = giveFirstDimensions(&session)
            let value = try body(&session)
            // Without a wish of its own to write, a full disk is no reason not to read.
            if saves { try save(&session) } else if isGiven { try? save(&session) }
            guard !gate.isLocked else {
                drop()
                throw YapSpaces.Failure.locked
            }
            self.session = session
            return (value, saves ? changed : nil)
        }
        tell?()
        return value
    }

    /// A room that was scanned by somebody without a Yapper ID gets its Dimension as soon as there is one.
    private func giveFirstDimensions(_ session: inout Session) -> Bool {
        guard let people = session.people else { return false }
        var isGiven = false
        for place in session.index.spaces.indices {
            guard let name = session.index.spaces[place].first, let space = try? session.index.spaces[place].record.read(),
                  session.dimensions.count < YapSpaceCatalog.maxParcels,
                  let state = try? YapDimensionState(name: name, access: .personal, members: [], space: space.id, people: people, now: now)
            else { continue }
            session.dimensions[state.dimension.id] = state
            session.index.spaces[place].first = nil
            isGiven = true
        }
        return isGiven
    }

    // MARK: - The file

    private func load() throws -> Session {
        let known: YapSpacePeople?
        do { known = try people() } catch {
            throw gate.isLocked ? YapSpaces.Failure.locked : YapSpaces.Failure.unreadable
        }
        let saved = try files.read(Self.indexName), kept = try secrets.secret(Self.keyAccount)
        guard let saved else {
            let key = kept.map { SymmetricKey(data: $0) } ?? SymmetricKey(size: .bits256)
            if kept == nil { try secrets.save(YapSpaces.bytes(key), Self.keyAccount) }
            return Session(index: Index(owner: known?.me), key: key, people: known)
        }
        // A file without its key is left as it is: nothing is written over it.
        guard let kept, let plain = try? YapSpaces.open(saved, SymmetricKey(data: kept), YapSpaces.label("index")),
              let index = try? YapSpaces.decode(Index.self, plain) else { throw YapSpaces.Failure.unreadable }
        var session = Session(index: index, key: SymmetricKey(data: kept), people: known)
        for one in index.spaces { if let space = try? one.record.read() { session.spaces[space.id] = space } }
        // Without the ID they were made for, or with another one, they stay shut and are kept.
        if let known, index.owner == nil || index.owner == known.me {
            for one in index.dimensions {
                if let state = try? YapDimensionState(one.parcel, people: known, key: one.key.map { SymmetricKey(data: $0) }) {
                    session.dimensions[one.parcel.id] = state
                }
            }
        }
        return session
    }

    private func save(_ session: inout Session) throws {
        let me = session.people?.me
        let open = try session.dimensions.values.sorted { $0.dimension.id.uuidString < $1.dimension.id.uuidString }.map { state in
            Index.Dimension(
                parcel: try state.parcel { YapSpacePinRules.isKept($0, access: state.dimension.access, me: me) },
                key: state.key.map(YapSpaces.bytes))
        }
        // Those that cannot be opened now are not lost for it.
        let removed = session.index.removed
        let shut = session.index.dimensions.filter { one in
            session.dimensions[one.parcel.id] == nil && !removed.contains(one.parcel.id)
        }
        session.index.dimensions = open + shut
        if session.index.owner == nil { session.index.owner = me }
        let data = try YapSpaces.seal(YapSpaces.encode(session.index), session.key, YapSpaces.label("index"))
        guard !gate.isLocked else { throw YapSpaces.Failure.locked }
        try files.write(data, Self.indexName)
    }

    // MARK: - For the screen

    public struct Contents: Equatable, Sendable {
        public var rooms: [YapSpaceRoom] = []
        public var nearby: [YapSpaceOffer] = []
        public var tables: [YapTableRecord] = []
        public var isHostOn = false
        public var splatPhotos: YapSplatPhotoChoice?
        public var hasIdentity = false

        public init() {}
    }

    public func contents() throws -> Contents {
        try perform { session in
            var contents = Contents()
            contents.rooms = session.index.spaces.compactMap { kept -> YapSpaceRoom? in
                guard let space = try? kept.record.read() else { return nil }
                return YapSpaceRoom(
                    space: space, isMine: kept.key != nil, isShared: kept.isShared,
                    dimensions: session.dimensions.values.map(\.dimension).filter { $0.space == space.id }.sorted { Self.order($0) < Self.order($1) })
            }
            contents.nearby = nearby.values.filter { session.spaces[$0.space.id] == nil && $0.entry.lease.isGood(for: $0.entry.record, now: now) }
                .map { one in
                    let people = session.people
                    let count = one.parcels.values.filter { parcel in people.map { (try? YapDimensionState(parcel, people: $0)) != nil } ?? false }.count
                    return YapSpaceOffer(space: one.space, dimensions: count)
                }
                .sorted { ($0.space.name, $0.id) < ($1.space.name, $1.id) }
            contents.tables = session.index.tables
            contents.isHostOn = session.index.isHostOn
            contents.splatPhotos = session.index.splatPhotos
            contents.hasIdentity = session.people != nil
            return contents
        }
    }

    private static func order(_ dimension: YapDimension) -> (Int, String, String) {
        (YapDimensionAccess.allCases.firstIndex(of: dimension.access) ?? 0, dimension.name.lowercased(), dimension.id.uuidString)
    }

    /// The pins of a Dimension that are there for this person now.
    public func pins(in dimension: UUID) throws -> [YapSpacePin] {
        try perform { session in
            guard let state = session.dimensions[dimension] else { throw YapSpaces.Failure.notHere }
            let now = now
            return state.pins.values.filter {
                YapSpacePinRules.isShown($0, access: state.dimension.access, me: session.people?.me, present: presence, now: now)
            }.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        }
    }

    /// Whose pin it is, by their card.
    public func author(of pin: YapSpacePin, in dimension: UUID) throws -> YapperCard? {
        try perform { $0.dimensions[dimension]?.cards[pin.author] }
    }

    public var me: String? { try? perform { $0.people?.me } }

    // MARK: - Spaces

    /// - Parameter personal: the name of a first Dimension, for this person alone. It is there in the same moment as the
    ///   Space, so nobody ever sees one without the other. Somebody without a Yapper ID has the room, and gets it later.
    @discardableResult
    public func addSpace(
        name: String, planes: [YapSpacePlane] = YapSpacePlane.room(), objects: [YapSpaceObject] = [], map: YapSpaceAsset? = nil, personal: String? = nil
    ) throws -> YapSpace {
        try perform(saves: true) { session in
            guard session.spaces.count < YapSpaceCatalog.maxSpaces else { throw YapSpaces.Failure.full }
            let key = Curve25519.Signing.PrivateKey()
            let space = try YapSpace(
                id: YapSpace.id(of: key.publicKey.rawRepresentation), name: name, planes: planes, objects: objects, map: map, createdAt: now)
            session.index.spaces.append(Kept(
                record: try YapSpaceRecord(space, signedBy: key), key: key.rawRepresentation,
                carrier: Curve25519.Signing.PrivateKey().rawRepresentation, isShared: true, first: personal))
            session.spaces[space.id] = space
            _ = giveFirstDimensions(&session)
            return space
        }
    }

    /// Only where it was made. Everybody else has it as it was signed.
    ///
    /// - Parameters:
    ///   - map: another one, `.some(nil)` for none any more, or nil for the one there is.
    ///   - movesPins: the room was measured from another point, so nothing in it is where it was. This person's pins
    ///     are put up again on what is there now; those of others are signed by them, and stay.
    public func changeSpace(
        _ id: String, name: String? = nil, planes: [YapSpacePlane]? = nil, objects: [YapSpaceObject]? = nil, map: YapSpaceAsset?? = nil,
        movesPins: Bool = false
    ) throws {
        try perform(saves: true) { session in
            guard let place = session.index.spaces.firstIndex(where: { (try? $0.record.read())?.id == id }), let space = session.spaces[id]
            else { throw YapSpaces.Failure.notHere }
            guard let raw = session.index.spaces[place].key, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
            else { throw YapSpaces.Failure.notAllowed }
            let next = try space.changed(name: name, planes: planes, objects: objects, map: map)
            session.index.spaces[place].record = try YapSpaceRecord(next, signedBy: key)
            session.spaces[id] = next
            guard movesPins, let people = session.people else { return }
            let surfaces = next.surfaces
            for (dimension, state) in session.dimensions where state.dimension.space == id {
                var state = state, counts: [YapSpaceSurface: Int] = [:]
                let mine = state.pins.values.filter { $0.author == people.me && !$0.isRemoved }
                for var pin in mine.sorted(by: { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }) {
                    let place = YapSpacePlacement.next(
                        pin.content, on: pin.surface, in: surfaces, beside: counts[pin.surface, default: 0], around: next.objects)
                    counts[pin.surface, default: 0] += 1
                    pin.place = place.scaled(to: pin.place.scale)
                    pin.changedAt = now
                    pin.revision += 1
                    try? state.put(pin, people: people)
                }
                session.dimensions[dimension] = state
            }
        }
        // The map before this one.
        if map != nil { try? tidyAssets() }
    }

    /// Whether this one is passed on while this device hosts. Anybody may, also with one that somebody else made.
    public func setShared(_ id: String, _ isShared: Bool) throws {
        try perform(saves: true) { session in
            for place in session.index.spaces.indices where (try? session.index.spaces[place].record.read())?.id == id {
                session.index.spaces[place].isShared = isShared
            }
        }
    }

    /// From this device. Those who have it keep it.
    public func removeSpace(_ id: String) throws {
        try perform(saves: true) { session in
            let gone = session.dimensions.values.filter { $0.dimension.space == id }.map(\.dimension.id)
            session.index.removed.formUnion(gone + session.index.dimensions.filter { $0.parcel.space == id }.map(\.parcel.id))
            for one in gone { session.dimensions[one] = nil }
            session.index.spaces.removeAll { (try? $0.record.read())?.id == id }
            session.spaces[id] = nil
            session.index.scanBundles?[id] = nil
            session.index.signatures?[id] = nil
            for one in session.index.removed { session.index.sources[one] = nil }
        }
        try? tidyAssets()
    }

    // MARK: - Dimensions

    private static func people(_ session: Session) throws -> YapSpacePeople {
        guard let people = session.people else { throw YapSpaces.Failure.noIdentity }
        return people
    }

    /// - Parameter members: contacts, for a group.
    @discardableResult
    public func addDimension(_ name: String, access: YapDimensionAccess, members: [YapperCard] = [], in space: String) throws -> YapDimension {
        try perform(saves: true) { session in
            guard session.spaces[space] != nil else { throw YapSpaces.Failure.notHere }
            guard session.dimensions.count < YapSpaceCatalog.maxParcels else { throw YapSpaces.Failure.full }
            guard access != .group || !members.isEmpty else { throw YapSpaces.Failure.malformed }
            let state = try YapDimensionState(
                name: name, access: access, members: members, space: space, people: Self.people(session), now: now)
            session.dimensions[state.dimension.id] = state
            return state.dimension
        }
    }

    public func changeDimension(_ id: UUID, name: String? = nil, members: [YapperCard]? = nil, look: YapSpaceLook?? = nil) throws {
        try change(id) { try $0.change(name: name, members: members, look: look, people: $1, now: $2) }
    }

    public func removeDimension(_ id: UUID) throws {
        try perform(saves: true) { session in
            session.index.removed.insert(id)
            session.dimensions[id] = nil
            session.index.sources[id] = nil
        }
        try? tidyAssets()
    }

    private func change(_ id: UUID, _ body: (inout YapDimensionState, YapSpacePeople, Date) throws -> Void) throws {
        try perform(saves: true) { session in
            guard var state = session.dimensions[id] else { throw YapSpaces.Failure.notHere }
            try body(&state, Self.people(session), now)
            session.dimensions[id] = state
        }
    }

    // MARK: - Pins

    @discardableResult
    public func addPin(
        _ content: YapSpacePin.Content, title: String = "", surface: YapSpaceSurface, place: YapSpaceTransform, in dimension: UUID,
        _ choose: (inout YapSpacePin) -> Void = { _ in }
    ) throws -> YapSpacePin {
        var made: YapSpacePin?
        try change(dimension) { state, people, now in
            var pin = YapSpacePin(
                author: people.me, title: YapperName.name(title), content: content, surface: surface, place: place, now: now)
            choose(&pin)
            try state.put(pin, people: people)
            made = pin
        }
        return made!
    }

    /// Only one's own.
    public func changePin(_ id: UUID, in dimension: UUID, _ body: (inout YapSpacePin) -> Void) throws {
        try change(dimension) { state, people, now in
            guard var pin = state.pins[id], !pin.isRemoved else { throw YapSpaces.Failure.notHere }
            body(&pin)
            pin.title = YapperName.name(pin.title)
            pin.changedAt = now
            pin.revision += 1
            try state.put(pin, people: people)
        }
    }

    public func removePin(_ id: UUID, in dimension: UUID) throws {
        try change(dimension) { state, people, now in
            guard let pin = state.pins[id] else { throw YapSpaces.Failure.notHere }
            try state.put(pin.removed(now: now), people: people)
        }
        try? tidyAssets()
    }

    // MARK: - Files

    private func assetName(_ hash: String) -> String { Self.assetPrefix + hash }

    public func keep(_ data: Data, _ format: YapSpaceAsset.Format) throws -> YapSpaceAsset {
        let asset = try YapSpaceAsset(data, format)
        try perform { session in try write(data, asset, session) }
        return asset
    }

    private func write(_ data: Data, _ asset: YapSpaceAsset, _ session: Session) throws {
        guard try files.read(assetName(asset.hash)) == nil else { return }
        let sealed = try YapSpaces.seal(data, YapSpaces.derive(session.key, "asset"), Data(asset.hash.utf8))
        guard !gate.isLocked else { throw YapSpaces.Failure.locked }
        try files.write(sealed, assetName(asset.hash))
    }

    private func read(_ asset: YapSpaceAsset, _ session: Session) throws -> Data {
        guard let sealed = try files.read(assetName(asset.hash)) else { throw YapSpaces.Failure.notHere }
        let data = try YapSpaces.open(sealed, YapSpaces.derive(session.key, "asset"), Data(asset.hash.utf8))
        guard asset.isOf(data) else { throw YapSpaces.Failure.unreadable }
        return data
    }

    public func data(of asset: YapSpaceAsset) throws -> Data { try perform { try read(asset, $0) } }

    public func isHere(_ asset: YapSpaceAsset) -> Bool {
        (try? perform { _ in try files.names().contains(assetName(asset.hash)) }) ?? false
    }

    /// Files that nothing shows any more.
    func tidyAssets() throws {
        try perform { session in
            // While something here cannot be opened nobody knows what it needs.
            guard session.index.dimensions.allSatisfy({ session.dimensions[$0.parcel.id] != nil }) else { return }
            var needed = Set(session.dimensions.values.flatMap { $0.assets() }.map(\.hash))
            needed.formUnion(session.spaces.values.compactMap(\.map?.hash))
            needed.formUnion(session.index.sources.values.flatMap { $0 }.map(\.hash))
            if let bundles = session.index.scanBundles { needed.formUnion(bundles.values.map(\.hash)) }
            needed.formUnion(session.index.tables.flatMap(\.assets).map(\.hash))
            for name in try files.names() where name.hasPrefix(Self.assetPrefix) && !needed.contains(String(name.dropFirst(Self.assetPrefix.count))) {
                try files.remove(name)
            }
        }
    }

    // MARK: - Splats

    public func setSplatPhotos(_ choice: YapSplatPhotoChoice) throws { try perform(saves: true) { $0.index.splatPhotos = choice } }

    /// The photos a splat was made from, when they are to be kept. Before somebody has answered they are not.
    public func keepSources(_ photos: [Data], of dimension: UUID) throws {
        guard try perform({ $0.index.splatPhotos }) == .keepEncrypted else { return }
        let kept = try photos.map { try keep($0, $0.starts(with: [0x89]) ? .png : .jpeg) }
        try perform(saves: true) { $0.index.sources[dimension] = kept }
    }

    public func sources(of dimension: UUID) throws -> [YapSpaceAsset] { try perform { $0.index.sources[dimension] ?? [] } }

    /// Stores a device-local encrypted raw RGB-D capture bundle (`.yapscan`) for offline 3DGS inspection.
    @discardableResult
    public func keepScanBundle(_ data: Data, for space: String) throws -> YapSpaceAsset {
        let asset = try keep(data, .yapscan)
        try perform(saves: true) { session in
            var bundles = session.index.scanBundles ?? [:]
            bundles[space] = asset
            session.index.scanBundles = bundles
        }
        try? tidyAssets()
        return asset
    }

    public func scanBundle(for space: String) throws -> YapSpaceAsset? {
        try perform { $0.index.scanBundles?[space] }
    }

    /// Saves or replaces the device-local encrypted instant-recognition signature for a Space.
    public func saveSignature(_ signature: YapSpaceSignature, for space: String) throws {
        guard !signature.isEmpty else { return }
        try perform(saves: true) { session in
            guard session.spaces[space] != nil else { throw YapSpaces.Failure.notHere }
            var map = session.index.signatures ?? [:]
            map[space] = signature
            session.index.signatures = map
        }
    }

    /// Merges new diverse visual prints and/or HMAC place tokens into a Space's local encrypted signature.
    public func mergeSignature(visualPrints: [Data], placeTokens: [String]? = nil, for space: String) throws {
        guard !visualPrints.isEmpty || (placeTokens?.isEmpty == false) else { return }
        try perform(saves: true) { session in
            guard session.spaces[space] != nil else { throw YapSpaces.Failure.notHere }
            var map = session.index.signatures ?? [:]
            var sig = map[space] ?? YapSpaceSignature(updatedAt: clock())
            var changed = false
            for packed in visualPrints {
                if sig.mergePackedVisualPrint(packed, now: clock()) { changed = true }
            }
            if let tokens = placeTokens, !tokens.isEmpty {
                let before = sig.placeTokens
                sig.mergePlaceTokens(tokens, now: clock())
                if sig.placeTokens != before { changed = true }
            }
            if changed || map[space] == nil {
                map[space] = sig
                session.index.signatures = map
            }
        }
    }

    public func signature(for space: String) throws -> YapSpaceSignature? {
        try perform { $0.index.signatures?[space] }
    }

    public func allSignatures() throws -> [String: YapSpaceSignature] {
        try perform { $0.index.signatures ?? [:] }
    }

    // MARK: - Tables

    public func keep(_ table: YapTableRecord) throws {
        try perform(saves: true) { session in
            session.index.tables.removeAll { $0.id == table.id }
            session.index.tables.insert(table, at: 0)
        }
    }

    public func removeTable(_ id: UUID) throws {
        try perform(saves: true) { $0.index.tables.removeAll { $0.id == id } }
        try? tidyAssets()
    }

    // MARK: - Hosting

    public func setHostOn(_ isOn: Bool) throws { try perform(saves: true) { $0.index.isHostOn = isOn } }

    /// Nil when nobody can tell, as under Privacy Lock.
    public var isHostOn: Bool? { try? perform { $0.index.isHostOn } }

    /// This person is in a Space, or has left it. Theirs in a group are there for the others only meanwhile.
    public func setHere(_ space: String, _ isHere: Bool) {
        mutex.withLock { if isHere { here.insert(space) } else { here.remove(space) } }
    }

    public var isAnywhere: Bool { mutex.withLock { !here.isEmpty } }

    /// What this device shows to whoever asks. A personal Dimension is never in it, not even sealed.
    ///
    /// - Parameter only: these Spaces. A device that visits a host speaks of the ones that host has, and does not
    ///   tell it which others it knows.
    public func catalog(only: Set<String>? = nil) throws -> YapSpaceCatalog {
        try perform { session in
            let now = now, me = session.people?.me
            var catalog = YapSpaceCatalog(spaces: [], parcels: [], beats: [])
            for kept in session.index.spaces where kept.isShared {
                guard let space = try? kept.record.read(), only?.contains(space.id) != false else { continue }
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: kept.carrier)
                catalog.spaces.append(.init(record: kept.record, lease: try YapSpaceLease(for: kept.record, signedBy: key, now: now)))
                let isIn = here.contains(space.id), isMeHere = isIn || me.map { presence.isHere($0, now: now) } == true
                for state in session.dimensions.values where state.dimension.space == space.id && state.dimension.access != .personal {
                    catalog.parcels.append(try state.parcel { pin in
                        state.dimension.access == .public || pin.keepsInGroup || pin.isRemoved
                            || (pin.author == me ? isMeHere : presence.isHere(pin.author, now: now))
                    })
                    guard state.dimension.access == .group, let people = session.people else { continue }
                    if isIn { catalog.beats.append(.init(dimension: state.dimension.id, data: try state.beat(people: people, now: now))) }
                    // Those of others are passed on as they are. Whoever gets one looks at how old it is.
                    for (author, data) in beats[state.dimension.id] ?? [:] where presence.isHere(author, now: now) && !(isIn && author == me) {
                        catalog.beats.append(.init(dimension: state.dimension.id, data: data))
                    }
                }
            }
            return catalog
        }
    }

    /// What a file is asked for by. Of one that is not public it says nothing, not even whether two are the same.
    static func ticket(_ asset: YapSpaceAsset, _ key: SymmetricKey?) -> String {
        guard let key else { return "p-" + asset.hash }
        return "s-" + YapSpaces.hex(Data(HMAC<SHA256>.authenticationCode(for: Data(asset.hash.utf8), using: YapSpaces.derive(key, "asset-ticket"))))
    }

    /// The file behind a ticket, sealed for those who can read its Dimension. Only one that the catalog has now.
    public func file(for ticket: String) throws -> Data {
        try perform { session in
            let now = now, me = session.people?.me
            for kept in session.index.spaces where kept.isShared {
                guard let space = try? kept.record.read() else { continue }
                if let map = space.map, Self.ticket(map, nil) == ticket { return try read(map, session) }
                for state in session.dimensions.values where state.dimension.space == space.id && state.dimension.access != .personal {
                    let shown = state.assets { pin in
                        state.dimension.access == .public || pin.keepsInGroup
                            || (pin.author == me && here.contains(space.id) || presence.isHere(pin.author, now: now))
                    }
                    guard let asset = shown.first(where: { Self.ticket($0, state.key) == ticket }) else { continue }
                    let data = try read(asset, session)
                    guard let key = state.key else { return data }
                    return try YapSpaces.seal(data, YapSpaces.derive(key, "asset-share"), Data(ticket.utf8))
                }
            }
            throw YapSpaces.Failure.notHere
        }
    }

    // MARK: - Taking in

    /// What somebody nearby shows. Of a Space that is kept here what is new is taken in; any other is only offered.
    public func take(_ catalog: YapSpaceCatalog) throws {
        let isNew = try perform { session -> Bool in
            let now = now
            var isNew = false
            for entry in catalog.spaces {
                guard entry.lease.isGood(for: entry.record, now: now), let space = try? entry.record.read() else { continue }
                let parcels = catalog.parcels.filter { $0.space == space.id && $0.access != .personal }
                guard let mine = session.spaces[space.id] else {
                    guard nearby[space.id] != nil || nearby.count < YapSpaceCatalog.maxSpaces else { continue }
                    var one = nearby[space.id] ?? (entry, space, [:])
                    if space.revision >= one.space.revision { (one.entry, one.space) = (entry, space) }
                    for parcel in parcels { one.parcels[parcel.id] = parcel }
                    nearby[space.id] = one
                    isNew = true
                    continue
                }
                // A later one by whoever made it. The key is in the id, so nobody else can.
                if space.revision > mine.revision, let place = session.index.spaces.firstIndex(where: { (try? $0.record.read())?.id == space.id }) {
                    session.index.spaces[place].record = entry.record
                    session.spaces[space.id] = space
                    isNew = true
                }
                if take(parcels, &session) { isNew = true }
            }
            for beat in catalog.beats {
                // Also of this person: their iPhone says to their own Mac that they are here.
                guard let state = session.dimensions[beat.dimension], let read = state.read(beat: beat.data, now: now) else { continue }
                let wasHere = presence.isHere(read.author, now: now)
                if read.isLeaving { presence.left(read.author) } else {
                    presence.saw(read.author, at: read.at)
                    beats[beat.dimension, default: [:]][read.author] = beat.data
                }
                if presence.isHere(read.author, now: now) != wasHere { isNew = true }
            }
            if isNew { try save(&session) }
            return isNew
        }
        if isNew { mutex.withLock { changed }?() }
    }

    private func take(_ parcels: [YapDimensionParcel], _ session: inout Session) -> Bool {
        guard let people = session.people else { return false }
        var isNew = false
        for parcel in parcels where parcel.access != .personal && !session.index.removed.contains(parcel.id) {
            guard let theirs = try? YapDimensionState(parcel, people: people), theirs.dimension.space == parcel.space else { continue }
            if var mine = session.dimensions[parcel.id] {
                if mine.merge(theirs) {
                    session.dimensions[parcel.id] = mine
                    isNew = true
                }
            } else if session.dimensions.count < YapSpaceCatalog.maxParcels {
                session.dimensions[parcel.id] = theirs
                isNew = true
            }
        }
        return isNew
    }

    /// Keeps a Space that somebody nearby shows. From now on it is here, whoever goes, and it can be passed on.
    public func keepOffer(_ id: String) throws {
        try perform(saves: true) { session in
            guard let offer = nearby[id], offer.entry.lease.isGood(for: offer.entry.record, now: now) else { throw YapSpaces.Failure.notHere }
            // Asked for again, with all there is in it.
            session.index.removed.subtract(offer.parcels.keys)
            session.index.spaces.append(Kept(
                record: offer.entry.record, key: nil, carrier: Curve25519.Signing.PrivateKey().rawRepresentation, isShared: true))
            session.spaces[id] = offer.space
            _ = take(Array(offer.parcels.values), &session)
            nearby[id] = nil
        }
    }

    /// The tickets of the files that are still missing, the smallest first. Never one of a personal Dimension: nobody
    /// else has it, and asking for it would say that it is there.
    ///
    /// - Parameter onlyShared: for a list that visitors get. A Space that this device keeps to itself is not in it.
    public func missing(upTo bytes: Int = .max, onlyShared: Bool = false) throws -> [(ticket: String, asset: YapSpaceAsset, space: String)] {
        try perform { session in
            let have = Set(try files.names())
            let shared = Set(session.index.spaces.filter(\.isShared).compactMap { try? $0.record.read().id })
            var wanted: [(ticket: String, asset: YapSpaceAsset, space: String)] = []
            for space in session.spaces.values where !onlyShared || shared.contains(space.id) {
                if let map = space.map { wanted.append((Self.ticket(map, nil), map, space.id)) }
            }
            for state in session.dimensions.values
            where state.dimension.access != .personal && (!onlyShared || shared.contains(state.dimension.space)) {
                for asset in state.assets() { wanted.append((Self.ticket(asset, state.key), asset, state.dimension.space)) }
            }
            var seen: Set<String> = []
            return wanted.filter { !have.contains(assetName($0.asset.hash)) && $0.asset.bytes <= bytes && seen.insert($0.ticket).inserted }
                .sorted { ($0.asset.bytes, $0.ticket) < ($1.asset.bytes, $1.ticket) }
        }
    }

    /// The answer to a ticket. Nothing is kept of one that is not exactly what was asked for.
    public func take(_ data: Data, for ticket: String) throws {
        try perform { session in
            for space in session.spaces.values {
                if let map = space.map, Self.ticket(map, nil) == ticket {
                    guard map.isOf(data) else { throw YapSpaces.Failure.notAuthentic }
                    return try write(data, map, session)
                }
            }
            for state in session.dimensions.values {
                guard let asset = state.assets().first(where: { Self.ticket($0, state.key) == ticket }) else { continue }
                let plain = try state.key.map { try YapSpaces.open(data, YapSpaces.derive($0, "asset-share"), Data(ticket.utf8)) } ?? data
                guard asset.isOf(plain) else { throw YapSpaces.Failure.notAuthentic }
                return try write(plain, asset, session)
            }
            throw YapSpaces.Failure.notHere
        }
        mutex.withLock { changed }?()
    }

    /// Whoever has gone is let go of, and what was only offered by them.
    public func settle() {
        let isNew = mutex.withLock { () -> Bool in
            guard !gate.isLocked else {
                drop()
                return false
            }
            let now = now, before = (presence, nearby.count)
            presence.tidy(now: now)
            // What went with its author is not in memory any more either.
            if var open = session {
                let me = open.people?.me
                for (id, state) in open.dimensions {
                    var state = state
                    let access = state.dimension.access
                    state.letGo { !YapSpacePinRules.isKept($0, access: access, me: me) && !presence.isHere($0.author, now: now) }
                    open.dimensions[id] = state
                }
                session = open
            }
            nearby = nearby.filter { $0.value.entry.lease.isGood(for: $0.value.entry.record, now: now) }
            return before.0 != presence || before.1 != nearby.count
        }
        guard isNew else { return }
        try? tidyAssets()
        mutex.withLock { changed }?()
    }
}
