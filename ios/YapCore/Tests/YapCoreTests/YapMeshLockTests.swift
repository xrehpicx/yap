import XCTest
@testable import YapCore
@testable import YapMesh

/// Privacy Lock. When it is on, nothing of Chats is running, open or in memory.
final class YapMeshLockTests: XCTestCase {
    private struct Two {
        let ada, ben: YapMeshBench.Person
        let a, b: YapMeshBench.Yap
        let transport: YapMeshLoopbackTransport
    }

    private func two() throws -> Two {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let transport = YapMeshLoopbackTransport(room: room)
        return Two(
            ada: ada, ben: ben, a: try .init(self, ada, [ben], transport),
            b: try .init(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac), transport: transport)
    }

    private func linked() async throws -> Two {
        let two = try two()
        two.a.engine.unlock()
        two.b.engine.unlock()
        await eventually("linked") { !two.a.status.linked.isEmpty && !two.b.status.linked.isEmpty }
        return two
    }

    private let nothing = YapMeshEngine.Holdings(isOpen: false, hasTimer: false, isRunning: false, links: 0, strangers: 0)

    /// Of the files of the store that this process has open.
    private func openFiles(in folder: URL) -> Int {
        guard let real = realpath(folder.path, nil) else { return 0 }
        defer { free(real) }
        let prefix = String(cString: real)
        return (0..<1_024).filter { descriptor in
            var path = [CChar](repeating: 0, count: Int(PATH_MAX))
            return fcntl(Int32(descriptor), F_GETPATH, &path) == 0 && String(cString: path).hasPrefix(prefix)
        }.count
    }

