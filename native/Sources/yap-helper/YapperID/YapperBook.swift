import Foundation

// The contacts of one person, and the teams they put them in. A value and its rules: what keeps it is
// `YapperVault`.

/// How sure it is that a card is that person's. Only ever goes up by itself.
public enum YapperTrust: Int, Codable, Sendable, CaseIterable, Comparable {
    /// Only as good as the chat it came through.
    case addedViaLink = 1
    /// Read off their screen: nobody was in between.
    case scannedInPerson = 2
    /// The two compared their safety codes as well.
    case verifiedInPerson = 3

    public static func < (a: YapperTrust, b: YapperTrust) -> Bool { a.rawValue < b.rawValue }

    public var label: String {
        switch self {
        case .addedViaLink: return "Added via Link"
        case .scannedInPerson: return "Scanned in Person"
        case .verifiedInPerson: return "Verified in Person ✓"
        }
    }
}

public struct YapperContact: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    public internal(set) var card: YapperCard
    public internal(set) var trust: YapperTrust
    public internal(set) var addedAt: Date
    public internal(set) var changedAt: Date
    /// The identity keys they had before, newest last.
    public internal(set) var formerKeys: [Data] = []
    /// The photo the user gave them. Only here and on this person's other devices: they are not told.
    public internal(set) var avatar: YapperAvatar?

    public var id: String { card.yapperID }
    public var name: String { card.name }
    /// Theirs now, and those they had: a voice that was linked to an old one is still theirs.
    public var allIDs: [String] { [id] + formerKeys.map(YapperID.id(of:)) }
}

/// A named list on this person's own devices. The people in it are not told.
public struct YapperTeam: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    public internal(set) var id = UUID()
    public internal(set) var name: String
    public internal(set) var members: [String]
    public internal(set) var changedAt: Date
}

public struct YapperBook: Codable, Equatable, Sendable, YapperSecret {
    public enum Failure: Error, Equatable, Sendable {
        case yourself
        /// The same person, with another key and nothing signed to say so. Nothing was changed.
        case keyChanged
        /// They have moved on from this key, so whoever hands it out now may not be them.
        case movedOn
        case full
        case unknown
        case emptyName
    }

    /// What became of a card.
    public enum Outcome: Equatable, Sendable {
        /// `namesakes`: others with that name are contacts already. It may not be the same person.
        case added(YapperContact, namesakes: Int)
        /// A newer card, or seen in person now.
        case updated(YapperContact)
        case unchanged(YapperContact)
        /// They have another ID now, and signed for it with the old one.
        case moved(YapperContact)

        public var contact: YapperContact {
            switch self {
            case .added(let contact, _), .updated(let contact), .unchanged(let contact), .moved(let contact): return contact
            }
        }
    }

    public static let contactLimit = 1_000
    public static let teamLimit = 100
    private static let removedLimit = 1_000

    public private(set) var contacts: [YapperContact] = []
    public private(set) var teams: [YapperTeam] = []
    /// When somebody, or a team, was taken out: so that another device does not bring them back.
    private var removed: [String: Date] = [:]

    public init() {}

    /// Two that say the same are the same here, whoever was added first.
    var inOneOrder: YapperBook {
        var copy = self
        for index in copy.contacts.indices { copy.contacts[index].formerKeys.sort { $0.lexicographicallyPrecedes($1) } }
        copy.contacts.sort { $0.card.identityKey.lexicographicallyPrecedes($1.card.identityKey) }
        copy.teams.sort { $0.id.uuidString < $1.id.uuidString }
        return copy
    }

    /// Every photo there should be, one's own too.
    func photos(and own: YapperAvatar?) -> Set<Data> { Set((contacts.map(\.avatar) + [own]).compactMap { $0?.hash }) }

    public func contact(_ id: String) -> YapperContact? { contacts.first { $0.allIDs.contains(id) } }

