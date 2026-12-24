import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Who this device is and whom it knows, as long as Privacy Lock is off.
public struct YapMeshPeople: Sendable, YapperSecret {
    public var keys: YapperMeshKeys
    public var contacts: [YapperCard]
    /// The identity keys of those of them who were met in person. Only they can be put into a group.
    public var met: Set<Data>

    public init(keys: YapperMeshKeys, contacts: [YapperCard], met: Set<Data>) {
        self.keys = keys
        self.contacts = contacts
        self.met = met
    }

    public init(keys: YapperMeshKeys, contacts: [YapperContact]) {
        self.init(
            keys: keys, contacts: contacts.map(\.card), met: Set(contacts.filter { $0.trust != .addedViaLink }.map(\.card.identityKey)))
    }
}

/// Chats on this device: the store, the links and the timers, held to Privacy Lock and to
/// `YapMeshPresence`.
///
/// Everything happens on one queue. `lock()` waits for the step that is running, which is short, and when
/// it returns there is no listener, no record, no link, no open file and no key here.
public final class YapMeshEngine: @unchecked Sendable {
    /// Another token this often, and with it another name and other tags.
    static let tokenLifetime: TimeInterval = 600
    /// Where the key of the file is kept.
    public static let keychainService = YapMeshStore.service
    private static let tickInterval: TimeInterval = 15
    private static let handshakeTime: TimeInterval = 10
    /// The device with the smaller token dials. When it does not, for whatever reason, the other one does.
    private static let patience: TimeInterval = 8
    /// The longest message in which a device says who it is.
    private static let maxHello = 8_192
    private static let maxStrangers = 32
    /// Whoever asks for more than this without taking it is not talked to any longer.
    private static let maxQueued = 24 * 1_024 * 1_024
    /// How often it is told that somebody is typing, and how long that holds.
    private static let livePace: TimeInterval = 3
    /// How long a last word may take. After that the link is cut, whether or not it arrived.
    private static let partingTime: TimeInterval = 1
    private static let liveTime: TimeInterval = 6

    /// All that there is while the store is open. Only touched on the queue, as is `Link`.
    private final class Session: @unchecked Sendable {
        let store: YapMeshStore
        let mailroom: YapMeshMailroom
        var contacts: [YapperCard]
        var candidates: [YapMeshCandidate]
        /// Those a link may be made with: the contacts, and who is in a group with them.
        var others: [YapperCard]
        var links: [Data: Link] = [:]
        /// At the same table as this person, and neither contacts nor in a group. Only asides go to and fro (`setGuests`).
        private(set) var guests: [YapperCard] = []
        private var tableCards: [YapperCard] = []

        init(store: YapMeshStore, mailroom: YapMeshMailroom, people: YapMeshPeople) {
            self.store = store
            self.mailroom = mailroom
            contacts = people.contacts
            others = []
            candidates = []
            _ = findOthers()
        }

        /// Whether they are not the same as before.
        func findOthers() -> Bool {
            let found = contacts + mailroom.companions.values.sorted { $0.yapperID < $1.yapperID }
            let nextGuests = filterGuests(tableCards, among: found)
            guard found != others || nextGuests != guests || candidates.isEmpty else { return false }
            others = found
            guests = nextGuests
            rebuildCandidates()
            return true
        }

        func setGuests(_ cards: [YapperCard]) {
            tableCards = cards
            guests = filterGuests(cards, among: others)
            rebuildCandidates()
        }

        func isGuest(_ identity: Data) -> Bool { guests.contains { $0.identityKey == identity } }

        private func filterGuests(_ cards: [YapperCard], among known: [YapperCard]) -> [YapperCard] {
            let me = mailroom.keys.card.identityKey
            return cards.filter { card in card.identityKey != me && !known.contains { $0.identityKey == card.identityKey } }
        }

        private func rebuildCandidates() {
            let keys = mailroom.keys
            candidates = [YapMeshCandidate(identityKey: keys.card.identityKey, shared: keys.ownDevicesKey())]
                + (others + guests).compactMap { card in
                    (try? keys.pairKey(with: card)).map { YapMeshCandidate(identityKey: card.identityKey, shared: $0) }
                }
        }
    }

    private final class Link: @unchecked Sendable {
        let channel: YapMeshChannel
        let exchange: YapMeshExchange
        let kind: YapperDeviceKind
        let isGuest: Bool
        var cipher: YapMeshLinkCipher
        /// The device that dialled.
        let dialler: Data
        var token: Data
        let outbox: AsyncStream<Data>.Continuation
        var tasks: [Task<Void, Never>] = []
        /// It only waits for its last word to arrive. Nothing that comes over it is looked at any more.
        var isLeaving = false
        private let lock = NSLock()
        private var queued = 0

        /// Bytes that go into the channel, or have gone. How many are waiting then.
        @discardableResult
        func count(_ bytes: Int) -> Int {
            lock.withLock {
                queued += bytes
                return queued
            }
        }

        /// What this side has told last of what is done here, and when.
        var told = (live: YapMeshLive.nothing, at: Date.distantPast)

        init(channel: YapMeshChannel, exchange: YapMeshExchange, kind: YapperDeviceKind, isGuest: Bool, cipher: YapMeshLinkCipher,
             dialler: Data, token: Data, outbox: AsyncStream<Data>.Continuation) {
            self.channel = channel
            self.exchange = exchange
            self.kind = kind
            self.isGuest = isGuest
            self.cipher = cipher
            self.dialler = dialler
            self.token = token
            self.outbox = outbox
        }

        func end() {
            exchange.finish()
            outbox.finish()
            channel.close()
            tasks.forEach { $0.cancel() }
        }
    }

    /// One that is being dialled. The secret shared with them is here and not in the task, so that it is gone
    /// as soon as this is.
    private struct Dial {
        let candidate: YapMeshCandidate
        let task: Task<Void, Never>
    }

    private struct Attempt {
        var token: Data
        var firstSeen: Date
        var next: Date
        var failures = 0
        var isRunning = false
    }