    private func assertLocked(_ body: () async throws -> some Any, _ what: String = "") async {
        do {
            _ = try await body()
            XCTFail("answered under lock \(what)")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .locked, what) }
    }

    func testTheGateIsShutUntilItIsSaidAndWhateverIsSavedLocks() {
        let saved = YapMeshBench.Flag(false), gate = YapMeshGate { saved.isOn }
        XCTAssertTrue(gate.isLocked, "nobody has said anything yet")
        gate.say(false)
        XCTAssertFalse(gate.isLocked)
        saved.isOn = true
        XCTAssertTrue(gate.isLocked)
        var ran = false
        XCTAssertNil(gate.whileOpen { ran = true })
        XCTAssertFalse(ran)
        saved.isOn = false
        XCTAssertEqual(gate.whileOpen { 7 }, 7)
        XCTAssertNil(gate.whileOpen { saved.isOn = true }, "it came on meanwhile")
    }

    func testASettingsFileThatCannotBeReadIsLocked() throws {
        let folder = YapMeshBench.folder(self), name = "yap-mesh-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let gate = YapMeshGate { store.loadPrivacyLockEnabled() }
        gate.say(false)
        store.saveSettings(YapSettings())
        XCTAssertFalse(gate.isLocked)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("settings") && $0.hasSuffix(".json") }
        XCTAssertFalse(files.isEmpty)
        for file in files { try Data("not settings".utf8).write(to: folder.appendingPathComponent(file)) }
        XCTAssertTrue(gate.isLocked)
    }

    func testWhatIsSavedOfGhostModeAndCannotBeReadIsUnknown() throws {
        let folder = YapMeshBench.folder(self), name = "yap-mesh-\(UUID().uuidString)", now = Date()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        XCTAssertEqual(store.ghostModeIfKnown(at: now), false)
        store.saveGhostState(YapGhostState(active: true, expiresAt: now + 60))
        XCTAssertEqual(store.ghostModeIfKnown(at: now), true)
        XCTAssertEqual(store.ghostModeIfKnown(at: now + 61), false)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.lowercased().contains("ghost") })
        try Data("?".utf8).write(to: folder.appendingPathComponent(file))
        XCTAssertNil(store.ghostModeIfKnown(at: now))
    }

    func testNothingIsLeftWhenTheLockGoesOn() async throws {
        let two = try await linked()
        try await two.a.engine.send("before", to: two.ben.card)
        try await eventually("it arrives") { try await two.b.texts(two.ada) == ["before"] }
        XCTAssertGreaterThan(openFiles(in: two.a.folder), 0)
        two.a.isSavedLocked.isOn = true
        two.a.engine.lock()
        XCTAssertEqual(two.a.engine.holdings, nothing)
        XCTAssertEqual(openFiles(in: two.a.folder), 0)
        XCTAssertFalse(two.transport.isRunning)
        XCTAssertEqual(two.a.status, YapMeshStatus())
        XCTAssertThrowsError(try two.transport.connect())
        await assertLocked { try await two.a.engine.send("x", to: two.ben.card) }
        await assertLocked { try await two.a.messages(two.ben) }
        await assertLocked { try await two.a.engine.conversations() }
        XCTAssertThrowsError(try two.a.engine.erase())
        await eventually("the other side sees it go") { two.b.status.linked.isEmpty }
        // What is written to it waits where it was written.
        try await two.b.engine.send("while locked", to: two.ada.card)
        two.a.engine.refresh()
        two.a.engine.tickNow()
        XCTAssertEqual(two.a.engine.holdings, nothing)
        two.a.isSavedLocked.isOn = false
        two.a.engine.unlock()
        try await eventually("it arrives after that") { try await two.a.texts(two.ben) == ["before", "while locked"] }
    }

    /// The app is in the background, and a page that is late still asks for its messages.
    func testNothingOpensWhileTheAppIsPutAway() async throws {
        let two = try await linked()
        two.a.engine.suspend()
        XCTAssertEqual(two.a.engine.holdings, nothing)
        do {
            _ = try await two.a.messages(two.ben)
            XCTFail("opened in the background")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .closed) }
        two.a.engine.refresh()
        two.a.engine.unlock()
        XCTAssertEqual(two.a.engine.holdings, nothing)
        XCTAssertEqual(openFiles(in: two.a.folder), 0)
        two.a.engine.resume()
        await eventually("linked again") { !two.a.status.linked.isEmpty }
    }

    /// The narrow way into the vault: shut under lock, and only for what Chats signs.
    func testTheVaultGivesTheKeysOfThisDeviceAndNotUnderLock() throws {
        let locked = YapMeshBench.Flag(false), secrets = YapperMemorySecrets(), folder = YapMeshBench.folder(self)
        let vault = YapperVault(secrets: secrets, file: YapperFile(directory: folder), kind: .iPhone, isLocked: { locked.isOn })
        XCTAssertThrowsError(try vault.meshKeys()) { XCTAssertEqual($0 as? YapperVault.Failure, .noIdentity) }
        try vault.create(name: "Ada")
        let keys = try vault.meshKeys()
        XCTAssertEqual(keys.certificate, try vault.snapshot().certificate)
        XCTAssertEqual(try vault.meshKeys().deviceID, keys.deviceID)
        XCTAssertNoThrow(try keys.sign(Data([1]), for: "mesh-op"))
        for purpose in ["card", "device-cert", "moved-from"] {
            XCTAssertThrowsError(try keys.sign(Data([1]), for: purpose))
            XCTAssertThrowsError(try keys.signAsIdentity(Data([1]), for: purpose))
        }
        locked.isOn = true
        XCTAssertThrowsError(try vault.meshKeys()) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) }
        locked.isOn = false
        // The Keychain lost the keys of the device, and not the person.
        try secrets.remove("device")
        let new = try vault.meshKeys()
        XCTAssertNotEqual(new.deviceID, keys.deviceID)
        XCTAssertEqual(new.card, keys.card)
        XCTAssertNoThrow(try new.certificate.verify(identityKey: new.card.identityKey))
        XCTAssertEqual(try vault.meshKeys().certificate, new.certificate)
    }

    /// The app thinks that it is open, and what is saved says that it is not.
    func testASavedLockIsEnough() async throws {
        let two = try await linked()
        two.a.isSavedLocked.isOn = true
        await assertLocked { try await two.a.engine.send("x", to: two.ben.card) }
        XCTAssertEqual(two.a.engine.holdings, nothing)
        two.a.engine.unlock()
        two.a.engine.refresh()
        XCTAssertEqual(two.a.engine.holdings, nothing)
        XCTAssertEqual(openFiles(in: two.a.folder), 0)
    }

    /// The lock comes on while an envelope is on its way in: nobody has told the engine.
    func testAnEnvelopeThatComesUnderLockIsNotOpened() async throws {
        let two = try await linked()
        two.a.isSavedLocked.isOn = true
        try await two.b.engine.send("not now", to: two.ada.card)
        await eventually("everything stops") { two.a.engine.holdings == self.nothing }
        XCTAssertEqual(openFiles(in: two.a.folder), 0)
        let state = try await two.b.messages(two.ada)[0].state
        XCTAssertEqual(state, .waiting(on: .here))
        two.a.isSavedLocked.isOn = false
        two.a.engine.unlock()
        try await eventually("it arrives after that") { try await two.a.texts(two.ben) == ["not now"] }
    }

    func testALockDuringAHandshakeEndsIt() async throws {
        let two = try two()
        two.a.engine.unlock()
        await eventually("shown") { two.transport.isRunning }
        // Ben's first message is right, and then the lock comes on.
        let shown = try XCTUnwrap(two.transport.shown)
        let secret = YapMeshCandidate(identityKey: two.ada.card.identityKey, shared: try two.b.keys.pairKey(with: two.ada.card))
        let roster = try YapMeshRoster(
            entries: [.init(certificate: two.b.keys.certificate, state: .inUse, since: 1)], revision: 1, keys: two.b.keys)
        func handshake() -> YapMeshHandshake {
            YapMeshHandshake(
                keys: two.b.keys,
                hello: YapMeshHello(certificate: two.b.keys.certificate, roster: roster, cardRevision: 1, token: Data(count: 8), app: "test"),
                now: Date(), isRemoved: { _ in false })
        }
        let channel = try two.transport.connect(), first = handshake()
        try await channel.send(first.dial(secret, token: shown.token))
        let answer = try await channel.receive(atMost: 65_535)
        two.a.isSavedLocked.isOn = true
        try await channel.send(first.finish(answer).message)
        await eventually("nothing came of it") { two.a.engine.holdings == self.nothing }
        XCTAssertTrue(two.a.status.linked.isEmpty)

        // And before the first message: no answer at all.
        two.a.isSavedLocked.isOn = false
        two.a.engine.unlock()
        await eventually("shown again") { two.transport.isRunning }
        let next = try two.transport.connect(), token = try XCTUnwrap(two.transport.shown).token
        two.a.isSavedLocked.isOn = true
        do {
            try await next.send(handshake().dial(secret, token: token))
            _ = try await next.receive(atMost: 65_535)
            XCTFail("answered under lock")
        } catch {}
    }

    /// Locked and unlocked while both write, as fast as it goes.
    func testTheLockMayComeAtAnyMoment() async throws {
        let two = try await linked()
        let writing = Task {
            var sent = 0
            for number in 0..<60 {
                do {
                    try await two.a.engine.send("a\(number)", to: two.ben.card)
                    sent += 1
                } catch { XCTAssertEqual(error as? YapMesh.Failure, .locked) }
                _ = try? await two.b.engine.send("b\(number)", to: two.ada.card)
            }
            return sent
        }
        for _ in 0..<25 {
            two.a.isSavedLocked.isOn = true
            two.a.engine.lock()
            XCTAssertEqual(two.a.engine.holdings, nothing)
            XCTAssertEqual(openFiles(in: two.a.folder), 0)
            two.a.isSavedLocked.isOn = false
            two.a.engine.unlock()
            try await Task.sleep(nanoseconds: UInt64.random(in: 1...30) * 1_000_000)
        }
        let sent = await writing.value
        let all = try await two.a.texts(two.ben).filter { $0.hasPrefix("a") }.count
        XCTAssertEqual(all, sent, "what was refused under lock was not kept, and what was not refused was")
        try await eventually("everything that was written arrives", within: 60) {
            let mine = try await two.a.texts(two.ben), theirs = try await two.b.texts(two.ada)
            return mine.count == sent + 60 && mine == theirs
        }
    }

    /// It comes on after an op was made, or an envelope opened, and before that is kept.
    func testTheGateIsAskedLastBeforeAnythingIsKept() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        a.room.isLocked = { true }
        XCTAssertMeshFailure(.locked, try a.say("no", to: ben))
        XCTAssertEqual(try a.count("SELECT COUNT(*) FROM ops"), 0)
        XCTAssertEqual(try a.count("SELECT COUNT(*) FROM sessions"), 0)
        a.room.isLocked = { false }
        try a.say("yes", to: ben)
        b.room.isLocked = { true }
        XCTAssertMeshFailure(.locked, try YapMeshBench.meet(a, b))
        XCTAssertEqual(try b.count("SELECT COUNT(*) FROM ops"), 0)
        XCTAssertEqual(try b.count("SELECT COUNT(*) FROM slips"), 0)
        b.room.isLocked = { false }
        try YapMeshBench.meet(a, b)
        XCTAssertEqual(try b.texts(ada), ["yes"])
    }

    /// Never gets anywhere until it is cancelled.
    private final class StuckTransport: YapMeshTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let sighting: YapMeshSighting
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var counts = (dialled: 0, cancelled: 0)

        init(_ sighting: YapMeshSighting) { self.sighting = sighting }

        var dialled: Int { lock.withLock { counts.dialled } }
        var cancelled: Int { lock.withLock { counts.cancelled } }

        func start(advertising: YapMeshAdvertisement, events: @escaping @Sendable (YapMeshTransportEvent) -> Void) {
            events(.sighted([sighting]))
        }

        /// Ends nothing by itself: the engine has to.
        func stop() {}

        func dial(_ sighting: YapMeshSighting) async throws -> YapMeshChannel {
            lock.withLock { counts.dialled += 1 }
            await withTaskCancellationHandler {
                await withCheckedContinuation { one in
                    let isOver = lock.withLock { () -> Bool in
                        if counts.cancelled >= counts.dialled { return true }
                        waiting.append(one)
                        return false
                    }
                    if isOver { one.resume() }
                }
            } onCancel: {
                let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    counts.cancelled += 1
                    defer { waiting = [] }
                    return waiting
                }
                all.forEach { $0.resume() }
            }
            // As one that connected in that very moment.
            return YapMeshLoopbackChannel.pair().0
        }
    }

    /// Ada sees Ben, and it is for her to dial: his token comes after every one that she may have.
    private func stuck(_ ada: YapMeshBench.Person, _ ben: YapMeshBench.Person, _ now: Date) throws -> (YapMeshBench.Yap, StuckTransport) {
        let keys = try ben.keys(.mac, now: now), token = Data(repeating: 0xFF, count: YapMeshHello.tokenBytes)
        let transport = StuckTransport(YapMeshSighting(id: "ben", advertisement: YapMeshAdvertisement(
            token: token, ownTag: keys.ownDeviceTag(token: token, now: now), tags: try keys.tags(for: [ada.card], token: token, now: now))))
        return (try YapMeshBench.Yap(self, ada, [ben], transport), transport)
    }

    /// Somebody who has left does not answer, and nothing says so.
    func testDiallingDoesNotGoOnForEver() async throws {
        let (a, transport) = try stuck(.init("Ada"), .init("Ben"), Date())
        a.engine.unlock()
        await eventually("dialled") { a.engine.holdings.dials == 1 }
        await eventually("given up", within: 15) { transport.cancelled == 1 && a.engine.holdings.dials == 0 }
        XCTAssertTrue(a.engine.holdings.isRunning)
    }

    /// Neither the dialling nor the secret it is for outlives the lock, or anything else that silences Chats.
    func testALockEndsWhatIsBeingDialled() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), now = Date()
        let (a, transport) = try stuck(ada, ben, now)
        a.engine.unlock()
        await eventually("dialled") { transport.dialled == 1 }
        XCTAssertEqual(a.engine.holdings.dials, 1)
        XCTAssertEqual(transport.cancelled, 0)
        a.engine.lock()
        XCTAssertEqual(transport.cancelled, 1, "by the time that this returns")
        XCTAssertEqual(a.engine.holdings, nothing)

        // What ended late says nothing about the next one, which begins at once.
        a.engine.unlock()
        await eventually("dialled again") { transport.dialled == 2 }
        XCTAssertEqual(a.engine.holdings.dials, 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(a.engine.holdings.dials, 1)
        XCTAssertEqual(transport.dialled, 2)
        a.conditions.set { $0.isGhostModeOn = true }
        a.engine.refresh()
        XCTAssertEqual(transport.cancelled, 2)
        XCTAssertEqual(a.engine.holdings.dials, 0)
        XCTAssertEqual(a.engine.holdings.strangers, 0)
        XCTAssertEqual(a.engine.holdings.links, 0)
    }
}