    /// By name, as they are listed.
    public var sorted: [YapperContact] {
        contacts.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    public func members(of team: YapperTeam) -> [YapperContact] { sorted.filter { team.members.contains($0.id) } }

    // MARK: Cards

    /// What `take` would do, with nothing done.
    public func preview(_ share: YapperShare, trust: YapperTrust, you: Data?, now: Date = Date()) throws -> Outcome {
        var copy = self
        return try copy.take(share, trust: trust, you: you, now: now)
    }

    /// Takes in a card that somebody handed over. `you` is one's own identity key.
    @discardableResult
    public mutating func take(_ share: YapperShare, trust: YapperTrust, you: Data?, now: Date = Date()) throws -> Outcome {
        let card = share.card
        guard card.identityKey != you else { throw Failure.yourself }
        // Unless the key they have now says that they went back.
        guard !contacts.contains(where: {
            $0.formerKeys.contains(card.identityKey) && !share.formerKeys.contains($0.card.identityKey)
        }) else { throw Failure.movedOn }
        let former = contacts.indices.filter { share.formerKeys.contains(contacts[$0].card.identityKey) }

        if let index = contacts.firstIndex(where: { $0.card.identityKey == card.identityKey }) {
            var contact = contacts[index]
            // Both keys come from one seed, so this is not a card of Yap's.
            guard contact.card.discoveryKey == card.discoveryKey else { throw Failure.keyChanged }
            if card.revision > contact.card.revision { contact.card = card }
            contact.trust = max(contact.trust, trust)
            let isChanged = contact != contacts[index]
            guard isChanged || !former.isEmpty else { return .unchanged(contact) }
            contact.changedAt = now
            contacts[index] = contact
            if !former.isEmpty { return .moved(join(former, into: contact.id, share)) }
            return .updated(contact)
        }
        if let first = former.first {
            // The old key signed for the new one, so what was known of the old one holds for it.
            var contact = contacts[first]
            contact.card = card
            contact.trust = max(contact.trust, trust)
            contact.changedAt = now
            contacts.append(contact)
            return .moved(join(former, into: contact.id, share))
        }
        guard contacts.count < Self.contactLimit else { throw Failure.full }
        let namesakes = contacts.filter { $0.name.localizedCaseInsensitiveCompare(card.name) == .orderedSame }.count
        var contact = YapperContact(card: card, trust: trust, addedAt: now, changedAt: now, formerKeys: share.formerKeys)
        // The photo went with them, and another device that still has it does not bring it back.
        if removed[contact.id] != nil { contact.avatar = YapperAvatar(hash: nil, after: nil, now: now) }
        contacts.append(contact)
        removed[contact.id] = nil
        return .added(contact, namesakes: namesakes)
    }

    /// Those at `indices` are who `id` was before.
    private mutating func join(_ indices: [Int], into id: String, _ share: YapperShare) -> YapperContact {
        let old = indices.map { contacts[$0] }, oldIDs = Set(old.map(\.id))
        contacts.removeAll { oldIDs.contains($0.id) }
        let index = contacts.firstIndex { $0.id == id }!
        contacts[index].trust = old.map(\.trust).reduce(contacts[index].trust, max)
        contacts[index].addedAt = old.map(\.addedAt).reduce(contacts[index].addedAt, min)
        contacts[index].avatar = old.map(\.avatar).reduce(contacts[index].avatar, YapperAvatar.later)
        for key in old.flatMap({ $0.formerKeys + [$0.card.identityKey] }) + share.formerKeys
        where !contacts[index].formerKeys.contains(key) { contacts[index].formerKeys.append(key) }
        let current = contacts[index].card.identityKey
        contacts[index].formerKeys.removeAll { $0 == current }
        for team in teams.indices where !oldIDs.isDisjoint(with: teams[team].members) {
            teams[team].members = Self.members(teams[team].members.map { oldIDs.contains($0) ? id : $0 })
        }
        return contacts[index]
    }

    private static func members(_ ids: [String]) -> [String] { Set(ids).sorted() }

    /// The two compared their safety codes and they were the same, or it turned out that they were not.
    /// `id` is the one they have now, and not one from before: what was compared was the code of that key,
    /// and says nothing of another that came while the two were looking.
    public mutating func setVerified(_ isVerified: Bool, _ id: String, now: Date = Date()) throws {
        guard let index = contacts.firstIndex(where: { $0.id == id }) else { throw Failure.unknown }
        contacts[index].trust = isVerified ? .verifiedInPerson : min(contacts[index].trust, .addedViaLink)
        contacts[index].changedAt = now
    }

    /// Has a revision of its own, so it says nothing about when they were changed otherwise.
    mutating func setAvatar(_ avatar: YapperAvatar?, _ id: String) throws {
        guard let index = contacts.firstIndex(where: { $0.id == id }) else { throw Failure.unknown }
        contacts[index].avatar = avatar
    }

    public mutating func remove(_ id: String, now: Date = Date()) {
        guard contacts.contains(where: { $0.id == id }) else { return }
        contacts.removeAll { $0.id == id }
        for index in teams.indices where teams[index].members.contains(id) {
            teams[index].members.removeAll { $0 == id }
            teams[index].changedAt = now
        }
        note(removed: id, now)
    }

    private mutating func note(removed id: String, _ now: Date) {
        removed[id] = now
        trimRemoved()
    }

    private mutating func trimRemoved() {
        for (old, _) in removed.sorted(by: { $0.value < $1.value }).prefix(max(0, removed.count - Self.removedLimit)) {
            removed[old] = nil
        }
    }

    // MARK: Teams

    /// Makes a team, or changes one. The members that are no contacts are left out.
    @discardableResult
    public mutating func saveTeam(_ id: UUID? = nil, name: String, members: [String], now: Date = Date()) throws -> YapperTeam {
        let name = YapperName.name(name)
        guard !name.isEmpty else { throw Failure.emptyName }
        let known = Set(contacts.map(\.id))
        let members = Self.members(members.filter(known.contains))
        if let id {
            guard let index = teams.firstIndex(where: { $0.id == id }) else { throw Failure.unknown }
            teams[index].name = name
            teams[index].members = members
            teams[index].changedAt = now
            return teams[index]
        }
        guard teams.count < Self.teamLimit else { throw Failure.full }
        let team = YapperTeam(name: name, members: members, changedAt: now)
        teams.append(team)
        return team
    }

    public mutating func removeTeam(_ id: UUID, now: Date = Date()) {
        guard teams.contains(where: { $0.id == id }) else { return }
        teams.removeAll { $0.id == id }
        note(removed: id.uuidString, now)
    }

    // MARK: Another device of the same person

    /// The same bytes for two books that say the same, in whatever order they came to it.
    func canonical() throws -> Data {
        var copy = self
        copy.contacts = contacts.map { contact in
            var contact = contact
            contact.formerKeys.sort { $0.lexicographicallyPrecedes($1) }
            return contact
        }.sorted { $0.id < $1.id }
        copy.teams.sort { $0.id.uuidString < $1.id.uuidString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(copy)
    }

    /// Puts the two books together. Of what both have, the later is kept, and who was taken out of one
    /// since they were last changed is taken out of both.
    mutating func merge(_ other: YapperBook, you: Data?) {
        removed.merge(other.removed) { max($0, $1) }
        var byID: [String: YapperContact] = [:]
        for contact in contacts + other.contacts where contact.card.identityKey != you {
            guard let known = byID[contact.id] else { byID[contact.id] = contact; continue }
            // Nothing decides between two discovery keys of one identity but who was here first.
            guard known.card.discoveryKey == contact.card.discoveryKey else { continue }
            let later = contact.changedAt > known.changedAt ? contact : known
            var next = known
            next.card = YapperCard.later(known.card, contact.card)
            // Also down: somebody whose code turned out not to match is not verified by the other device.
            next.trust = later.trust
            next.addedAt = min(known.addedAt, contact.addedAt)
            next.changedAt = later.changedAt
            next.formerKeys += contact.formerKeys.filter { !next.formerKeys.contains($0) }
            next.avatar = YapperAvatar.later(known.avatar, contact.avatar)
            byID[contact.id] = next
        }
        // Those who have moved are not brought back as who they were. When each of two says that it was
        // the other, the later one is right.
        var successors: [String: String] = [:]
        for contact in byID.values.sorted(by: { ($0.changedAt, $0.id) < ($1.changedAt, $1.id) }) {
            for former in contact.formerKeys.map(YapperID.id(of:)) {
                successors[former] = contact.id
                if successors[contact.id] == former { successors[contact.id] = nil }
            }
        }
        contacts = byID.values
            .filter { successors[$0.id] == nil && (removed[$0.id] ?? .distantPast) < $0.changedAt }
            .sorted { ($0.changedAt, $0.id) > ($1.changedAt, $1.id) }
        contacts = Array(contacts.prefix(Self.contactLimit))
        let known = Set(contacts.map(\.id))

        var teamsByID: [UUID: YapperTeam] = [:]
        for var team in teams + other.teams {
            team.name = YapperName.name(team.name)
            guard !team.name.isEmpty else { continue }
            if let mine = teamsByID[team.id], mine.changedAt >= team.changedAt { continue }
            teamsByID[team.id] = team
        }
        teams = teamsByID.values
            .filter { (removed[$0.id.uuidString] ?? .distantPast) < $0.changedAt }
            .map { team in
                var team = team
                team.members = Self.members(team.members.map { successors[$0] ?? $0 }.filter(known.contains))
                return team
            }
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        teams = Array(teams.prefix(Self.teamLimit))
        trimRemoved()
    }
}
