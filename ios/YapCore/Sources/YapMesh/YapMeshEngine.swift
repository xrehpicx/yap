import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Who this device is and whom it knows, as long as Privacy Lock is off.
public struct YapMeshPeople: Sendable, YapperSecret {
    public var keys: YapperMeshKeys
    public var contacts: [YapperCard]

    public init(keys: YapperMeshKeys, contacts: [YapperCard]) {
        self.keys = keys
        self.contacts = contacts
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

    /// All that there is while the store is open. Only touched on the queue, as is `Link`.
    private final class Session: @unchecked Sendable {
        let store: YapMeshStore
        let mailroom: YapMeshMailroom
        var contacts: [YapperCard]
        var candidates: [YapMeshCandidate]
        var links: [Data: Link] = [:]

        init(store: YapMeshStore, mailroom: YapMeshMailroom, people: YapMeshPeople) {
            self.store = store
            self.mailroom = mailroom
            contacts = people.contacts
            candidates = Self.candidates(people)
        }

        static func candidates(_ people: YapMeshPeople) -> [YapMeshCandidate] {
            [YapMeshCandidate(identityKey: people.keys.card.identityKey, shared: people.keys.ownDevicesKey())]
                + people.contacts.compactMap { card in
                    (try? people.keys.pairKey(with: card)).map { YapMeshCandidate(identityKey: card.identityKey, shared: $0) }
                }
        }
    }

    private final class Link: @unchecked Sendable {
        let channel: YapMeshChannel
        let exchange: YapMeshExchange
        var cipher: YapMeshLinkCipher
        /// The device that dialled.
        let dialler: Data
        var token: Data
        let outbox: AsyncStream<Data>.Continuation
        var tasks: [Task<Void, Never>] = []

        init(channel: YapMeshChannel, exchange: YapMeshExchange, cipher: YapMeshLinkCipher, dialler: Data, token: Data,
             outbox: AsyncStream<Data>.Continuation) {
            self.channel = channel
            self.exchange = exchange
            self.cipher = cipher
            self.dialler = dialler
            self.token = token
            self.outbox = outbox
        }

        func end() {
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
    private let queue = DispatchQueue(label: "app.yap.mesh.engine", qos: .userInitiated)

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
        session?.store.close()
    }

    /// `changed`: a chat is not as it was. Both come on a queue of the engine's.
    public func observe(changed: @escaping @Sendable () -> Void, status: @escaping @Sendable (YapMeshStatus) -> Void) {
        queue.sync {
            self.changed = changed
            statusChanged = status
            status(self.status)
        }
    }

    // MARK: - Privacy Lock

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
    /// Going silent is done when this returns.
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
                let mailroom = try YapMeshMailroom(store: store, keys: people.keys, contacts: people.contacts, now: now)
                guard !gate.isLocked else {
                    store.close()
                    shut()
                    return nil
                }
                mailroom.isLocked = { [gate] in gate.isLocked }
                let new = Session(store: store, mailroom: mailroom, people: people)
                session = new
                status.isOpen = true
                status.trouble = nil
                startTimer()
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
        timer?.cancel()
        timer = nil
        if let session {
            // Never much: the log goes into the file by itself every 500 pages.
            session.store.checkpoint()
            session.store.close()
        }
        session = nil
        token = Data()
        lastToken = nil
        usedKeys = []
        isPumping = false
        status = YapMeshStatus()
    }

    /// No transport, no link, and nobody known to be near.
    private func silence() {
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
        session?.links.values.forEach { $0.end() }
        session?.links = [:]
        status.presence = .silent
        status.linked = []
        status.isNetworkUnavailable = false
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
                tags = (try? keys.tags(for: session.contacts, token: token, now: now)) ?? []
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
        guard let card = keys.matches(seen.tags, among: session.contacts, token: seen.token, now: now).first else { return nil }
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
        guard peer.identityKey == session.mailroom.keys.card.identityKey || session.mailroom.isContact(peer.identityKey)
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
            channel: channel, exchange: try session.mailroom.begin(peer, over: channel.kind), cipher: try handshake.cipher(now: now()),
            dialler: dialler, token: peer.hello.token, outbox: outbox)
        session.links[peer.device] = link
        status.linked = Set(session.links.values.map { YapperID.id(of: $0.exchange.identity) })
        link.tasks = [
            Task.detached(priority: .utility) { [weak self, weak link] in
                do { for await message in stream { try await channel.send(message) } } catch {}
                self?.queue.async { [weak self] in if let link { self?.end(link) } }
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
        guard let session, session.links[link.exchange.device] === link else { return }
        session.links[link.exchange.device] = nil
        status.linked = Set(session.links.values.map { YapperID.id(of: $0.exchange.identity) })
        dialAll()
    }

    // MARK: - Over a link

    private func send(_ frame: YapMeshFrame, _ link: Link) {
        do { for message in try link.cipher.seal(frame.data, now: now()) { link.outbox.yield(message) } } catch { end(link) }
    }

    private func receive(_ message: Data, _ link: Link) {
        guard let session = mayLink(), session.links[link.exchange.device] === link else { return link.end() }
        do {
            guard let data = try link.cipher.open(message) else { return }
            let frame = try YapMeshFrame(data: data)
            if case .token(let token) = frame { link.token = token }
            let answer = try session.mailroom.handle(frame, link.exchange)
            // The lock may have come on while this was being opened. Nothing of it is said or shown then.
            guard !gate.isLocked else { return shut() }
            answer.frames.forEach { send($0, link) }
            if case .bye = frame { return end(link) }
            if case .want = frame { pump(link, session) }
            guard answer.hasChanged else { return }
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

    private func tick() {
        guard !gate.isLocked, let session else { return shut() }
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
        guard people.contacts != session.contacts else { return }
        session.contacts = people.contacts
        session.candidates = Session.candidates(people)
        session.mailroom.setContacts(people.contacts)
        for link in session.links.values where !link.exchange.isOwn && !session.mailroom.isContact(link.exchange.identity) { end(link) }
        // The tags are for those who are contacts now.
        tokenMade = .distantPast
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

    /// Kept before this returns, and on its way when somebody is near. The id of the message.
    @discardableResult
    public func send(_ text: String, to contact: YapperCard) async throws -> Data {
        try await perform(isKept: true) { [weak self] session in
            guard let self else { throw YapMesh.Failure.closed }
            let id = try session.mailroom.send(text, to: contact.identityKey)
            self.pumpSoon()
            self.changed?()
            return id
        }
    }

    /// The last ones, the oldest first.
    public func messages(with contact: YapperCard, limit: Int = 60) async throws -> [YapMeshMessage] {
        try await perform { session in
            try session.store.messages(
                YapMesh.conversation(session.mailroom.keys.card.identityKey, contact.identityKey), limit: limit)
        }
    }

    public func conversations() async throws -> [YapMeshConversation] { try await perform { try $0.store.conversations() } }

    public func markRead(_ contact: YapperCard) async throws {
        try await perform { session in
            try session.mailroom.markRead(YapMesh.conversation(session.mailroom.keys.card.identityKey, contact.identityKey))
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
                isOpen: session != nil, hasTimer: timer != nil, isRunning: isRunning, links: session?.links.count ?? 0,
                strangers: strangers.count, dials: dials.count)
        }
    }
}
