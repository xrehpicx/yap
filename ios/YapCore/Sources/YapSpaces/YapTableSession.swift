import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Something this device heard, with its words made out.
public struct YapTableUtterance: Sendable, YapperSecret {
    public let id: UUID
    public let text: String
    public let start: Date
    public let end: Date
    public let voice: YapTableVoice

    public init(id: UUID = UUID(), text: String, start: Date, end: Date, voice: YapTableVoice) {
        self.id = id
        self.text = text
        self.start = start
        self.end = end
        self.voice = voice
    }
}

/// A table this person was asked to.
public struct YapTableInvitation: Equatable, Identifiable, Sendable, YapperSecret {
    public let id: UUID
    public let title: String
    public let group: String
    public let from: YapperCard
    public let seats: [YapperCard]
    let startedAt: Date
    let came: Date
    let device: Data
}

/// One table as one device has it. On the main thread, without a microphone and without a radio: what it needs of
/// either it is given, and what it has to say goes out through `send`.
///
/// Nobody is in charge once people sit. Whoever began it, and anybody else, can leave, lose the network or go into
/// Ghost Mode, and the others go on as they were.
public final class YapTableSession: ObservableObject, @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// Waiting for the chime.
        case knocking
        /// The chime was not made out. Somebody at the table can let this person in, or they try again.
        case unheard
        case seated
    }

    /// Somebody who waits at the door.
    public struct Guest: Equatable, Identifiable, Sendable, YapperSecret {
        public let card: YapperCard
        /// Their device did not make out the chime.
        public internal(set) var isUnheard: Bool
        let device: Data
        var token: UInt32
        public var id: String { card.yapperID }
    }

    static let beat: TimeInterval = 4
    /// Without a word for this long somebody is away.
    static let patience: TimeInterval = 14
    static let invitationLifetime: TimeInterval = 15 * 60
    private static let maxTurns = 5_000
    private static let maxPhotos = 60

    @Published public private(set) var phase = Phase.idle
    @Published public private(set) var invitations: [YapTableInvitation] = []
    @Published public private(set) var title = ""
    /// The name of the team that was asked. Empty when it was no team.
    @Published public private(set) var group = ""
    @Published public private(set) var startedAt = Date.distantPast
    /// With this person, first.
    @Published public private(set) var seats: [YapTableSeat] = []
    @Published public private(set) var guests: [Guest] = []
    /// Those that may be shown, in order.
    @Published public private(set) var turns: [YapTableTurn] = []
    @Published public private(set) var photos: [YapTablePhoto] = []
    /// How loud it is at each seat now.
    @Published public private(set) var levels: [String: Double] = [:]
    @Published public private(set) var audio = YapTableAudio.off
    /// This person sits out. Nothing of theirs is taken down or goes anywhere.
    @Published public private(set) var isOut = false
    /// Somebody who is not at the table asked not to be recorded.
    @Published public private(set) var isSomebodyNearbyOut = false
    /// Somebody's Mac that reads this person's words, by their Yapper ID. Nil for one's own devices.
    @Published public private(set) var reader: String?
    @Published public private(set) var offersMac = false
    /// The others are told that the table is over.
    @Published public private(set) var wasEnded = false

    /// Plays the chime with this in it. On the device somebody knocked at.
    public var playChime: (UInt32) -> Void = { _ in }
    /// Taken back, or of somebody who sits out now: it is not to be kept anywhere.
    public var onGone: ([UUID]) -> Void = { _ in }
    /// What the devices with these ids are to hear should Ghost Mode come on, or nil once there is no table. Said
    /// beforehand: by then there is no link left to say it over (`YapMeshEngine.setParting`).
    public var onParting: (Data?, Set<Data>) -> Void = { _, _ in }
    /// Those who may be linked with for as long as they sit here.
    public var onGuests: ([YapperCard]) -> Void = { _ in }
    /// This Mac was asked to read something, by somebody at this table and with its offer up.
    public var readForOthers: ((Data) async -> String?)?
    /// Whether the whole table may be recorded has changed.
    public var onWholeTable: (Bool) -> Void = { _ in }

    public private(set) var id: UUID?
    /// Another one whenever this person sits down, stands up or goes into Ghost Mode. What began in an earlier one, and
    /// was being read or made small meanwhile, is not for this one.
    public private(set) var stay = 0
    private let gate: YapSpaceGate
    private let keys: () throws -> YapperMeshKeys
    private let send: (Data, Set<Data>?) -> Void
    private let now: () -> Date
    private var me: YapperMeshKeys?
    private var knockedAt: YapTableInvitation?
    private var near: [Data: YapMeshNearDevice] = [:]
    private var seen: [UUID: Date] = [:]
    private var all: [UUID: YapTableTurn] = [:]
    private var allPhotos: [UUID: YapTablePhoto] = [:]
    private var sounds: [UUID: Data] = [:]
    /// Of the whole table, from while everybody wanted that. All of it is gone with the first who no longer does.
    private var tableSounds: [(start: Date, data: Data)] = []
    /// Nothing that began before this is among them: somebody in it had not said yes, or has taken it back.
    private var wholeSince = Date.distantPast
    private var heard = YapTableLevels()
    private var clock = YapTableClock()
    private var ownLevels: [(at: Date, level: Double)] = []
    private var waiting: [UUID: CheckedContinuation<String?, Never>] = [:]
    private var lastBeat = Date.distantPast
    /// Of the letter that was written last. None is dated before another one that came first.
    private var lastDate = Date.distantPast
    /// When this person last took back what they said, and at which table. It outlives `clear`: somebody who comes back
    /// to the same table is not to find it there again. It says nothing about anybody.
    private var cleared: (table: UUID, before: Date)?
    private var wasWhole = false
    private var hasGaps = false

    /// What is known of a device that is linked.
    public struct YapMeshNearDevice: Equatable, Sendable {
        public let identity: Data
        public let device: Data

        public init(identity: Data, device: Data) {
            self.identity = identity
            self.device = device
        }
    }

    /// - Parameters:
    ///   - keys: throws under Privacy Lock.
    ///   - send: to the linked devices with these ids, or to all of them.
    public init(
        gate: YapSpaceGate, keys: @escaping () throws -> YapperMeshKeys, send: @escaping (Data, Set<Data>?) -> Void,
        now: @escaping () -> Date = { Date() }
    ) {
        self.gate = gate
        self.keys = keys
        self.send = send
        self.now = now
    }

    public var myID: String? { me?.card.yapperID }
    public var isSeated: Bool { phase == .seated }
    /// Those who take part now, with this person.
    public var present: [YapTableSeat] { seats.filter { $0.state == .here } }
    /// Somebody sits out or is out of reach. Said without a name.
    public var absent: Int { seats.filter { $0.state == .out || $0.state == .away }.count }

    /// Those who took part and are to hear how it ended. Nobody who sits out or is out of reach.
    public var others: [YapTableSeat] { seats.dropFirst().filter { $0.state == .here || $0.state == .left } }

    /// Everybody's device is there to say what is theirs.
    private var isEverybodyListening: Bool { !isSomebodyNearbyOut && !seats.contains { $0.state == .out || $0.state == .away } }

    /// Everybody has said yes, and everybody is there. One no, one who sits out, or somebody nearby who asked not to
    /// be recorded, and it is over.
    public var mayRecordWholeTable: Bool {
        isSeated && !isOut && isEverybodyListening && present.count > 1 && present.allSatisfy { $0.audio == .wholeTable }
    }

    // MARK: - Sitting down

    /// A new table, and everybody who is asked to it.
    public func start(title: String, group: String, inviting cards: [YapperCard]) throws {
        try gate.check()
        guard phase == .idle else { throw YapSpaces.Failure.notAllowed }
        let keys = try keys()
        sit(id: UUID(), title: YapperName.name(title), group: YapperName.name(group), startedAt: YapSpaces.whole(now()), keys, others: [])
        invite(cards)
    }

    public func invite(_ cards: [YapperCard]) {
        guard isSeated else { return }
        let asked = Set(cards.map(\.identityKey))
        post(.invite(title: title, group: group, startedAt: startedAt, seats: seats.filter { $0.state != .left }.map { .init(card: $0.card) }),
             to: Set(near.values.filter { asked.contains($0.identity) }.map(\.device)))
    }

    private func sit(id: UUID, title: String, group: String, startedAt: Date, _ keys: YapperMeshKeys, others: [YapperCard]) {
        clear()
        me = keys
        self.id = id
        stay += 1
        (self.title, self.group, self.startedAt) = (title, group, startedAt)
        let date = now()
        seats = ([keys.card] + others.filter { $0.identityKey != keys.card.identityKey }).map {
            YapTableSeat(card: $0, state: .here, audio: .off, offersMac: false, lastHeard: date)
        }
        invitations.removeAll { $0.id == id }
        phase = .seated
        tellGuests()
        beatNow()
    }

    /// The microphone is on: the table may play its chime. `heard` comes next, with what it took in.
    public func knock(_ invitation: YapTableInvitation) throws {
        try gate.check()
        guard phase == .idle || phase == .unheard else { throw YapSpaces.Failure.notAllowed }
        me = try keys()
        id = invitation.id
        knockedAt = invitation
        phase = .knocking
        post(.knock, to: [invitation.device])
    }

    /// What the microphone took in meanwhile, at 16 kHz.
    public func heard(_ samples: [Float]) {
        guard phase == .knocking, let invitation = knockedAt, let me else { return }
        let tokens = YapTableChime.detect(in: samples).compactMap(\.token)
        guard let token = tokens.first else {
            phase = .unheard
            return post(.unheard, to: [invitation.device])
        }
        post(.heard(proof: Self.proof(token, invitation.id, me.deviceID)), to: [invitation.device])
    }

    /// The chime was made out, and nobody answered. They can try again, or still be let in.
    func stopWaiting() {
        guard phase == .knocking, let device = knockedAt?.device else { return }
        phase = .unheard
        post(.unheard, to: [device])
    }

    static func proof(_ token: UInt32, _ table: UUID, _ device: Data) -> Data {
        withUnsafeBytes(of: token.bigEndian) { YapSpaces.hash("table-chime", Data($0), YapSpaces.bytes(table), device) }
    }

    public func decline(_ invitation: YapTableInvitation) {
        invitations.removeAll { $0.id == invitation.id }
        if knockedAt?.id == invitation.id, !isSeated { clear() }
    }

    /// Somebody at the table sees them sit there.
    public func letIn(_ guest: Guest) {
        guard isSeated, guests.contains(where: { $0.id == guest.id }) else { return }
        seat(guest)
    }

    private func seat(_ guest: Guest) {
        guests.removeAll { $0.id == guest.id }
        add(guest.card, device: guest.device)
        // To them first: they do not sit yet, and would not take it from anybody else.
        post(.seated(.init(card: guest.card)), to: [guest.device])
        // Others may have sat down since they were asked.
        for seat in seats.dropFirst() where seat.state != .left && seat.id != guest.id { post(.seated(.init(card: seat.card)), to: [guest.device]) }
        post(.seated(.init(card: guest.card)))
        tellGuests()
    }

    private func add(_ card: YapperCard, device: Data?) {
        let id = card.yapperID, date = now()
        if let place = seats.firstIndex(where: { $0.id == id }) {
            // Of somebody who was away or out nothing is shown before they have said themselves what still counts.
            if place != 0, seats[place].state == .left { seats[place].state = .here }
            seats[place].lastHeard = date
            if let device { seats[place].device = device }
        } else { seats.append(YapTableSeat(card: card, state: .here, audio: .off, offersMac: false, lastHeard: date, device: device)) }
        show()
    }

    private func tellGuests() { onGuests(isSeated ? seats.dropFirst().filter { $0.state != .left }.map(\.card) : []) }

    // MARK: - Standing up

    /// This person goes, and what they said stays with the others.
    public func leave() {
        if isSeated { post(.leave) }
        clear()
    }

    /// Over for everybody. What there is of it is given back, to be kept.
    public func end() {
        guard isSeated else { return }
        post(.end)
        wasEnded = true
    }

    /// Nothing is left of it in memory. Also what Privacy Lock does: the others see somebody who is away, and go on.
    public func clear() {
        // Everything that is set is told, and whoever hears of it may ask for this once more.
        guard id != nil || phase != .idle else { return }
        let wasSeated = isSeated
        stay += 1
        phase = .idle
        (id, me, knockedAt) = (nil, nil, nil)
        (title, group, startedAt) = ("", "", .distantPast)
        seats = []
        guests = []
        turns = []
        photos = []
        levels = [:]
        (audio, reader, offersMac, isOut, isSomebodyNearbyOut, wasEnded, hasGaps) = (.off, nil, false, false, false, false, false)
        (seen, all, allPhotos, sounds, ownLevels, tableSounds) = ([:], [:], [:], [:], [], [])
        certain = []
        heard = YapTableLevels()
        clock = YapTableClock()
        lastBeat = .distantPast
        waiting.values.forEach { $0.resume(returning: nil) }
        waiting = [:]
        wholeChanged()
        if wasSeated {
            onParting(nil, [])
            onGuests([])
        }
    }

    public func lock() {
        clear()
        if !invitations.isEmpty { invitations = [] }
        near = [:]
    }

    /// What is kept: only what is shown, and nobody's name who is not in it.
    public func record() -> YapTableRecord? {
        guard isSeated, let id else { return nil }
        let authors = Set(turns.map(\.author) + photos.map(\.author))
        return YapTableRecord(
            id: id, title: title, group: group, startedAt: startedAt, endedAt: YapSpaces.whole(now()),
            names: Dictionary(seats.filter { authors.contains($0.id) }.map { ($0.id, $0.name) }) { a, _ in a }, turns: turns, photos: [],
            hasGaps: hasGaps || all.count != turns.count || allPhotos.count != photos.count)
    }

    // MARK: - Choices

    public func setAudio(_ audio: YapTableAudio) {
        guard isSeated else { return }
        self.audio = audio
        seats[0].audio = audio
        beatNow()
        wholeChanged()
    }

    /// For this table only. `member`: somebody at the table whose Mac is offered.
    public func setReader(_ member: String?) {
        guard isSeated, member.map({ id in seats.dropFirst().contains { $0.id == id && $0.offersMac && $0.state == .here } }) ?? true else { return }
        reader = member
    }

    public func setOffersMac(_ isOn: Bool) {
        guard isSeated else { return }
        offersMac = isOn && readForOthers != nil
        seats[0].offersMac = offersMac
        beatNow()
    }

    // MARK: - Ghost Mode

    /// This person's own Ghost Mode. Their device takes nothing down and says nothing, and what they said here is
    /// taken back from everybody. The table goes on without them: nobody is paused, and nobody is told why.
    public func setOut(_ isOut: Bool) {
        guard isSeated, self.isOut != isOut else { return }
        self.isOut = isOut
        seats[0].state = isOut ? .out : .here
        if isOut {
            stay += 1
            // After everything that was written until now, and before everything that comes.
            lastDate = date().addingTimeInterval(0.001)
            cleared = id.map { ($0, lastDate) }
            let mine = seats[0].id
            ownLevels = []
            levels[mine] = nil
            drop(author: mine)
        }
        beatNow()
        show()
    }

    /// Somebody nearby who is not at the table asked not to be recorded, or no longer does. Nothing stops. From
    /// `cutoff` on only a voice that is known to be this person's counts, and what was put down to them by loudness
    /// alone since then is taken back.
    public func setSomebodyNearbyOut(_ isOut: Bool, since cutoff: Date = .distantPast) {
        guard isSeated, isSomebodyNearbyOut != isOut else { return }
        isSomebodyNearbyOut = isOut
        if isOut, let me = myID {
            let doubtful = all.values.filter { $0.author == me && $0.end > cutoff && !certain.contains($0.id) }.map(\.id)
            takeBack(doubtful)
        }
        wholeChanged()
    }

    /// Turns of this person's whose voice was known.
    private var certain: Set<UUID> = []

    private func takeBack(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        forget(ids)
        post(.takeBack(ids))
    }

    private func forget(_ ids: [UUID]) {
        hasGaps = hasGaps || ids.contains { all[$0] != nil || allPhotos[$0] != nil }
        for id in ids { (all[id], allPhotos[id], sounds[id]) = (nil, nil, nil) }
        certain.subtract(ids)
        onGone(ids)
        show()
    }

    private func drop(author: String) {
        forget(all.values.filter { $0.author == author }.map(\.id) + allPhotos.values.filter { $0.author == author }.map(\.id))
    }

    // MARK: - What is said here

    /// How loud it is here now, from 0 to 1.
    public func note(level: Double) {
        guard isSeated, !isOut, let me else { return }
        guard !gate.isLocked else { return lock() }
        let level = level.isFinite ? min(max(level, 0), 1) : 0, date = now()
        heard.add(level, at: date, of: me.deviceID)
        levels[me.card.yapperID] = level
        ownLevels.append((date, level))
        guard let first = ownLevels.first, date.timeIntervalSince(first.at) >= 0.9 else { return }
        // One for each tenth of a second, however often they come.
        let count = min(20, Int(date.timeIntervalSince(first.at) / YapTableLevels.step) + 1)
        var steps = [UInt8](repeating: 0, count: count)
        for one in ownLevels {
            let place = min(count - 1, Int(one.at.timeIntervalSince(first.at) / YapTableLevels.step))
            steps[place] = max(steps[place], UInt8(one.level * 255))
        }
        for place in steps.indices.dropFirst() where steps[place] == 0 { steps[place] = steps[place - 1] }
        ownLevels = []
        post(.levels(steps, from: first.at))
    }

    /// Whether what was heard here from `start` to `end` is this person's own.
    public func isMine(voice: YapTableVoice, from start: Date, to end: Date) -> Bool {
        guard isSeated, !isOut, let me else { return false }
        let others = seats.dropFirst().filter { $0.state == .here }
        var isLoudest: Bool?
        if others.isEmpty { isLoudest = true } else if let mine = heard.mean(me.deviceID, from: start, to: end) {
            let theirs = others.map { seat in seat.device.flatMap { heard.mean($0, from: start, to: end) } }
            // Somebody whose device says nothing might be the one who spoke.
            if !theirs.contains(where: { $0 == nil }) {
                isLoudest = zip(others, theirs).allSatisfy { seat, level in
                    (mine, me.deviceID.base64EncodedString()) > (level ?? 1, seat.device?.base64EncodedString() ?? "")
                }
            }
        }
        return YapTableAttribution.isMine(voice: voice, isLoudest: isLoudest, isEverybodyListening: isEverybodyListening)
    }

    /// Keeps it and tells the others, when it is this person's own. Nil otherwise, and nothing of it stays.
    ///
    /// - Parameter sound: made only when it is wanted.
    @discardableResult
    public func add(_ utterance: YapTableUtterance, sound: () -> Data? = { nil }) -> YapTableTurn? {
        guard !gate.isLocked else {
            lock()
            return nil
        }
        guard let me, isMine(voice: utterance.voice, from: utterance.start, to: utterance.end) else {
            if isSeated { hasGaps = hasGaps || !isEverybodyListening }
            return nil
        }
        let text = String(utterance.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(YapTableTurn.maxText))
        guard !text.isEmpty, all.count < Self.maxTurns else { return nil }
        let turn = YapTableTurn(
            id: utterance.id, author: me.card.yapperID, text: text, start: YapSpaces.whole(utterance.start), end: YapSpaces.whole(utterance.end))
        all[turn.id] = turn
        if utterance.voice == .mine { certain.insert(turn.id) }
        post(.turn(turn))
        if audio != .off, let sound = sound(), sound.count <= YapTablePhoto.maxBytes {
            sounds[turn.id] = sound
            post(.sound(turn.id, sound))
        }
        show()
        return turn
    }

    /// What was heard at the table, whoever it was. Only taken while everybody wants that.
    public func add(tableSound data: Data, start: Date) {
        guard !gate.isLocked, mayRecordWholeTable, start >= wholeSince, tableSounds.count < Self.maxTurns else { return }
        tableSounds.append((YapSpaces.whole(start), data))
    }

    /// The files that go with `record`.
    public var files: (photos: [YapTablePhoto], sounds: [(turn: UUID?, start: Date, data: Data)]) {
        guard isSeated, !gate.isLocked else { return ([], []) }
        return (photos, turns.compactMap { turn in sounds[turn.id].map { (turn.id, turn.start, $0) } } + tableSounds.map { (nil, $0.start, $0.data) })
    }

    /// `jpeg`: a copy to look at, without where and when it was taken in it (`YapSpacePicture`).
    public func add(photo jpeg: Data, takenAt: Date) throws {
        try gate.check()
        guard isSeated, !isOut, let me else { throw YapSpaces.Failure.notAllowed }
        guard jpeg.count <= YapTablePhoto.maxBytes, allPhotos.count < Self.maxPhotos else { throw YapSpaces.Failure.tooLarge }
        let photo = YapTablePhoto(id: UUID(), author: me.card.yapperID, takenAt: YapSpaces.whole(takenAt), jpeg: jpeg)
        allPhotos[photo.id] = photo
        post(.photo(photo))
        show()
    }

    /// The sound of a turn, when whoever said it shares that.
    public func sound(of turn: UUID) -> Data? { gate.isLocked || !turns.contains { $0.id == turn } ? nil : sounds[turn] }

    /// Has the Mac that was chosen read what this person said. Nil when none was, or it does not answer: then this
    /// device reads it itself.
    public func readElsewhere(_ sound: Data) async -> String? {
        guard isSeated, !isOut, !gate.isLocked, let reader, sound.count <= YapTablePhoto.maxBytes,
              let seat = seats.first(where: { $0.id == reader && $0.offersMac && $0.state == .here }), let device = seat.device else { return nil }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            post(.read(id, sound, by: reader), to: [device])
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.answer(id, nil) }
        }
    }

    private func answer(_ id: UUID, _ text: String?) { waiting.removeValue(forKey: id)?.resume(returning: text) }

    // MARK: - What the others say

    public func setNear(_ devices: [YapMeshNearDevice]) {
        guard !gate.isLocked else { return }
        let next = Dictionary(devices.map { ($0.device, $0) }) { a, _ in a }
        let new = Set(next.keys).subtracting(near.keys)
        near = next
        // Not with the link: one that is lost for a moment is made again.
        let old = now().addingTimeInterval(-Self.invitationLifetime)
        invitations.removeAll { $0.came < old && $0.id != knockedAt?.id }
        guard isSeated, !new.isEmpty else { return }
        beatNow()
        for device in new where isMember(next[device]?.identity) { post(.ping(at: now()), to: [device]) }
    }

    private func isMember(_ identity: Data?) -> Bool { seats.contains { $0.card.identityKey == identity && $0.state != .left } }

    /// - Parameter device: the one it came from, which may not be the one that wrote it.
    public func receive(_ data: Data, from device: Data) {
        guard !gate.isLocked else { return lock() }
        let date = now()
        guard let letter = try? YapTableLetter(data: data, now: date), seen[letter.id] == nil else { return }
        seen[letter.id] = date
        if seen.count > 20_000 { seen = seen.filter { date.timeIntervalSince($0.value) < 900 } }
        let isFromWriter = letter.device == device
        if letter.message.isDirect { if isFromWriter { takeDirect(letter) } } else { take(letter, passedOnBy: device) }
    }

    private func takeDirect(_ letter: YapTableLetter) {
        switch letter.message {
        case .invite(let title, let group, let startedAt, let cards):
            guard phase == .idle || id != letter.table, invitations.count < 8, cards.count <= YapDimension.maxMembers,
                  cards.contains(where: { $0.card.identityKey == letter.card.identityKey }), near[letter.device] != nil else { return }
            invitations.removeAll { $0.id == letter.table }
            invitations.append(YapTableInvitation(
                id: letter.table, title: YapperName.name(title), group: YapperName.name(group), from: letter.card, seats: cards.map(\.card),
                startedAt: startedAt, came: now(), device: letter.device))
        case .knock:
            guard isSeated, letter.table == id, !isOut, guests.count < 8 else { return }
            var generator = SystemRandomNumberGenerator()
            let guest = Guest(card: letter.card, isUnheard: false, device: letter.device, token: UInt32.random(in: 1 ... .max, using: &generator))
            guests.removeAll { $0.id == guest.id }
            guests.append(guest)
            playChime(guest.token)
        case .heard(let proof):
            guard isSeated, letter.table == id, let guest = guests.first(where: { $0.device == letter.device }) else { return }
            if proof == Self.proof(guest.token, letter.table, guest.device) { seat(guest) } else { mark(guest) }
        case .unheard:
            if letter.table == id, let guest = guests.first(where: { $0.device == letter.device }) { mark(guest) }
        case .ping(let at):
            guard isSeated, letter.table == id, isMember(letter.card.identityKey) else { return }
            post(.pong(at: at, answered: now()), to: [letter.device])
        case .pong(let at, let answered):
            if isSeated, letter.table == id { clock.add(letter.device, sent: at, theirs: answered, came: now()) }
        case .read(let id, let sound, let reader):
            guard isSeated, letter.table == self.id, reader == myID, offersMac, !isOut, let readForOthers, isMember(letter.card.identityKey),
                  sound.count <= YapTablePhoto.maxBytes else { return }
            let table = letter.table, asker = letter.card.yapperID, device = letter.device
            Task { @MainActor [weak self] in
                let text = await readForOthers(sound)
                // The offer may have been taken back, or the lock may have come on meanwhile.
                guard let self, self.id == table, self.offersMac, !self.isOut, !self.gate.isLocked, let text else { return }
                self.post(.wasRead(id, String(text.prefix(YapTableTurn.maxText)), to: asker), to: [device])
            }
        case .wasRead(let id, let text, let asker):
            if asker == myID, letter.card.yapperID == reader { answer(id, text) }
        default: break
        }
    }

    private func mark(_ guest: Guest) {
        if let place = guests.firstIndex(where: { $0.id == guest.id }) { guests[place].isUnheard = true }
    }

    private func take(_ letter: YapTableLetter, passedOnBy device: Data) {
        guard letter.table == id else { return }
        // Somebody at the door is let in by the one they knocked at, and by nobody else.
        if !isSeated {
            guard case .seated(let seat) = letter.message, let knockedAt, let me, seat.card.identityKey == me.card.identityKey,
                  letter.device == knockedAt.device, device == knockedAt.device else { return }
            let others = knockedAt.seats + [knockedAt.from]
            var known: Set<Data> = []
            sit(id: knockedAt.id, title: knockedAt.title, group: knockedAt.group, startedAt: knockedAt.startedAt, me,
                others: others.filter { known.insert($0.identityKey).inserted })
            self.knockedAt = nil
            if let place = seats.firstIndex(where: { $0.card.identityKey == letter.card.identityKey }) { seats[place].device = letter.device }
            return
        }
        let author = letter.card.yapperID
        guard author != myID, let place = seats.firstIndex(where: { $0.id == author }) else { return }
        // Somebody passes it on late, and its writer has taken it back since.
        guard letter.at >= seats[place].clearedBefore || !letter.message.isTheirOwn else { return }
        // On to the others, once.
        pass(letter, except: device)
        seats[place].device = letter.device
        seats[place].lastHeard = now()
        if let cleared = letter.cleared, cleared > seats[place].clearedBefore {
            // Also when the word that they sit out never came, and they are back already.
            seats[place].clearedBefore = cleared
            levels[author] = nil
            heard.forget(letter.device)
            // They are in the sound of the whole table too.
            (tableSounds, wholeSince) = ([], now())
            drop(author: author)
        }
        let wasOut = seats[place].state == .out
        switch letter.message {
        case .seated(let seat):
            guard seats.count < YapDimension.maxMembers, seat.card.yapperID != myID else { return }
            add(seat.card, device: nil)
            tellGuests()
        case .here(let audio, let offersMac, let isOut):
            seats[place].audio = audio
            seats[place].offersMac = offersMac
            let isBack = seats[place].state != .here && !isOut
            seats[place].state = isOut ? .out : .here
            if isOut, !wasOut {
                levels[author] = nil
                heard.forget(letter.device)
                drop(author: author)
            }
            if reader == author, !offersMac || isOut { reader = nil }
            if isOut || isBack { show() }
            wholeChanged()
        case .levels(let steps, let from):
            guard !wasOut, steps.count <= 40, let last = steps.last else { return }
            let offset = clock.offset(letter.device)
            for (index, step) in steps.enumerated() {
                heard.add(
                    Double(step) / 255, at: from.addingTimeInterval(offset + Double(index) * YapTableLevels.step), of: letter.device)
            }
            levels[author] = Double(last) / 255
        case .turn(let turn):
            guard !wasOut, turn.author == author, !turn.text.isEmpty, turn.text.count <= YapTableTurn.maxText, all[turn.id] == nil,
                  all.count < Self.maxTurns else { return }
            let offset = clock.offset(letter.device)
            let mine = YapTableTurn(
                id: turn.id, author: author, text: turn.text, start: YapSpaces.whole(turn.start.addingTimeInterval(offset)),
                end: YapSpaces.whole(turn.end.addingTimeInterval(offset)))
            all[turn.id] = mine
            show()
        case .photo(let photo):
            guard !wasOut, photo.author == author, photo.jpeg.count <= YapTablePhoto.maxBytes, allPhotos.count < Self.maxPhotos,
                  YapSpaceAsset.Format.jpeg.fits(photo.jpeg) else { return }
            allPhotos[photo.id] = photo
            show()
        case .sound(let id, let data):
            // Of one's own words and of nobody else's.
            guard !wasOut, all[id]?.author == author, seats[place].audio != .off, data.count <= YapTablePhoto.maxBytes else { return }
            sounds[id] = data
        case .takeBack(let ids):
            forget(ids.filter { all[$0]?.author == author || allPhotos[$0]?.author == author })
        case .leave:
            seats[place].state = .left
            levels[author] = nil
            if reader == author { reader = nil }
            tellGuests()
            show()
            wholeChanged()
        case .end: wasEnded = true
        default: break
        }
    }

    // MARK: - Now and then

    /// About once a second.
    public func tick() {
        guard isSeated else { return }
        guard !gate.isLocked else { return lock() }
        let date = now()
        if abs(date.timeIntervalSince(lastBeat)) >= Self.beat {
            beatNow()
            for (id, device) in near where isMember(device.identity) { post(.ping(at: date), to: [id]) }
        }
        var isChanged = false
        for place in seats.indices.dropFirst() where seats[place].state == .here && date.timeIntervalSince(seats[place].lastHeard) > Self.patience {
            seats[place].state = .away
            levels[seats[place].id] = nil
            if reader == seats[place].id { reader = nil }
            isChanged = true
        }
        if isChanged {
            show()
            wholeChanged()
        }
    }

    private func beatNow() {
        lastBeat = now()
        post(.here(audio: audio, offersMac: offersMac, isOut: isOut))
    }

    private func wholeChanged() {
        let isWhole = mayRecordWholeTable
        guard isWhole != wasWhole else { return }
        wasWhole = isWhole
        if isWhole { wholeSince = now() } else { tableSounds = [] }
        onWholeTable(isWhole)
    }

    /// Of somebody who is away nothing is shown either: nobody can tell whether they only lost the network. It is
    /// there again as soon as they are.
    private func show() {
        let shown = Set(seats.filter { $0.state == .here || $0.state == .left }.map(\.id))
        let turns = all.values.filter { shown.contains($0.author) }.sorted { ($0.start, $0.id.uuidString) < ($1.start, $1.id.uuidString) }
        if self.turns != turns { self.turns = turns }
        let photos = allPhotos.values.filter { shown.contains($0.author) }.sorted { ($0.takenAt, $0.id.uuidString) < ($1.takenAt, $1.id.uuidString) }
        if self.photos != photos { self.photos = photos }
    }

    private func post(_ message: YapTableMessage, to devices: Set<Data>? = nil) {
        guard !gate.isLocked, let me, let id else { return }
        lastDate = date()
        guard let letter = try? YapTableLetter(message, table: id, at: lastDate, cleared: clearedBefore, keys: me) else { return }
        seen[letter.id] = now()
        let to = devices ?? members()
        if devices == nil { leaveParting(id, me, to) }
        if !to.isEmpty { send(letter.data, to) }
    }

    private var clearedBefore: Date? { cleared.flatMap { $0.table == id ? $0.before : nil } }

    /// The time, but not before that of the last letter.
    private func date() -> Date {
        let now = YapSpaces.whole(now())
        guard lastDate > now else { return now }
        // Somebody set the clock back. The others take a letter from a little ahead, and refuse one from further.
        if lastDate.timeIntervalSince(now) < 300 { return lastDate }
        cleared = cleared.map { ($0.table, min($0.before, now)) }
        return now
    }

    /// Written anew with everything that is said, so that it always comes after all of it.
    private func leaveParting(_ table: UUID, _ me: YapperMeshKeys, _ devices: Set<Data>) {
        let date = lastDate.addingTimeInterval(0.001)
        let letter = try? YapTableLetter(.here(audio: .off, offersMac: false, isOut: true), table: table, at: date, cleared: date, keys: me)
        onParting(letter?.data, devices)
    }

    private func pass(_ letter: YapTableLetter, except device: Data) {
        let to = members().subtracting([device, letter.device])
        if !to.isEmpty { send(letter.data, to) }
    }

    private func members() -> Set<Data> { Set(near.values.filter { isMember($0.identity) }.map(\.device)) }
}
