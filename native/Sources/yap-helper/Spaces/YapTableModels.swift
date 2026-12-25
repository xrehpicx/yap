import Foundation
#if canImport(YapCore)
import YapCore
#endif

// A table: people who sit together, each with their own device, and one transcript that all of them write. Every
// device takes down its own person and nobody else. What goes round is how loud it is at each of them, and who
// said what. No sound, unless somebody chose to.

/// What somebody lets the others have of their voice. Off until they say so.
public enum YapTableAudio: String, Codable, CaseIterable, Sendable {
    /// Words alone.
    case off
    /// The sound of what they say themselves.
    case ownWords
    /// They would have the whole table recorded. Nothing is until everybody says this.
    case wholeTable

    public var label: String {
        switch self {
        case .off: return "Words Only"
        case .ownWords: return "My Voice Too"
        case .wholeTable: return "Whole Meeting"
        }
    }

    public var explanation: String {
        switch self {
        case .off: return "The others get your words and no sound."
        case .ownWords: return "The others can also play what you say. Nobody else is in it."
        case .wholeTable: return "Only once everybody in the meeting chooses this. Until then it’s your own voice."
        }
    }
}

public struct YapTableTurn: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    static let maxText = 4_000
    public let id: UUID
    /// A Yapper ID.
    public let author: String
    public let text: String
    public let start: Date
    public let end: Date
}

/// A copy to look at. The photo itself stays with whoever took it.
public struct YapTablePhoto: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    /// Of the longer side.
    public static let side = 1_280
    /// With what goes round it, this has to fit into one aside.
    public static let maxBytes = 120_000
    public let id: UUID
    public let author: String
    public let takenAt: Date
    public let jpeg: Data
}

public struct YapTableSeat: Equatable, Identifiable, Sendable, YapperSecret {
    public enum State: String, Codable, Sendable {
        case here
        /// Not heard from for a moment. What they said is not shown meanwhile.
        case away
        /// Sitting out. The others are not told why.
        case out
        case left
    }

    public let card: YapperCard
    public internal(set) var state: State
    public internal(set) var audio: YapTableAudio
    /// A Mac at this table that would read others' voices for them.
    public internal(set) var offersMac: Bool
    var lastHeard: Date
    var device: Data?
    /// By their clock: whatever they wrote before this they have taken back, and it never counts again.
    var clearedBefore = Date.distantPast
    public var id: String { card.yapperID }
    public var name: String { card.name }
}

/// What stays of a table once it is over.
public struct YapTableRecord: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    public struct Photo: Codable, Equatable, Sendable {
        public let id: UUID
        public let author: String
        public let takenAt: Date
        public let asset: YapSpaceAsset
    }

    public struct Sound: Codable, Equatable, Sendable {
        /// Nil for the sound of the whole table.
        public let turn: UUID?
        public let start: Date
        public let asset: YapSpaceAsset
    }

    public let id: UUID
    public let title: String
    public let group: String
    public let startedAt: Date
    public let endedAt: Date
    /// By Yapper ID. Nobody who sat out, and nobody of whom nothing is in it.
    public let names: [String: String]
    public let turns: [YapTableTurn]
    public var photos: [Photo]
    public var sounds: [Sound] = []
    /// Something was said, or shown, that is not in here.
    public let hasGaps: Bool

    var assets: [YapSpaceAsset] { photos.map(\.asset) + sounds.map(\.asset) }

    public func name(of turn: YapTableTurn) -> String { names[turn.author] ?? "" }
    public func sound(of turn: UUID) -> YapSpaceAsset? { sounds.first { $0.turn == turn }?.asset }
    public var tableSounds: [Sound] { sounds.filter { $0.turn == nil } }

    public var duration: TimeInterval { max(0, endedAt.timeIntervalSince(startedAt)) }
}

// MARK: - Whose words they are

/// How loud it was at each device, by the clock of this one.
struct YapTableLevels: Sendable {
    static let step: TimeInterval = 0.1
    static let kept: TimeInterval = 60
    private var levels: [Data: [(at: Date, level: Double)]] = [:]

    mutating func add(_ level: Double, at date: Date, of device: Data) {
        levels[device, default: []].append((date, level))
        if let first = levels[device]?.first, date.timeIntervalSince(first.at) > Self.kept * 1.5 {
            levels[device]?.removeAll { date.timeIntervalSince($0.at) > Self.kept }
        }
    }

    mutating func forget(_ device: Data) { levels[device] = nil }

    /// Nil when too little of that time was heard there to say.
    func mean(_ device: Data, from start: Date, to end: Date) -> Double? {
        guard let all = levels[device] else { return nil }
        let part = all.filter { $0.at >= start && $0.at <= end }
        let needed = max(1, Int(end.timeIntervalSince(start) / Self.step / 3))
        guard part.count >= needed else { return nil }
        return part.reduce(0) { $0 + $1.level } / Double(part.count)
    }
}