    private let gate: YapMeshGate
    private let people: @Sendable () throws -> YapMeshPeople
    private let conditions: @Sendable () -> YapMeshConditions
    private let folder: YapMeshFolderProviding
    private let secrets: YapperSecretStoring
    private let transport: YapMeshTransport
    private let app: String
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "app.yap.mesh.engine", qos: .userInitiated, autoreleaseFrequency: .workItem)

    // All of this on `queue`.
    private var session: Session?
    private var status = YapMeshStatus() { didSet { if status != oldValue { statusChanged?(status) } } }
    private var isRunning = false
    private var isSuspended = false
    private var token = Data()
    private var lastToken: Data?
    private var tokenMade = Date.distantPast
    private var shown: YapMeshAdvertisement?
    private var usedKeys: Set<Data> = []
    private var sightings: [String: YapMeshSighting] = [:]
    private var attempts: [String: Attempt] = [:]
    private var dials: [UUID: Dial] = [:]
    /// Connections that have not shown yet who they are.
    private var strangers: [ObjectIdentifier: YapMeshChannel] = [:]
    private var timer: DispatchSourceTimer?
    private var lastTidy = Date.distantPast
    private var isPumping = false
    private var changed: (@Sendable () -> Void)?
    private var statusChanged: (@Sendable (YapMeshStatus) -> Void)?
    private var arrived: (@Sendable ([YapMeshArrival]) -> Void)?
    private var overheard: (@Sendable (YapMeshAside) -> Void)?
    /// Whoever is at the same table. Gone with the lock.
    private var guests: [YapperCard] = []
    /// What is said when Ghost Mode comes on, and to whom (`setParting`).
    private var parting: (data: Data, topic: UInt8, devices: Set<Data>)?
    /// Links that are over, except for that.
    private var leaving: [Link] = []
    private var expiry: DispatchWorkItem?
    /// Counts what contacts are doing, so that an old one that runs out does not end a new one.
    private var liveCount = 0
    private var liveOf: [String: Int] = [:]

    /// - Parameters:
    ///   - people: reads the vault. Throws under Privacy Lock.
    ///   - conditions: read afresh each time that it matters.
    public init(
        gate: YapMeshGate, folder: YapMeshFolderProviding, secrets: YapperSecretStoring, transport: YapMeshTransport, app: String,
        people: @escaping @Sendable () throws -> YapMeshPeople, conditions: @escaping @Sendable () -> YapMeshConditions,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.gate = gate
        self.folder = folder
        self.secrets = secrets
        self.transport = transport
        self.app = app
        self.people = people
        self.conditions = conditions
        self.now = now
    }

    deinit {
        timer?.cancel()
        transport.stop()
        dials.values.forEach { $0.task.cancel() }
        session?.links.values.forEach { $0.end() }
        leaving.forEach { $0.end() }
        session?.store.close()
    }

    /// `changed`: a chat is not as it was. `arrived`: messages of others that are new, for a notification.
    /// All of them come on a queue of the engine's.
    public func observe(
        changed: @escaping @Sendable () -> Void, status: @escaping @Sendable (YapMeshStatus) -> Void,
        arrived: @escaping @Sendable ([YapMeshArrival]) -> Void = { _ in }
    ) {
        queue.sync {
            self.changed = changed
            self.arrived = arrived
            statusChanged = status
            status(self.status)
        }
    }

    // MARK: - Beside the chats

    /// What comes that is not about chats, on a queue of the engine's.
    public func observeAsides(_ body: (@Sendable (YapMeshAside) -> Void)?) { queue.sync { overheard = body } }

    /// Only over a link that is up, never kept and never carried.
    ///
    /// - Parameter devices: nil for every device that is linked now.
    public func tell(_ data: Data, topic: UInt8, to devices: Set<Data>? = nil) {
        guard data.count <= YapMeshAside.maxBytes else { return }
        queue.async { [weak self] in
            guard let self, let session = self.mayLink() else { return }
            for (device, link) in session.links where devices?.contains(device) != false { self.send(.aside(topic, data), link) }
        }
    }

    /// The last thing these devices hear from this one when Ghost Mode comes on, and the only one: whoever turns it on
    /// takes something back, and by the time anybody could say so there is no link any more. So it is left here
    /// beforehand, and goes out in the moment in which the engine falls silent, whoever noticed first. Nothing else
    /// sends it, and Privacy Lock takes it away.
    public func setParting(_ data: Data?, topic: UInt8, to devices: Set<Data>) {
        guard (data?.count ?? 0) <= YapMeshAside.maxBytes else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.parting = self.gate.isLocked || devices.isEmpty ? nil : data.map { ($0, topic, devices) }
        }
    }

    /// The cards of those who are at the same table, for as long as they are. A link can be made with them then. Each
    /// shows the other who it is, as in any link, and after that nothing but asides goes over it: no chat, and nothing
    /// about them is written down.
    public func setGuests(_ cards: [YapperCard]) {
        queue.async { [weak self] in
            guard let self, !self.gate.isLocked, self.guests != cards else { return }
            self.guests = cards
            guard let session = self.session else { return }
            session.setGuests(cards)
            for link in session.links.values where link.isGuest && !session.isGuest(link.exchange.identity) { self.end(link) }
            // The tags are for them as well now, or not any more.
            self.tokenMade = .distantPast
            self.settle()
        }
    }

    // MARK: - Privacy Lock

    /// First of all. What is being worked on is finished, and nothing of it is given to anybody.
    public func shutGate() { gate.say(true) }

    /// Shuts the gate, and everything behind it before this returns.
    public func lock() {
        gate.say(true)
        queue.sync { shut() }
    }

    /// The app has seen that the lock is off. What is saved is asked all the same.
    public func unlock() {
        gate.say(false)
        queue.async { [weak self] in self?.settle() }
    }

    /// Something that decides whether this device may be noticed is another now, or a contact came or went.
    /// Going silent is done when this returns, but for a last word that is on its way (`setParting`).
    public func refresh() {
        queue.sync {
            guard !gate.isLocked else { return shut() }
            settlePresence()
        }
        queue.async { [weak self] in
            self?.reloadPeople()
            self?.settle()
        }
    }

    /// The app is put away: no links and no open file, and none until `resume`, whoever asks for a chat.
    public func suspend() {
        queue.sync {
            isSuspended = true
            shut()
        }
    }

    public func resume() {
        queue.async { [weak self] in
            self?.isSuspended = false
            self?.settle()
        }
    }

    /// Every use of the store goes through here. Nil under lock.
    private func open() -> Session? {
        guard !gate.isLocked else {
            shut()
            return nil
        }
        guard !isSuspended else { return nil }
        if let session { return session }
        do {
            let people = try people()
            let store = try YapMeshStore(folder: folder, secrets: secrets, owner: people.keys.card.identityKey, now: now())
            do {
                let mailroom = try YapMeshMailroom(store: store, keys: people.keys, contacts: people.contacts, met: people.met, now: now)
                guard !gate.isLocked else {
                    store.close()
                    shut()
                    return nil
                }
                mailroom.isLocked = { [gate] in gate.isLocked }
                mailroom.freeSpace = { [blobs = store.blobs] in blobs.freeSpace() }
                let new = Session(store: store, mailroom: mailroom, people: people)
                new.setGuests(guests)
                session = new
                status.isOpen = true
                status.trouble = nil
                startTimer()
                watchExpiry()
                return new
            } catch {
                store.close()
                throw error
            }
        } catch YapperVault.Failure.locked { shut() } catch YapperVault.Failure.noIdentity { shut() } catch YapMesh.Failure.notYours {
            status.trouble = .notYours
        } catch { status.trouble = .unreadable }
        return nil
    }

    private func shut() {
        // First what others can see and hear, then the file, then what is in memory.
        silence()
        leaving.forEach { $0.end() }
        leaving = []
        parting = nil
        timer?.cancel()
        timer = nil
        expiry?.cancel()
        expiry = nil
        if let session {
            // Never much: the log goes into the file by itself every 500 pages.
            session.store.checkpoint()
            session.store.close()
        }
        session = nil
        if gate.isLocked { guests = [] }
        token = Data()
        lastToken = nil
        usedKeys = []
        isPumping = false
        status = YapMeshStatus()
    }

    /// No transport, no link, and nobody known to be near.
    private func silence() {
        let last = isGhost ? parting : nil
        if isRunning { transport.stop() }
        isRunning = false
        shown = nil
        tokenMade = .distantPast
        sightings = [:]
        attempts = [:]
        dials.values.forEach { $0.task.cancel() }
        dials = [:]
        strangers.values.forEach { $0.close() }
        strangers = [:]
        let links = session?.links ?? [:]
        session?.links = [:]
        for (device, link) in links {
            if let last, last.devices.contains(device) { part(link, saying: last.data, last.topic) } else { link.end() }
        }
        status.presence = .silent
        status.linked = []
        status.linkedDevices = []
        status.near = []
        status.live = [:]
        status.isNetworkUnavailable = false
    }

    /// Known to be on. What cannot be told is a reason to be silent, and none to take anything back.
    private var isGhost: Bool {
        guard !gate.isLocked, parting != nil else { return false }
        let conditions = conditions()
        return conditions.isPrivacyLocked == false
            && (conditions.isGhostModeOn == true || conditions.visibility.mode(at: now()) == .ghost)
    }

    /// The other side closes it once it has heard that: only then is it sure that nothing got lost on the way.
    private func part(_ link: Link, saying data: Data, _ topic: UInt8) {
        link.isLeaving = true
        leaving.append(link)
        link.exchange.finish()
        send(.aside(topic, data), link)
        send(.bye, link)
        link.outbox.finish()
        queue.asyncAfter(deadline: .now() + Self.partingTime) { [weak self] in self?.end(link) }
    }

    // MARK: - Being near

    private func presence() -> YapMeshPresence {
        guard let session else { return .silent }
        let conditions = conditions()
        return YapMeshPresence.presence(
            isPrivacyLocked: gate.isLocked ? true : conditions.isPrivacyLocked, visibility: conditions.visibility,
            isGhostModeOn: conditions.isGhostModeOn, isNearbyOn: conditions.isNearbyOn, hasIdentity: !session.mailroom.isRemoved,
            now: now())
    }

    private func settle() {
        guard open() != nil else { return }
        settlePresence()
        pumpSoon()
    }

    /// The one place that starts a transport.
    private func settlePresence() {
        guard let session else { return }
        let presence = presence()
        if session.mailroom.isRemoved { status.trouble = .removed }
        guard presence != .silent else {
            if isRunning || status.presence != .silent { silence() }
            return
        }
        let now = now(), keys = session.mailroom.keys
        let isStale = abs(now.timeIntervalSince(tokenMade)) >= Self.tokenLifetime
        if isStale || shown == nil {
            lastToken = token.isEmpty ? nil : token
            token = YapMesh.randomBytes(YapMeshHello.tokenBytes)
            tokenMade = now
            usedKeys = usedKeys.count > 10_000 ? [] : usedKeys
            for link in session.links.values { send(.token(token), link) }
        }
        let name = presence == .everyone ? keys.card.name : nil
        if isStale || shown == nil || shown?.name != name || !isRunning || status.isNetworkUnavailable {
            let tags: [Data]
            if let shown, !isStale { tags = shown.tags } else {
                tags = (try? keys.tags(for: session.guests + session.others, token: token, now: now)) ?? []
            }
            let next = YapMeshAdvertisement(token: token, ownTag: keys.ownDeviceTag(token: token, now: now), tags: tags, name: name)
            shown = next
            isRunning = true
            transport.start(advertising: next) { [weak self] event in self?.queue.async { [weak self] in self?.take(event) } }
        }
        status.presence = presence
        dialAll()
    }

    /// Asked again before every step of a link: what was so when it began may not be so any more.
    private func mayLink() -> Session? {
        guard !gate.isLocked else {
            shut()
            return nil
        }
        guard isRunning, let session else { return nil }
        guard presence() != .silent else {
            silence()
            return nil
        }
        return session
    }

    private func take(_ event: YapMeshTransportEvent) {
        guard mayLink() != nil else {
            if case .incoming(let channel) = event { channel.close() }
            return
        }
        switch event {
        case .available(let isAvailable): status.isNetworkUnavailable = !isAvailable
        case .sighted(let all):
            sightings = Dictionary(all.map { ($0.id, $0) }) { a, _ in a }
            attempts = attempts.filter { sightings[$0.key] != nil || $0.value.isRunning }
            dialAll()
        case .incoming(let channel): answer(channel)
        }
    }

    // MARK: - Making a link

    private func dialAll() {
        guard let session else { return }
        let now = now()
        for sighting in sightings.values where sighting.advertisement.token != token {
            var attempt = attempts[sighting.id] ?? Attempt(token: sighting.advertisement.token, firstSeen: now, next: now)
            if attempt.token != sighting.advertisement.token, !attempt.isRunning {
                // It has begun again since. What failed before says nothing about now.
                attempt = Attempt(token: sighting.advertisement.token, firstSeen: now, next: now)
            }
            defer { attempts[sighting.id] = attempt }
            guard !attempt.isRunning, attempt.next <= now,
                  !session.links.values.contains(where: { $0.token == sighting.advertisement.token })
            else { continue }
            let isMyTurn = token.lexicographicallyPrecedes(sighting.advertisement.token)
            guard isMyTurn || now.timeIntervalSince(attempt.firstSeen) >= Self.patience else {
                queue.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
                    if self?.mayLink() != nil { self?.dialAll() }
                }
                attempt.next = attempt.firstSeen.addingTimeInterval(Self.patience)
                continue
            }
            guard let candidate = candidate(for: sighting, session) else { continue }
            attempt.isRunning = true
            dial(sighting, candidate)
        }
    }

    private func candidate(for sighting: YapMeshSighting, _ session: Session) -> YapMeshCandidate? {
        let keys = session.mailroom.keys, seen = sighting.advertisement, now = now()
        for shift in [0, -YapperTag.bucketSeconds, YapperTag.bucketSeconds]
        where keys.ownDeviceTag(token: seen.token, now: now.addingTimeInterval(shift)) == seen.ownTag {
            return session.candidates.first
        }
        guard let card = keys.matches(seen.tags, among: session.guests + session.others, token: seen.token, now: now).first else { return nil }
        return session.candidates.first { $0.identityKey == card.identityKey }
    }

    private func hello(_ session: Session) -> YapMeshHello {
        let mailroom = session.mailroom
        return YapMeshHello(
            certificate: mailroom.keys.certificate, roster: mailroom.roster, cardRevision: mailroom.keys.card.revision, token: token,
            app: app)
    }

    private func handshake(_ session: Session) -> YapMeshHandshake {
        YapMeshHandshake(keys: session.mailroom.keys, hello: hello(session), now: now()) { [weak session] in
            session?.mailroom.isRemoved($0) ?? true
        }
    }

    /// One step of a handshake, on the queue, and only while there may be a link at all.
    private func step<T>(_ body: @escaping (YapMeshEngine, Session) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let session = self.mayLink() else { return continuation.resume(throwing: YapMeshLinkProblem.locked) }
                continuation.resume(with: Result { try body(self, session) })
            }
        }
    }

    /// Closes the channel when it takes too long, which ends whoever waits for it.
    private func limit(_ channel: YapMeshChannel) -> DispatchWorkItem {
        let end = DispatchWorkItem { [weak channel] in channel?.close() }
        queue.asyncAfter(deadline: .now() + Self.handshakeTime, execute: end)
        return end
    }

    private func dial(_ sighting: YapMeshSighting, _ candidate: YapMeshCandidate) {
        let id = UUID(), identity = candidate.identityKey
        let task = Task.detached(priority: .utility) { [weak self, transport] in
            var channel: YapMeshChannel?
            var failure: Error?
            do {
                let opened = try await transport.dial(sighting)
                channel = opened
                // It connected in the moment in which it was given up.
                try Task.checkCancellation()
                guard let self else { return opened.close() }
                try await self.introduce(opened, token: sighting.advertisement.token, id)
            } catch {
                channel?.close()
                failure = error
            }
            let key = channel.map { ObjectIdentifier($0) }
            self?.queue.async { [weak self, failure] in
                if let key { self?.strangers[key] = nil }
                self?.ended(id, sighting.id, failure, identity)
            }
        }
        dials[id] = Dial(candidate: candidate, task: task)
        // Whoever has just left is looked for without end. A handshake that has begun has its own limit, and
        // does not mind this one.
        queue.asyncAfter(deadline: .now() + Self.handshakeTime) { [weak self] in self?.dials[id]?.task.cancel() }
    }

    /// Throws once this device has been silent since it dialled, also when it is not any more.
    private func candidate(of dial: UUID) throws -> YapMeshCandidate {
        guard let dial = dials[dial] else { throw YapMeshLinkProblem.locked }
        return dial.candidate
    }

    private func introduce(_ channel: YapMeshChannel, token: Data, _ dial: UUID) async throws {
        let limit = limit(channel)
        defer { limit.cancel() }
        let (handshake, first) = try await step { engine, session in
            let candidate = try engine.candidate(of: dial)
            engine.strangers[ObjectIdentifier(channel)] = channel
            let handshake = engine.handshake(session)
            return (handshake, try handshake.dial(candidate, token: token))
        }
        try await channel.send(first)
        let answer = try await channel.receive(atMost: Self.maxHello)
        let last = try await step { engine, _ in
            _ = try engine.candidate(of: dial)
            return try handshake.finish(answer)
        }
        try await channel.send(last.message)
        try await step { engine, session in
            engine.strangers[ObjectIdentifier(channel)] = nil
            _ = try engine.candidate(of: dial)
            try engine.join(channel, last.peer.get(), handshake, isDialler: true, session)
        }
    }

    private func ended(_ dial: UUID, _ sighting: String, _ error: Error?, _ identity: Data) {
        // Nil when it was cancelled. There may be another one to the same device by now.
        guard dials.removeValue(forKey: dial) != nil else { return }
        note(error, identity)
        guard var attempt = attempts[sighting] else { return }
        attempt.isRunning = false
        attempt.failures = error == nil ? 0 : attempt.failures + 1
        attempt.next = now().addingTimeInterval(min(120, 5 * pow(2, Double(attempt.failures))))
        attempts[sighting] = attempt
        // It may show another token by now.
        if error != nil { dialAll() }
    }

    private func note(_ error: Error?, _ identity: Data) {
        // The gate is not open any more, or this was somebody else a moment ago.
        guard let session, identity != session.mailroom.keys.card.identityKey else { return }
        let id = YapperID.id(of: identity)
        switch error as? YapMeshLinkProblem {
        case .versions: status.needsUpdate.insert(id)
        case .wrongIdentity: status.wrongIdentity.insert(id)
        default: break
        }
    }

    private func answer(_ channel: YapMeshChannel) {
        guard strangers.count < Self.maxStrangers else { return channel.close() }
        strangers[ObjectIdentifier(channel)] = channel
        Task.detached(priority: .utility) { [weak self] in
            do { try await self?.listen(to: channel) } catch { channel.close() }
            self?.queue.async { [weak self] in self?.strangers[ObjectIdentifier(channel)] = nil }
        }
    }

    private func listen(to channel: YapMeshChannel) async throws {
        let limit = limit(channel)
        defer { limit.cancel() }
        // Whoever says anything else, or more, is not answered: not with an error, not with a byte.
        let first = try await channel.receive(atMost: YapMeshHandshake.firstBytes)
        let (handshake, message) = try await step { engine, session in
            let handshake = engine.handshake(session)
            let message = try handshake.answer(
                first, among: session.candidates, tokens: [engine.token, engine.lastToken].compactMap { $0 },
                isNew: { engine.usedKeys.insert($0).inserted })
            return (handshake, message)
        }
        try await channel.send(message)
        let last = try await channel.receive(atMost: Self.maxHello)
        try await step { engine, session in
            engine.strangers[ObjectIdentifier(channel)] = nil
            do { try engine.join(channel, handshake.accept(last), handshake, isDialler: false, session) } catch {
                if let identity = handshake.identity { engine.note(error, identity) }
                throw error
            }
        }
    }

    /// Both have shown who they are.
    private func join(
        _ channel: YapMeshChannel, _ peer: YapMeshPeer, _ handshake: YapMeshHandshake, isDialler: Bool, _ session: Session
    ) throws {
        // They may have been taken off the contacts since the first message.
        let isGuest = session.isGuest(peer.identityKey)
        guard peer.identityKey == session.mailroom.keys.card.identityKey || session.mailroom.isKnown(peer.identityKey) || isGuest
        else { throw YapMeshLinkProblem.stranger }
        let mine = session.mailroom.keys.deviceID, dialler = isDialler ? mine : peer.device
        if let old = session.links[peer.device] {
            // Both dialled: of the two the one from the smaller device stays, and both see it the same way.
            // A second one from the same side means that the first is dead.
            guard old.dialler == dialler || dialler.lexicographicallyPrecedes(old.dialler) else {
                old.token = peer.hello.token
                return channel.close()
            }
            end(old)
        }
        let id = YapperID.id(of: peer.identityKey)
        status.needsUpdate.remove(id)
        status.wrongIdentity.remove(id)
        let (stream, outbox) = AsyncStream<Data>.makeStream()
        let link = Link(
            channel: channel,
            exchange: isGuest ? session.mailroom.visit(peer, over: channel.kind) : try session.mailroom.begin(peer, over: channel.kind),
            kind: peer.hello.certificate.kind, isGuest: isGuest,
            cipher: try handshake.cipher(now: now()), dialler: dialler, token: peer.hello.token, outbox: outbox)
        session.links[peer.device] = link
        showLinks(session)
        link.tasks = [
            Task.detached(priority: .utility) { [weak self, weak link] in
                do {
                    for await message in stream {
                        try await channel.send(message)
                        link?.count(-message.count)
                    }
                } catch {}
                self?.queue.async { [weak self] in if let link, !link.isLeaving { self?.end(link) } }
            },
            Task.detached(priority: .utility) { [weak self, weak link] in
                do {
                    while !Task.isCancelled {
                        let message = try await channel.receive(atMost: 65_535)
                        // One at a time: what comes faster than it can be dealt with waits on the other side.
                        await withCheckedContinuation { done in
                            guard let self else { return done.resume() }
                            self.queue.async { [weak self] in
                                if let link { self?.receive(message, link) }
                                done.resume()
                            }
                        }
                    }
                } catch {}
                self?.queue.async { [weak self] in if let link { self?.end(link) } }
            }
        ]
        // It is up to date with everything, or needs to be told.
        pump(link, session)
        changed?()
    }

    private func end(_ link: Link) {
        link.end()
        leaving.removeAll { $0 === link }
        guard let session, session.links[link.exchange.device] === link else { return }
        session.links[link.exchange.device] = nil
        showLinks(session)
        dialAll()
        // A file that was on its way may be had from somebody else.
        pumpSoon()
    }

    private func showLinks(_ session: Session) {
        let known = session.links.filter { !$0.value.isGuest }
        status.linked = Set(known.values.map { YapperID.id(of: $0.exchange.identity) })
        status.linkedDevices = Set(known.keys)
        status.near = session.links.values.map(Self.near).sorted { $0.device.lexicographicallyPrecedes($1.device) }
        status.live = status.live.filter { status.linked.contains($0.key) }
    }

    private static func near(_ link: Link) -> YapMeshNear {
        YapMeshNear(
            identity: link.exchange.identity, device: link.exchange.device, kind: link.kind, isOwn: link.exchange.isOwn, isGuest: link.isGuest)
    }

    /// It holds for six seconds, unless it is told again.
    private func show(_ live: YapMeshLive, _ identity: Data) {
        let id = YapperID.id(of: identity)
        status.live[id] = live == .nothing ? nil : live
        liveCount += 1
        let count = liveCount
        liveOf[id] = count
        guard live != .nothing else { return }
        queue.asyncAfter(deadline: .now() + Self.liveTime) { [weak self] in
            guard let self, self.liveOf[id] == count else { return }
            self.status.live[id] = nil
        }
    }

    private func tell(_ arrivals: [Data], _ session: Session) {
        guard !arrivals.isEmpty, let arrived else { return }
        let me = session.mailroom.keys.card.identityKey, muted = try? session.store.privates([.mute])
        let told = arrivals.compactMap { id -> YapMeshArrival? in
            guard let message = try? session.store.message(id, me: me), message.isUnread, let muted,
                  let chat = try? session.store.chat(message.conversation) else { return nil }
            let isGroup = chat.manifest != nil
            return YapMeshArrival(
                message: message, peer: isGroup ? YapMeshGroup.key(chat.id) : YapperID.id(of: chat.peer), title: chat.title,
                author: isGroup ? message.authorName : nil,
                isMuted: muted.contains { $0.chat == message.conversation && $0.value.first == 1 })
        }
        if !told.isEmpty, !gate.isLocked { arrived(told) }
    }

    // MARK: - Over a link

    private func send(_ frame: YapMeshFrame, _ link: Link) {
        do {
            for message in try link.cipher.seal(frame.data, now: now()) {
                guard link.count(message.count) <= Self.maxQueued else { return end(link) }
                link.outbox.yield(message)
            }
        } catch { end(link) }
    }

    private func receive(_ message: Data, _ link: Link) {
        guard !link.isLeaving else { return }
        guard let session = mayLink(), session.links[link.exchange.device] === link else { return link.end() }
        do {
            guard let data = try link.cipher.open(message) else { return }
            let frame = try YapMeshFrame(data: data)
            if case .token(let token) = frame { link.token = token }
            if case .aside(let topic, let data) = frame {
                guard data.count <= YapMeshAside.maxBytes else { return end(link) }
                guard !gate.isLocked else { return shut() }
                overheard?(YapMeshAside(topic: topic, data: data, from: Self.near(link)))
                return
            }
            // Nothing of what a guest says is for the chats.
            guard !link.isGuest else {
                if case .bye = frame { end(link) }
                return
            }
            let answer = try session.mailroom.handle(frame, link.exchange)
            // The lock may have come on while this was being opened. Nothing of it is said or shown then.
            guard !gate.isLocked else { return shut() }
            answer.frames.forEach { send($0, link) }
            if let live = answer.live { show(live, link.exchange.identity) }
            tell(answer.arrived, session)
            if !answer.arrived.isEmpty { watchExpiry() }
            if case .bye = frame { return end(link) }
            if case .want = frame { pump(link, session) }
            guard answer.hasChanged else { return }
            followGroups(session)
            // Somebody was taken off a list: also this device, or one that is linked now.
            if case .roster = frame { dropRemoved(session) }
            pumpSoon()
            changed?()
        } catch YapMesh.Failure.locked { shut() } catch YapMesh.Failure.unsupportedVersion {
            // From a newer Yap. The rest is still good.
        } catch {
            // Also when there was no room to keep it: nothing was acknowledged, so it is sent again.
            end(link)
        }
    }

    private func dropRemoved(_ session: Session) {
        for link in session.links.values where session.mailroom.isRemoved(link.exchange.device) { end(link) }
        if session.mailroom.isRemoved { settlePresence() }
    }

    private func pump(_ link: Link, _ session: Session) {
        guard !link.isGuest else { return }
        do { for frame in try session.mailroom.pump(link.exchange) { send(frame, link) } } catch { end(link) }
    }

    /// Once for all that has happened by then.
    private func pumpSoon() {
        guard !isPumping, session != nil else { return }
        isPumping = true
        queue.async { [weak self] in
            guard let self, self.isPumping else { return }
            self.isPumping = false
            guard let session = self.mayLink() else { return }
            for link in session.links.values { self.pump(link, session) }
        }
    }

    // MARK: - Now and then

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    /// What runs out is taken out at that moment, on the sender's devices as on the others.
    private func watchExpiry() {
        expiry?.cancel()
        expiry = nil
        guard let session, !gate.isLocked, let next = try? session.mailroom.expire() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.gate.isLocked else { return }
            self.watchExpiry()
            self.changed?()
        }
        expiry = work
        queue.asyncAfter(deadline: .now() + min(max(next.timeIntervalSince(now()), 0.05), 3_600), execute: work)
    }

    private func tick() {
        guard !gate.isLocked, let session else { return shut() }
        if (try? session.mailroom.isAnythingOver) != false {
            watchExpiry()
            changed?()
        }
        if abs(now().timeIntervalSince(lastTidy)) >= 3_600 {
            lastTidy = now()
            try? session.mailroom.tidy()
        }
        settlePresence()
    }

    /// For tests: what the timer does.
    func tickNow() { queue.sync { tick() } }

    private func reloadPeople() {
        guard let session, !gate.isLocked else { return }
        guard let people = try? people(), people.keys.card.identityKey == session.mailroom.keys.card.identityKey else {
            // Nobody any more, or somebody else.
            return shut()
        }
        guard people.contacts != session.contacts || people.met != session.mailroom.met else { return }
        session.contacts = people.contacts
        session.mailroom.setContacts(people.contacts, met: people.met)
        session.setGuests(guests)
        followGroups(session)
        // A guest who is known by now is linked anew, and so is somebody who is only a guest now or unknown.
        for link in session.links.values where !link.exchange.isOwn
            && ((link.isGuest && !session.isGuest(link.exchange.identity))
                || (!link.isGuest && !session.mailroom.isKnown(link.exchange.identity)))
        { end(link) }
        // The tags are for those who are contacts now.
        tokenMade = .distantPast
    }

    /// Somebody may be in a group with this person now who was not, or not any more.
    private func followGroups(_ session: Session) {
        guard session.findOthers() else { return }
        for link in session.links.values where !link.exchange.isOwn
            && ((link.isGuest && !session.isGuest(link.exchange.identity))
                || (!link.isGuest && !session.mailroom.isKnown(link.exchange.identity)))
        { end(link) }
        // The tags are for those who may know now.
        tokenMade = .distantPast
        settlePresence()
    }

    // MARK: - For the screen

    /// Runs on the engine's queue, with the gate asked before and after.
    ///
    /// - Parameter isKept: `body` has asked it itself before it kept anything, and gives back no words. What
    ///   it did is so, also when the lock came on right after.
    private func perform<T: Sendable>(isKept: Bool = false, _ body: @escaping (Session) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let session = self.open() else {
                    let trouble = self?.status.trouble
                    return continuation.resume(throwing: self?.gate.isLocked != false ? YapMesh.Failure.locked
                        : self?.isSuspended == true ? .closed : trouble == .notYours ? .notYours : trouble == .unreadable ? .unreadable : .noIdentity)
                }
                let result = Result { try body(session) }
                guard !self.gate.isLocked else {
                    self.shut()
                    return isKept ? continuation.resume(with: result) : continuation.resume(throwing: YapMesh.Failure.locked)
                }
                continuation.resume(with: result)
            }
        }
    }

    /// Something that is kept before this returns, and on its way when somebody is near.
    private func keep<T: Sendable>(_ body: @escaping (Session) throws -> T) async throws -> T {
        try await perform(isKept: true) { [weak self] session in
            guard let self else { throw YapMesh.Failure.closed }
            let value = try body(session)
            self.followGroups(session)
            self.pumpSoon()
            self.changed?()
            return value
        }
    }

    /// The id of the message.
    @discardableResult
    public func send(_ text: String, to address: YapMeshAddress, replyTo: Data? = nil) async throws -> Data {
        try await keep { try $0.mailroom.send(text, to: address.identity, replyTo: replyTo) }
    }

    @discardableResult
    public func send(_ text: String, to contact: YapperCard, replyTo: Data? = nil) async throws -> Data {
        try await send(text, to: .person(contact), replyTo: replyTo)
    }

    private static func attachment(_ outgoing: YapMeshOutgoing, _ bytes: Int, id: Data, key: Data, digest: Data, _ keys: YapperMeshKeys) -> YapMeshAttachment {
        var attachment = YapMeshAttachment(
            id: id, kind: outgoing.kind, mime: outgoing.mime, bytes: bytes, digest: digest, key: key,
            width: outgoing.width, height: outgoing.height, duration: outgoing.duration, thumbnail: outgoing.thumbnail,
            waveform: outgoing.waveform, transcript: outgoing.transcript,
            attribution: .init(
                owner: keys.card.identityKey, source: outgoing.source, time: outgoing.time, device: keys.certificate.kind,
                title: outgoing.title, start: outgoing.start, end: outgoing.end, voices: outgoing.voices, names: outgoing.names),
            expires: outgoing.expires)
        attachment.maySave = outgoing.maySave
        attachment.name = YapMeshWords.fileName(outgoing.name)
        attachment.headBytes = min(outgoing.headBytes, bytes)
        return attachment
    }

    /// The file is sealed first, and is only on the disk as it travels. One at a URL is read and sealed piece by piece,
    /// however long it is, with the lock asked before each.
    ///
    /// - Parameter progress: how much of it is ready. On any thread.
    @discardableResult
    public func send(
        _ outgoing: YapMeshOutgoing, to address: YapMeshAddress, replyTo: Data? = nil, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Data {
        if outgoing.url != nil || outgoing.kind.isLater {
            let sent = try await host(outgoing, to: [address], replyTo: replyTo, progress)
            guard let id = sent[address.key] else { throw YapMesh.Failure.gone }
            return id
        }
        return try await keep { [weak self] session in
            guard outgoing.file.count <= YapMeshAttachment.maxBytes else { throw YapMesh.Failure.tooLarge }
            let id = YapMesh.randomBytes(16), key = YapMesh.randomBytes(YapMesh.keyBytes)
            let sealed = try YapMeshBlob.seal(outgoing.file, id: id, key: key)
            let attachment = Self.attachment(outgoing, outgoing.file.count, id: id, key: key, digest: sealed.digest, session.mailroom.keys)
            let message = try session.mailroom.send(
                attachment, sealed.pieces, caption: outgoing.caption, to: address.identity, replyTo: replyTo)
            self?.watchExpiry()
            return message
        }
    }

    @discardableResult
    public func send(_ outgoing: YapMeshOutgoing, to contact: YapperCard, replyTo: Data? = nil) async throws -> Data {
        try await send(outgoing, to: .person(contact), replyTo: replyTo)
    }

    /// The same to each of them, in a message of its own. A large file is sealed once, and lies here once.
    ///
    /// - Returns: the ids of the messages, by `YapMeshAddress.key`. Whoever is not among them did not get it.
    @discardableResult
    public func send(
        _ outgoing: YapMeshOutgoing, toEach addresses: [YapMeshAddress], progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [String: Data] {
        if outgoing.url != nil || outgoing.kind.isLater { return try await host(outgoing, to: addresses, replyTo: nil, progress) }
        var sent: [String: Data] = [:], problem: Error?
        for address in addresses {
            do { sent[address.key] = try await send(outgoing, to: address) } catch {
                if error as? YapMesh.Failure == .locked { throw error }
                problem = error
            }
        }
        if sent.isEmpty, let problem { throw problem }
        return sent
    }

    private func host(
        _ outgoing: YapMeshOutgoing, to addresses: [YapMeshAddress], replyTo: Data?, _ progress: (@Sendable (Double) -> Void)?
    ) async throws -> [String: Data] {
        let id = YapMesh.randomBytes(16), key = YapMesh.randomBytes(YapMesh.keyBytes)
        let file = try outgoing.url.map { try FileHandle(forReadingFrom: $0) }
        defer { try? file?.close() }
        let bytes = try file.map { file -> Int in
            let end = try file.seekToEnd()
            try file.seek(toOffset: 0)
            guard end / UInt64(YapMeshBlob.maxPiece) < UInt64(UInt32.max) else { throw YapMesh.Failure.tooLarge }
            return Int(end)
        } ?? outgoing.file.count
        // Sent as what it is, whichever pieces it goes in.
        var shape = Self.attachmentShape(outgoing, bytes, id: id, key: key)
        guard bytes > 0 else { throw YapMesh.Failure.empty }
        let count = shape.pieces, size = shape.pieceBytes, isLarge = shape.isLarge
        try await perform { try $0.mailroom.checkRoom(for: Int64(bytes)) }
        var hash = SHA256()
        do {
            for index in 0..<count {
                try Task.checkCancellation()
                let length = min(size, bytes - index * size)
                // Nothing of one piece is left in memory when the next one is read.
                let sealed = try autoreleasepool {
                    let plain = try file.map { try $0.read(upToCount: length) ?? Data() } ?? outgoing.file.subdata(
                        in: outgoing.file.startIndex + index * size..<outgoing.file.startIndex + index * size + length)
                    // Somebody else wrote into it meanwhile.
                    guard plain.count == length else { throw YapMesh.Failure.gone }
                    return try YapMeshBlob.seal(plain, index, of: count, id: id, key: key)
                }
                hash.update(data: isLarge ? sealed.suffix(16) : sealed)
                try await perform { try $0.store.blobs.write(sealed, index, id, pieceBytes: size, isLast: index == count - 1) }
                progress?(Double(index + 1) / Double(count))
            }
            shape.digest = Data(hash.finalize())
            let digest = shape.digest
            var sent: [String: Data] = [:], problem: Error?
            for (index, address) in addresses.enumerated() {
                do {
                    sent[address.key] = try await keep { [weak self] session in
                        let attachment = Self.attachment(outgoing, bytes, id: id, key: key, digest: digest, session.mailroom.keys)
                        let message = try session.mailroom.send(
                            hosted: attachment, caption: outgoing.caption, to: address.identity, replyTo: replyTo, isLast: index == addresses.count - 1)
                        self?.watchExpiry()
                        return message
                    }
                } catch {
                    if error as? YapMesh.Failure == .locked { throw error }
                    problem = error
                }
            }
            if problem != nil { queue.async { [weak self] in self?.session?.store.blobs.remove(id) } }
            if sent.isEmpty, let problem { throw problem }
            return sent
        } catch {
            // Under the lock it is swept away as soon as the store is opened again.
            queue.async { [weak self] in self?.session?.store.blobs.remove(id) }
            throw error
        }
    }

    private static func attachmentShape(_ outgoing: YapMeshOutgoing, _ bytes: Int, id: Data, key: Data) -> YapMeshAttachment {
        YapMeshAttachment(
            id: id, kind: outgoing.kind, mime: outgoing.mime, bytes: bytes, digest: Data(count: 32), key: key,
            attribution: .init(owner: Data(count: 32), source: outgoing.source, time: outgoing.time, device: .iPhone))
    }

    private static func chat(_ session: Session, _ address: YapMeshAddress) -> Data {
        switch address {
        case .person(let card): return YapMesh.conversation(session.mailroom.keys.card.identityKey, card.identityKey)
        case .group(let id): return id
        }
    }

    /// The last ones, the oldest first.
    public func messages(in address: YapMeshAddress, limit: Int = 60) async throws -> [YapMeshMessage] {
        try await perform { session in
            try session.mailroom.expire()
            return try session.store.messages(Self.chat(session, address), me: session.mailroom.keys.card.identityKey, limit: limit)
        }
    }

    public func messages(with contact: YapperCard, limit: Int = 60) async throws -> [YapMeshMessage] {
        try await messages(in: .person(contact), limit: limit)
    }

    /// Only those with something in them that can still be opened.
    public func media(in address: YapMeshAddress, limit: Int = 300) async throws -> [YapMeshMessage] {
        try await perform { session in
            try session.mailroom.expire()
            return try session.store.messages(
                Self.chat(session, address), me: session.mailroom.keys.card.identityKey, limit: limit, onlyMedia: true)
        }
    }

    public func media(with contact: YapperCard, limit: Int = 300) async throws -> [YapMeshMessage] {
        try await media(in: .person(contact), limit: limit)
    }

    // MARK: Groups

    public func makeGroup(_ name: String, with members: [YapperCard]) async throws -> Data {
        try await keep { try $0.mailroom.makeGroup(name, with: members.map(\.identityKey)) }
    }

    /// The next epoch: who is new reads from there on, or everything when `sharesHistory`.
    public func changeGroup(
        _ group: Data, name: String? = nil, adding: [YapperCard] = [], sharesHistory: Bool = false, removing: [YapperCard] = []
    ) async throws {
        try await keep {
            try $0.mailroom.changeGroup(
                group, name: name, adding: adding.map(\.identityKey), sharesHistory: sharesHistory, removing: removing.map(\.identityKey))
        }
    }

    public func joinGroup(_ group: Data) async throws { try await keep { try $0.mailroom.joinGroup(group) } }
    public func leaveGroup(_ group: Data) async throws { try await keep { try $0.mailroom.leaveGroup(group) } }

    // MARK: Screenshots

    /// Whether they are allowed there. Whoever gets no answer goes by no.
    public func allowsScreenshots(in address: YapMeshAddress) async throws -> (allowed: Bool, mine: Bool) {
        try await perform { try $0.store.screenshots(Self.chat($0, address)) }
    }

    public func allowScreenshots(_ isAllowed: Bool, in address: YapMeshAddress) async throws {
        try await keep { try $0.mailroom.allowScreenshots(isAllowed, in: Self.chat($0, address), with: address.card) }
    }

    /// Everybody in the chat is told, signed by this device.
    public func tellOfScreenshot(in address: YapMeshAddress) async throws {
        try await keep { try $0.mailroom.tellOfScreenshot(in: Self.chat($0, address)) }
    }

    public func conversations() async throws -> [YapMeshConversation] {
        try await perform { session in
            try session.mailroom.expire()
            return try session.store.conversations(me: session.mailroom.keys.card.identityKey)
        }
    }

    public func devices(of contact: YapperCard) async throws -> [YapMeshDevice] {
        try await perform { try $0.store.deviceList(of: contact.identityKey) }
    }

    /// In memory. Whoever asked lets go of it when Privacy Lock goes on.
    public func file(of message: Data) async throws -> Data { try await perform { try $0.mailroom.file(of: message) } }

    /// The beginning of a file: the words of a meeting whose sound is still on its way.
    public func head(of message: Data) async throws -> Data { try await perform { try $0.mailroom.head(of: message) } }

    /// Opens a file of any size into `url`, piece by piece. Removed again when it did not come to its end, as when
    /// Privacy Lock goes on.
    public func open(_ message: Data, into url: URL) async throws {
        let attachment = try await perform { try $0.mailroom.opening(message) }
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtectionUnlessOpen)
        #endif
        try await perform { try $0.mailroom.checkRoom(for: Int64(attachment.bytes)) }
        try Data().write(to: url, options: options)
        do {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            for index in 0..<attachment.pieces {
                try Task.checkCancellation()
                let piece = try await perform { try $0.mailroom.piece(index, of: message, attachment) }
                try autoreleasepool { try file.write(contentsOf: piece) }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Fetches a file that is not fetched by itself, now or once its sender is near.
    public func fetch(_ message: Data) async throws { try await keep { try $0.mailroom.want(message) } }
    /// What is here of it stays.
    public func pause(_ message: Data) async throws { try await keep { try $0.mailroom.pause(message) } }
    public func letGo(of message: Data) async throws { try await keep { try $0.mailroom.letGo(message) } }
    public func markPlayed(_ message: Data) async throws { try await keep { try $0.mailroom.markPlayed(message) } }

    public func edit(_ message: Data, _ text: String) async throws { try await keep { try $0.mailroom.edit(message, text) } }
    /// For everybody. Of something other than text it is Take Back.
    public func delete(_ message: Data) async throws { try await keep { try $0.mailroom.delete(message) } }
    /// Only on one's own devices.
    public func hide(_ message: Data) async throws { try await keep { try $0.mailroom.hide(message) } }
    /// Nil takes it back.
    public func react(_ message: Data, _ emoji: String?) async throws { try await keep { try $0.mailroom.react(message, emoji) } }

    /// The transcript of something of one's own goes to whoever has it. Any other stays here.
    public func add(_ transcript: YapMeshAttachment.Transcript, to message: YapMeshMessage) async throws {
        try await keep {
            message.isMine ? try $0.mailroom.add(transcript, to: message.id) : try $0.mailroom.keep(transcript, of: message.id)
        }
    }

    public func markRead(_ contact: YapperCard) async throws { try await markRead(.person(contact)) }
    public func markRead(_ address: YapMeshAddress) async throws {
        try await keep { session in
            let chat = Self.chat(session, address)
            if try session.store.chat(chat) != nil { try session.mailroom.markRead(chat) }
        }
    }

    public func setPinned(_ chat: Data, _ isPinned: Bool) async throws { try await keep { try $0.mailroom.setPinned(chat, isPinned) } }
    public func setMuted(_ chat: Data, _ isMuted: Bool) async throws { try await keep { try $0.mailroom.setMuted(chat, isMuted) } }
    /// Everything in it, on one's own devices.
    public func clear(_ chat: Data) async throws { try await keep { try $0.mailroom.clear(chat) } }

    public func draft(for contact: YapperCard) async throws -> String { try await draft(for: .person(contact)) }
    public func draft(for address: YapMeshAddress) async throws -> String {
        try await perform { try $0.mailroom.draft(Self.chat($0, address)) }
    }

    public func keepDraft(_ text: String, for contact: YapperCard, isDone: Bool = false) async throws {
        try await keepDraft(text, for: .person(contact), isDone: isDone)
    }

    /// - Parameter isDone: the person has left the chat, and their other devices get it.
    public func keepDraft(_ text: String, for address: YapMeshAddress, isDone: Bool = false) async throws {
        try await perform(isKept: true) { [weak self] session in
            let chat = Self.chat(session, address)
            if try session.mailroom.draft(chat) != text { try session.mailroom.keepDraft(text, in: chat) }
            guard isDone else { return }
            try session.mailroom.tellDraft(chat)
            self?.pumpSoon()
            self?.changed?()
        }
    }

    /// Only over a link that is up, never kept and never carried.
    public func tell(_ live: YapMeshLive, to contact: YapperCard) {
        queue.async { [weak self] in
            guard let self, let session = self.mayLink() else { return }
            let now = self.now()
            for link in session.links.values where link.exchange.identity == contact.identityKey {
                guard link.told.live != live || abs(now.timeIntervalSince(link.told.at)) >= Self.livePace,
                      live != .nothing || link.told.live != .nothing else { continue }
                link.told = (live, now)
                self.send(.live(live), link)
            }
        }
    }

    /// Takes another device of one's own off the list. Nobody seals to it or listens to it after that.
    public func removeDevice(_ device: Data) async throws {
        try await perform { [weak self] session in
            try session.mailroom.removeDevice(device)
            self?.dropRemoved(session)
            self?.pumpSoon()
        }
    }

    /// Deletes every chat on this device, and the key of the file. For chats that are those of a Yapper ID
    /// this device had before, which nothing here can go on with.
    public func erase() throws {
        try queue.sync {
            guard !gate.isLocked else { throw YapMesh.Failure.locked }
            shut()
            try folder.remove()
            try secrets.remove(YapMeshStore.keyAccount)
        }
        refresh()
    }

    /// For tests.
    struct Holdings: Equatable {
        var isOpen, hasTimer, isRunning: Bool
        var links, strangers: Int
        var dials = 0
    }

    var holdings: Holdings {
        queue.sync {
            Holdings(
                isOpen: session != nil, hasTimer: timer != nil, isRunning: isRunning, links: (session?.links.count ?? 0) + leaving.count,
                strangers: strangers.count, dials: dials.count)
        }
    }
}
