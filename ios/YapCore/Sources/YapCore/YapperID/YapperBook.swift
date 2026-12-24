import CryptoKit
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
    /// Whose voice in People & Voices they are. Only here and on this person's other devices, as the photo
    /// is. Left out while nobody has said.
    public internal(set) var voice: YapperVoiceLink?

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
        if removed[contact.id] != nil {
            contact.avatar = YapperAvatar(hash: nil, after: nil, now: now)
            // The voice as well: who they were linked to is not who a new card is.
            contact.voice = YapperVoiceLink(ids: [], after: nil, now: now)
        }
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
        contacts[index].voice = old.map(\.voice).reduce(contacts[index].voice, YapperVoiceLink.later)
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

    /// Says whose voice a contact is, by the ids that voice goes by, or with none that they are nobody's.
    /// One voice is one contact: whoever else had one of these ids no longer has. Has a revision of its
    /// own, as the photo has.
    public mutating func setVoice(_ ids: [String], _ id: String, now: Date = Date()) throws {
        guard let index = contacts.firstIndex(where: { $0.id == id }) else { throw Failure.unknown }
        let link = YapperVoiceLink(ids: ids, after: contacts[index].voice, now: now)
        for other in contacts.indices where other != index {
            guard let theirs = contacts[other].voice, !Set(theirs.ids).isDisjoint(with: link.ids) else { continue }
            contacts[other].voice = YapperVoiceLink(ids: [], after: theirs, now: now)
        }
        // The same again is nothing to tell the other devices.
        if let old = contacts[index].voice, old.ids == link.ids { return }
        contacts[index].voice = link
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
            next.voice = YapperVoiceLink.later(known.voice, contact.voice)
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

// MARK: - Voices

/// Whose voice in People & Voices a contact is. It is in the contact book and nowhere else: the book goes
/// sealed to this person's own devices, and to nobody. Never in a card, a link or a code, and never in
/// what is kept or sent of a voice.
public struct YapperVoiceLink: Codable, Equatable, Sendable {
    /// A voice goes by a few ids: its own, and those of the voices that were made part of it.
    public static let idLimit = 8

    /// What the voice goes by on every device of this person (`id(_:)`), in order. Empty when they are
    /// linked to nobody, which the other devices have to hear of too.
    public let ids: [String]
    /// Milliseconds since 1970, or one more than the last. Of two the higher is the one that is meant.
    public let revision: UInt64

    public var isLinked: Bool { !ids.isEmpty }

    /// - Parameter ids: the voice's own first. Each is kept once, as `id(_:)` makes it, and no more than
    ///   `idLimit` of them.
    public init(ids: [String], revision: UInt64) {
        var seen = Set<String>()
        self.ids = Array(ids.filter { !$0.isEmpty }.map(Self.id).filter { seen.insert($0).inserted }.prefix(Self.idLimit))
        self.revision = revision
    }

    init(ids: [String], after last: YapperVoiceLink?, now: Date) {
        let next = last.map { $0.revision == .max ? .max : $0.revision + 1 } ?? 0
        self.init(ids: ids, revision: max(YapperID.milliseconds(now), next))
    }

    private enum CodingKeys: String, CodingKey { case ids, revision }

    /// Whatever another device sent is held to the same rules.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ids: try values.decode([String].self, forKey: .ids), revision: try values.decode(UInt64.self, forKey: .revision))
    }

    /// The one that is meant. The same whichever is asked about first.
    static func later(_ one: YapperVoiceLink?, _ other: YapperVoiceLink?) -> YapperVoiceLink? {
        [one, other].compactMap { $0 }.max { ($0.revision, $0.ids.joined(separator: ",")) < ($1.revision, $1.ids.joined(separator: ",")) }
    }

    /// What a voice is called where it is kept and sent: a UUID as it is, and anything else as "id-" and a
    /// number made from it, so that an id never says who somebody is. The same for the same id on every
    /// device, and the same as `YapVoiceprintProfile` makes of it.
    public static func id(_ raw: String) -> String {
        if UUID(uuidString: raw) != nil { return raw }
        if raw.hasPrefix("id-"), raw.utf8.count == 19, raw.dropFirst(3).allSatisfy(\.isHexDigit) { return raw }
        let hash = raw.lowercased().utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        let hex = String(hash, radix: 16)
        return "id-" + String(repeating: "0", count: 16 - hex.count) + hex
    }
}

/// A voice as one device has it, for `YapperBook.voiceLinks`.
public struct YapperLinkedVoice: Equatable, Sendable {
    /// What this device calls it.
    public var key: String
    /// Every id it goes by, on this device and on the others.
    public var ids: [String]
    /// The contact this device says it is (`YapperContact.id`, or one they had before).
    public var linked: String?

    public init(key: String, ids: [String], linked: String?) {
        self.key = key
        self.ids = ids
        self.linked = linked
    }
}

/// What has to be done so that a device's voices and the book say the same.
public struct YapperVoiceLinkPlan: Equatable, Sendable {
    /// Voices to link, by their key, and the contact each is.
    public var link: [String: String] = [:]
    /// Voices that are nobody's contact any more.
    public var unlink: Set<String> = []
    /// Links only this device knows, from before they were synced: the contact, and the ids of the voice.
    public var publish: [String: [String]] = [:]

    public var isEmpty: Bool { link.isEmpty && unlink.isEmpty && publish.isEmpty }
}