/// Whether a voice is that of the person whose device this is.
public enum YapTableVoice: Sendable {
    case mine
    case somebodyElse
    /// Nobody can say.
    case unknown
}

enum YapTableAttribution {
    /// A device keeps what its own person said and nothing else.
    ///
    /// With everybody's device listening, whoever speaks is loudest at their own. Once somebody sits out there is
    /// nobody whose device would say so for them, and their words would become their neighbour's. From then on only
    /// a voice that is known counts, and anything else is left out.
    ///
    /// - Parameter isLoudest: nil when that cannot be told.
    static func isMine(voice: YapTableVoice, isLoudest: Bool?, isEverybodyListening: Bool) -> Bool {
        switch voice {
        case .mine: return true
        case .somebodyElse: return false
        case .unknown: return isEverybodyListening && isLoudest == true
        }
    }
}

// MARK: - One clock

/// How far the clock of another device is from this one: the exchange that was quickest says it best. The same way
/// Macs in a shared meeting room do it.
struct YapTableClock: Sendable {
    static let samples = 16
    private var known: [Data: [(offset: TimeInterval, trip: TimeInterval)]] = [:]

    /// - Parameters:
    ///   - sent: when the question left here, and `came` when the answer was back, by this clock.
    ///   - theirs: when it was answered, by theirs.
    mutating func add(_ device: Data, sent: Date, theirs: Date, came: Date) {
        let trip = came.timeIntervalSince(sent)
        guard trip >= 0, trip < 5 else { return }
        known[device, default: []].append((sent.addingTimeInterval(trip / 2).timeIntervalSince(theirs), trip))
        known[device] = known[device]?.suffix(Self.samples)
    }

    /// Added to a time of theirs this is the time here. Clocks set over the network are close to begin with.
    func offset(_ device: Data) -> TimeInterval { known[device]?.min { $0.trip < $1.trip }?.offset ?? 0 }
    mutating func forget(_ device: Data) { known[device] = nil }
}

// MARK: - On the wire

enum YapTableMessage: Codable, Equatable, Sendable {
    struct Seat: Codable, Equatable, Sendable {
        let card: YapperCard
    }

    /// Come to the table. With it goes who is there already.
    case invite(title: String, group: String, startedAt: Date, seats: [Seat])
    /// The microphone is on: play the chime now.
    case knock
    /// What was heard of the chime. Only whoever heard it can say this.
    case heard(proof: Data)
    /// It was not made out. Somebody may let them in by hand.
    case unheard
    /// Somebody sits down. Told by one who sits there already.
    case seated(Seat)
    /// Every few seconds, from everybody.
    case here(audio: YapTableAudio, offersMac: Bool, isOut: Bool)
    case ping(at: Date)
    case pong(at: Date, answered: Date)
    /// From 0 to 255, one for each tenth of a second.
    case levels([UInt8], from: Date)
    case turn(YapTableTurn)
    case photo(YapTablePhoto)
    /// The sound of a turn, of whoever said it.
    case sound(UUID, Data)
    case takeBack([UUID])
    /// Read this for me: the sound of what I said.
    case read(UUID, Data, by: String)
    case wasRead(UUID, String, to: String)
    case leave
    case end

    /// Only between two devices, and never passed on.
    var isDirect: Bool {
        switch self {
        case .invite, .knock, .heard, .unheard, .ping, .pong, .read, .wasRead: return true
        default: return false
        }
    }

    /// Of no use any more once whoever wrote it has taken everything back since. Who sits there, and that it is
    /// over, is so all the same.
    var isTheirOwn: Bool {
        switch self {
        case .seated, .end: return false
        default: return true
        }
    }
}

/// A message with who wrote it. Passed on by whoever sits at the table to those who may not have it yet, so that
/// nobody is needed for the others to hear each other.
struct YapTableLetter: Equatable, Sendable {
    private struct Header: Codable {
        let id: UUID
        let table: UUID
        let at: Date
        let cleared: Date?
        let card: YapperCard
        let certificate: Data
        let signature: Data
    }

    static let topic: UInt8 = 1
    let id: UUID
    let table: UUID
    let at: Date
    /// Whatever its writer said here before this is taken back. In every letter from then on, so that it does not
    /// matter which of them arrives.
    let cleared: Date?
    let card: YapperCard
    let device: Data
    let message: YapTableMessage
    let data: Data

    private static func signed(_ id: UUID, _ table: UUID, _ at: Date, _ cleared: Date?, _ body: Data) -> Data {
        func time(_ date: Date) -> Data { withUnsafeBytes(of: YapSpaces.milliseconds(date).bigEndian) { Data($0) } }
        let mark = cleared.map { Data([1]) + time($0) } ?? Data([0])
        return YapSpaces.label("table") + YapSpaces.bytes(id) + YapSpaces.bytes(table) + time(at) + mark + body
    }