extension YapperBook {
    /// Holds the voices of one device against the book.
    ///
    ///   a contact with a link     the voice that goes by one of its ids is that contact
    ///   a contact with none left  whoever was linked to them is not any more
    ///   a contact that is gone    the same
    ///   a contact never spoken of the link this device has for them is to be told, once
    ///
    /// Of two contacts that claim one voice, the later link has it.
    public func voiceLinks(for voices: [YapperLinkedVoice]) -> YapperVoiceLinkPlan {
        let voices = voices.sorted { $0.key < $1.key }
        var wanted: [String: String] = [:]
        for voice in voices {
            guard let linked = voice.linked, let contact = contact(linked) else { continue }
            guard let link = contact.voice else {
                wanted[voice.key] = contact.id
                continue
            }
            if !Set(link.ids).isDisjoint(with: voice.ids.map(YapperVoiceLink.id)) { wanted[voice.key] = contact.id }
        }
        let linked = contacts.filter { $0.voice?.isLinked == true }
            .sorted { ($0.voice!.revision, $0.id) < ($1.voice!.revision, $1.id) }
        for contact in linked {
            let theirs = Set(contact.voice!.ids)
            guard let voice = voices.first(where: { !theirs.isDisjoint(with: $0.ids.map(YapperVoiceLink.id)) }) else { continue }
            for (key, id) in wanted where id == contact.id && key != voice.key { wanted[key] = nil }
            wanted[voice.key] = contact.id
        }
        var plan = YapperVoiceLinkPlan()
        for voice in voices {
            guard let contact = wanted[voice.key] else {
                if voice.linked != nil { plan.unlink.insert(voice.key) }
                continue
            }
            // Also when it is linked to an ID they had before.
            if voice.linked != contact { plan.link[voice.key] = contact }
            if self.contact(contact)?.voice == nil, plan.publish[contact] == nil { plan.publish[contact] = voice.ids }
        }
        return plan
    }
}

// MARK: - Who may be who

/// Which person in People & Voices may be which contact, going by nothing but their names. Something to
/// offer, and never a link: the user says yes or no.
public enum YapPeopleContactMatch {
    public struct Person: Equatable, Sendable {
        public var id: String
        public var name: String
        public var isYou: Bool
        /// Known by their voice, and not only by a name in a transcript.
        public var hasVoice: Bool
        public var isLinked: Bool

        public init(id: String, name: String, isYou: Bool = false, hasVoice: Bool = true, isLinked: Bool = false) {
            self.id = id
            self.name = name
            self.isYou = isYou
            self.hasVoice = hasVoice
            self.isLinked = isLinked
        }
    }

    public struct Suggestion: Hashable, Sendable {
        public var personID: String
        public var contactID: String

        public init(personID: String, contactID: String) {
            self.personID = personID
            self.contactID = contactID
        }

        /// What is kept of a "Not Them".
        public var dismissalKey: String { YapPeopleContactMatch.dismissalKey(person: personID, contact: contactID) }
    }

    /// Two that have the same name, or a person called by the first word of a contact's name, when there is
    /// exactly one of each. You, people known by name only, and whoever is linked already are left out.
    ///
    /// - Parameters:
    ///   - linked: the contacts somebody is linked to on this device.
    ///   - dismissed: the keys of the pairs the user said no to (`dismissalKey`).
    public static func suggestions(
        people: [Person], contacts: [YapperContact], linked: Set<String> = [], dismissed: Set<String> = []
    ) -> [Suggestion] {
        let open = Dictionary(grouping: people.filter { !$0.isYou && $0.hasVoice && !$0.isLinked }, by: { folded($0.name) })
            .filter { !$0.key.isEmpty && $0.value.count == 1 }.mapValues { $0[0] }
        var byFull: [String: [YapperContact]] = [:], byFirst: [String: [YapperContact]] = [:]
        for contact in contacts {
            let name = folded(contact.name)
            guard !name.isEmpty else { continue }
            byFull[name, default: []].append(contact)
            if let first = name.split(separator: " ").first, first.count < name.count { byFirst[String(first), default: []].append(contact) }
        }
        func isFree(_ contact: YapperContact) -> Bool { !linked.contains(contact.id) && contact.voice?.isLinked != true }
        // Whoever has the whole name first. A first name is only tried for those who are left, on both sides.
        var found: [Suggestion] = [], taken = Set<String>()
        for (name, person) in open {
            guard let full = byFull[name], full.count == 1, isFree(full[0]) else { continue }
            found.append(Suggestion(personID: person.id, contactID: full[0].id))
            taken.insert(full[0].id)
        }
        for (name, person) in open where byFull[name] == nil {
            guard let first = byFirst[name], first.count == 1, isFree(first[0]), !taken.contains(first[0].id) else { continue }
            found.append(Suggestion(personID: person.id, contactID: first[0].id))
        }
        return found.filter { !dismissed.contains($0.dismissalKey) }.sorted { ($0.personID, $0.contactID) < ($1.personID, $1.contactID) }
    }

    /// The same for names that differ in case, accents or spaces only.
    static func folded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The first 16 hex digits of a SHA-256 over the two ids. It names nobody: neither id does.
    public static func dismissalKey(person: String, contact: String) -> String {
        let digest = SHA256.hash(data: Data("yap/people-contact\n\(person)\n\(contact)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