    init(_ message: YapTableMessage, table: UUID, at date: Date, cleared: Date? = nil, keys: YapperMeshKeys) throws {
        let id = UUID(), at = YapSpaces.whole(date), cleared = cleared.map(YapSpaces.whole), body = try YapSpaces.encode(message)
        let header = try YapSpaces.encode(Header(
            id: id, table: table, at: at, cleared: cleared, card: keys.card, certificate: keys.certificate.data,
            signature: keys.sign(Self.signed(id, table, at, cleared, body), for: "mesh-table")))
        (self.id, self.table, self.at, self.cleared, card, device, self.message) = (id, table, at, cleared, keys.card, keys.deviceID, message)
        data = withUnsafeBytes(of: UInt32(header.count).bigEndian) { Data($0) } + header + body
        guard data.count <= YapMeshAsideLimit.bytes else { throw YapSpaces.Failure.tooLarge }
    }

    /// Throws unless the person on the card wrote it, lately.
    init(data raw: Data, now: Date) throws {
        let data = Data(raw)
        guard data.count > 4, data.count <= YapMeshAsideLimit.bytes else { throw YapSpaces.Failure.malformed }
        let count = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard count > 0, count <= 4_096, data.count > 4 + count else { throw YapSpaces.Failure.malformed }
        let header = try YapSpaces.decode(Header.self, Data(data.dropFirst(4).prefix(count))), body = Data(data.dropFirst(4 + count))
        guard abs(now.timeIntervalSince(header.at)) < 600, header.cleared.map({ $0 <= header.at }) ?? true, let certificate = try? YapperDeviceCert(data: header.certificate),
              (try? certificate.verify(identityKey: header.card.identityKey, now: now)) != nil,
              YapperMeshKeys.isSigned(
                Self.signed(header.id, header.table, header.at, header.cleared, body), header.signature, by: certificate.signPublicKey, for: "mesh-table")
        else { throw YapSpaces.Failure.notAuthentic }
        (id, table, at, cleared, card, device) = (header.id, header.table, header.at, header.cleared, header.card, certificate.deviceID)
        message = try YapSpaces.decode(YapTableMessage.self, body)
        self.data = data
    }
}

// MARK: - Who can be asked

/// Whom this person can ask to a meeting right now, and who asks them. Made anew each time it is shown, and once more
/// before anybody is asked: somebody may have gone, and the lock or Ghost Mode may have come on.
public struct YapTableCircle: Sendable, YapperSecret {
    /// Why nobody can be asked.
    public enum Obstacle: Equatable, Sendable {
        case locked, noIdentity, ghost, noContacts
        /// This device may not look for anybody yet.
        case notLooking
    }

    public let obstacle: Obstacle?
    /// Contacts whose device is linked with this one now. Only they can be asked.
    public let near: [YapperContact]
    public let away: [YapperContact]
    /// With somebody in them who is here.
    public let teams: [YapperTeam]
    /// Of contacts, and of nobody else.
    public let invitations: [YapTableInvitation]

    public init(
        book: YapperBook, linked: Set<String>, invitations: [YapTableInvitation], isLocked: Bool, hasIdentity: Bool, isGhost: Bool, isLooking: Bool
    ) {
        let obstacle: Obstacle? = isLocked ? .locked : !hasIdentity ? .noIdentity : isGhost ? .ghost : book.contacts.isEmpty ? .noContacts
            : !isLooking ? .notLooking : nil
        self.obstacle = obstacle
        let here = obstacle == nil ? book.sorted.filter { linked.contains($0.id) } : [], ids = Set(here.map(\.id))
        near = here
        away = obstacle == nil || obstacle == .notLooking ? book.sorted.filter { !ids.contains($0.id) } : []
        teams = book.teams.filter { !ids.isDisjoint(with: $0.members) }
        let known = Set(book.contacts.map(\.card.identityKey))
        self.invitations = obstacle == nil ? invitations.filter { known.contains($0.from.identityKey) } : []
    }

    /// Those of a team who are here.
    public func members(of team: YapperTeam) -> [YapperContact] { near.filter { team.members.contains($0.id) } }

    /// Those of the chosen who can still be asked, in the order they were chosen.
    public func cards(_ chosen: [String]) -> [YapperCard] { chosen.compactMap { id in near.first { $0.id == id }?.card } }

    /// The name of a team, when exactly its people were chosen.
    public func group(_ chosen: [String]) -> String { teams.first { Set($0.members) == Set(chosen) }?.name ?? "" }
}

enum YapMeshAsideLimit { static let bytes = 200_000 }
