import Network
import XCTest
@testable import YapCore
@testable import YapMesh

/// Two devices show each other who they are, and nobody else is told anything.
final class YapMeshLinkTests: XCTestCase {
    private let now = YapMeshBench.start
    private let token = Data([1, 2, 3, 4, 5, 6, 7, 8])

    /// One end of a handshake, without a radio.
    private struct End {
        let person: YapMeshBench.Person
        let keys: YapperMeshKeys
        var roster: YapMeshRoster
        var versions = YapMesh.versions
        var removed: Set<Data> = []

        init(_ person: YapMeshBench.Person, _ keys: YapperMeshKeys) throws {
            self.person = person
            self.keys = keys
            roster = try YapMeshRoster(
                entries: [.init(certificate: keys.certificate, state: .inUse, since: 1)], revision: 1, keys: keys)
        }

        func handshake(_ now: Date) -> YapMeshHandshake {
            YapMeshHandshake(
                keys: keys,
                hello: YapMeshHello(
                    versions: versions, certificate: keys.certificate, roster: roster, cardRevision: 1, token: Data(count: 8), app: "test"),
                now: now, isRemoved: { [removed] in removed.contains($0) })
        }

        func candidate(_ other: YapperCard) throws -> YapMeshCandidate {
            YapMeshCandidate(identityKey: other.identityKey, shared: try keys.pairKey(with: other))
        }
    }

    private func ends() throws -> (End, End) {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        return (try End(ada, ada.keys()), try End(ben, ben.keys(.mac)))
    }

    /// What each side made of the other.
    private func shake(_ a: End, _ b: End) throws -> (dialler: Result<YapMeshPeer, Error>, listener: Result<YapMeshPeer, Error>?) {
        let one = a.handshake(now), other = b.handshake(now)
        let first = try one.dial(a.candidate(b.person.card), token: token)
        XCTAssertEqual(first.count, YapMeshHandshake.firstBytes)
        let answer = try other.answer(first, among: [b.candidate(a.person.card)], tokens: [token], isNew: { _ in true })
        do {
            let (last, peer) = try one.finish(answer)
            return (Result { try peer.get() }, Result { try other.accept(last) })
        } catch { return (.failure(error), nil) }
    }

    private func problem<T>(_ result: Result<T, Error>?) -> YapMeshLinkProblem? {
        if case .failure(let error) = result { return error as? YapMeshLinkProblem } else { return nil }
    }

    func testTwoContactsLink() throws {
        let (a, b) = try ends()
        let result = try shake(a, b)
        XCTAssertEqual(try result.dialler.get().device, b.keys.deviceID)
        XCTAssertEqual(try result.listener?.get().device, a.keys.deviceID)
        XCTAssertEqual(try result.listener?.get().identityKey, a.person.card.identityKey)
    }

    func testAStrangerIsNotAnswered() throws {
        let (a, b) = try ends(), cat = try YapMeshBench.Person("Cat"), stranger = try End(cat, cat.keys())
        let candidates = [try b.candidate(a.person.card)]
        func refuses(_ first: Data, tokens: [Data], isNew: Bool = true, _ what: String) {
            XCTAssertThrowsError(try b.handshake(now).answer(first, among: candidates, tokens: tokens, isNew: { _ in isNew }), what) {
                XCTAssertEqual($0 as? YapMeshLinkProblem, .stranger, what)
            }
        }
        // Cat has Ben's card, and Ben does not have hers.
        refuses(try stranger.handshake(now).dial(stranger.candidate(b.person.card), token: token), tokens: [token], "not a contact")
        let good = try a.handshake(now).dial(a.candidate(b.person.card), token: token)
        refuses(good, tokens: [Data(count: 8)], "recorded while another token was shown")
        refuses(good, tokens: [token], isNew: false, "played again")
        refuses(good.dropLast(), tokens: [token], "too short")
        refuses(good + [0], tokens: [token], "too long")
        refuses(YapMesh.randomBytes(good.count), tokens: [token], "noise")
        var hinted = YapMesh.randomBytes(good.count)
        hinted.replaceSubrange(0..<4, with: candidates[0].hint(hinted[4..<36].bytes))
        refuses(hinted, tokens: [token], "a hint that fits, and nothing behind it")
        XCTAssertNoThrow(try b.handshake(now).answer(good, among: candidates, tokens: [token], isNew: { _ in true }))
    }

    func testACertificateFromAnotherIdentityIsRefused() throws {
        // Whoever has the secret of the two, but not Ben's identity key.
        let (a, b) = try ends(), mallory = try YapMeshBench.Person("Mallory")
        let device = YapperDeviceKeys()
        let certificate = try device.certificate(kind: .mac, signedBy: mallory.root, now: now)
        var fake = b
        fake.roster = try YapMeshRoster(
            entries: [.init(certificate: certificate, state: .inUse, since: 1)], revision: 1, keys: mallory.keys(device: device))
        let one = a.handshake(now)
        let other = YapMeshHandshake(
            keys: b.keys,
            hello: YapMeshHello(certificate: certificate, roster: fake.roster, cardRevision: 1, token: Data(count: 8), app: "test"),
            now: now, isRemoved: { _ in false })
        let answer = try other.answer(
            one.dial(a.candidate(b.person.card), token: token), among: [b.candidate(a.person.card)], tokens: [token], isNew: { _ in true })
        XCTAssertThrowsError(try one.finish(answer)) { XCTAssertEqual($0 as? YapMeshLinkProblem, .wrongIdentity) }
    }

    func testTheKeyOfTheLinkHasToBeTheOneInTheCertificate() throws {
        let (a, b) = try ends(), other = try b.person.keys(.mac)
        let one = a.handshake(now)
        // Another device of Ben's, which shows this one's certificate.
        let listener = YapMeshHandshake(
            keys: other,
            hello: YapMeshHello(certificate: b.keys.certificate, roster: b.roster, cardRevision: 1, token: Data(count: 8), app: "test"),
            now: now, isRemoved: { _ in false })
        let answer = try listener.answer(
            one.dial(a.candidate(b.person.card), token: token), among: [b.candidate(a.person.card)], tokens: [token], isNew: { _ in true })
        XCTAssertThrowsError(try one.finish(answer)) { XCTAssertEqual($0 as? YapMeshLinkProblem, .wrongIdentity) }
    }

    func testAnExpiredCertificateIsRefused() throws {
        let (a, b) = try ends()
        let late = try End(b.person, b.person.keys(.mac, now: now - 40 * 86_400, lifetime: 30 * 86_400))
        XCTAssertEqual(problem(try shake(a, late).dialler), .expired)
        let result = try shake(late, a)
        XCTAssertEqual(problem(result.listener), .expired)
    }

    func testARemovedDeviceIsRefused() throws {
        var (a, b) = try ends()
        a.removed = [b.keys.deviceID]
        XCTAssertEqual(problem(try shake(a, b).dialler), .removed)
        XCTAssertEqual(problem(try shake(b, a).listener), .removed)
        a.removed = []
        // Its own list says so.
        let other = try b.person.keys()
        b.roster = try YapMeshRoster(
            entries: [.init(certificate: b.keys.certificate, state: .removed, since: 1), .init(certificate: other.certificate, state: .inUse, since: 1)],
            revision: 2, keys: b.keys)
        XCTAssertEqual(problem(try shake(a, b).dialler), .removed)
    }

    func testWithoutACommonVersionBothSidesKnowAndNothingIsSent() throws {
        var (a, b) = try ends()
        b.versions = 3...4
        let result = try shake(a, b)
        XCTAssertEqual(problem(result.dialler), .versions)
        XCTAssertEqual(problem(result.listener), .versions)
        b.versions = 1...3
        XCTAssertNil(problem(try shake(a, b).dialler))
    }

    // MARK: After the handshake

    func testALinkSealsLongFramesAndChangesItsKeys() throws {
        let (a, b) = try ends()
        let one = a.handshake(now), other = b.handshake(now)
        let answer = try other.answer(
            one.dial(a.candidate(b.person.card), token: token), among: [b.candidate(a.person.card)], tokens: [token], isNew: { _ in true })
        _ = try other.accept(one.finish(answer).message)
        var mine = try one.cipher(now: now), theirs = try other.cipher(now: now)
        let long = YapMesh.randomBytes(150_000)
        for minutes in [0, 1, 16, 17, 40] {
            let messages = try mine.seal(long, now: now + Double(minutes) * 60)
            XCTAssertEqual(messages.count, 3)
            XCTAssertTrue(messages.allSatisfy { $0.count <= 65_535 })
            XCTAssertNil(try theirs.open(messages[0]))
            XCTAssertNil(try theirs.open(messages[1]))
            XCTAssertEqual(try theirs.open(messages[2]), long)
            XCTAssertEqual(try mine.open(XCTUnwrap(theirs.seal(Data([9]), now: now).first)), Data([9]))
        }
        let message = try mine.seal(Data([1]), now: now)[0]
        var changed = message
        changed[3] ^= 1
        XCTAssertMeshFailure(.notAuthentic, try theirs.open(changed))
        XCTAssertEqual(try theirs.open(message), Data([1]))
        XCTAssertMeshFailure(.notAuthentic, try theirs.open(message), "not twice")
        XCTAssertMeshFailure(.tooLarge, try mine.seal(Data(count: 1_100_000), now: now))
    }

    func testFramesAreReadAsTheyWereWritten() throws {
        let ids = (0..<3).map { _ in YapMesh.randomBytes(12) }
        let known = YapMeshKnown(conversation: YapMesh.randomBytes(16), streams: [.init(device: YapMesh.randomBytes(16), epoch: 7): 9])
        let frames: [YapMeshFrame] = [
            .roster(Data([1, 2])), .offer(ids), .offer([]), .want(ids), .envelope(from: YapMesh.randomBytes(32), Data([7])),
            .slip(.init(kind: .reset, toward: YapMesh.randomBytes(32), data: Data([3]))), .bye, .done, .known([known]), .known([]),
            .delivered([YapMesh.randomBytes(16)]), .token(token), .unknown(40), .unknown(200),
            .blobWant(YapMesh.randomBytes(16), from: 8), .blob(YapMesh.randomBytes(16), 3, Data([1, 2])), .blob(YapMesh.randomBytes(16), 0, Data()),
            .blobHave([YapMesh.randomBytes(16)]), .lacking([YapMesh.randomBytes(16)]), .live(.typing),
            .aside(1, Data([1, 2, 3])), .aside(9, Data()),
        ]
        for frame in frames { XCTAssertEqual(try YapMeshFrame(data: frame.data), frame) }
        XCTAssertThrowsError(try YapMeshFrame(data: Data()))
        for _ in 0..<2_000 { _ = try? YapMeshFrame(data: YapMesh.randomBytes(Int.random(in: 1...80))) }
        for _ in 0..<2_000 { _ = try? YapMeshEnvelope(data: Data([1, 3]) + YapMesh.randomBytes(Int.random(in: 1...600))) }
    }

    func testPaddingHidesTheLength() throws {
        for (count, size) in [(0, 256), (252, 256), (253, 1_024), (1_020, 1_024), (4_093, 16_384), (65_532, 65_536)] {
            let padded = try YapMeshPadding.pad(Data(repeating: 7, count: count))
            XCTAssertEqual(padded.count, size)
            XCTAssertEqual(try YapMeshPadding.unpad(padded).count, count)
        }
        XCTAssertMeshFailure(.tooLarge, try YapMeshPadding.pad(Data(count: 65_533)))
        var padded = try YapMeshPadding.pad(Data([1]))
        padded[200] = 1
        XCTAssertMeshFailure(.malformed, try YapMeshPadding.unpad(padded))
    }

    // MARK: Whole engines

    func testTextsGoEachWayAndArrive() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
        a.engine.unlock()
        // Before they have ever met.
        try await a.engine.send("first", to: ben.card)
        b.engine.unlock()
        try await eventually("the first arrives") { try await b.texts(ada) == ["first"] }
        XCTAssertEqual(a.status.linked, [ben.card.yapperID])
        try await b.engine.send("second", to: ada.card)
        try await eventually("the second arrives") { try await a.texts(ben) == ["first", "second"] }
        try await eventually("both know") {
            let mine = try await a.messages(ben), theirs = try await b.messages(ada)
            return mine[0].isDelivered && theirs[1].isDelivered
        }
        let chat = try await b.engine.conversations()
        XCTAssertEqual(chat.map(\.title), ["Ada"])
        XCTAssertEqual(chat[0].unreadCount, 1)
        XCTAssertEqual(chat[0].lastMessage?.words, "second")
    }

    /// Everything that went over the wire, as somebody who listens has it.
    func testNothingThatGoesOverTheWireCanBeRead() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Adalovelace"), ben = try YapMeshBench.Person("Benfranklin")
        let tapped = TappedTransport(YapMeshLoopbackTransport(room: room))
        let a = try YapMeshBench.Yap(self, ada, [ben], tapped)
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
        a.engine.unlock()
        b.engine.unlock()
        try await a.engine.send("the owl flies at midnight", to: ben.card)
        try await eventually("it arrives") { try await b.texts(ada).count == 1 }
        try await b.engine.send("the owl has landed", to: ada.card)
        try await eventually("and back") { try await a.texts(ben).count == 2 }
        let wire = tapped.wire
        XCTAssertGreaterThan(wire.count, 1_000)
        var needles = [Data("owl".utf8), Data("Adalovelace".utf8), Data("Benfranklin".utf8), Data("test".utf8)]
        for (person, keys) in [(ada, a.keys), (ben, b.keys)] {
            needles += [
                person.card.identityKey, person.card.discoveryKey, Data(person.card.yapperID.utf8), keys.deviceID,
                keys.certificate.signPublicKey, keys.certificate.boxPublicKey,
            ]
        }
        for (index, needle) in needles.enumerated() where needle.count > 4 { XCTAssertNil(wire.range(of: needle), "needle \(index)") }
    }

    /// Keeps all that goes through it.
    private final class TappedTransport: YapMeshTransport, @unchecked Sendable {
        private final class Channel: YapMeshChannel, @unchecked Sendable {
            let inner: YapMeshChannel, tap: @Sendable (Data) -> Void
            var kind: YapMeshTransportKind { inner.kind }
            init(_ inner: YapMeshChannel, _ tap: @escaping @Sendable (Data) -> Void) { (self.inner, self.tap) = (inner, tap) }
            func send(_ bytes: Data) async throws {
                tap(bytes)
                try await inner.send(bytes)
            }
            func receive(atMost limit: Int) async throws -> Data {
                let bytes = try await inner.receive(atMost: limit)
                tap(bytes)
                return bytes
            }
            func close() { inner.close() }
        }

        private let inner: YapMeshTransport
        private let lock = NSLock()
        private var kept = Data()
        var wire: Data { lock.withLock { kept } }

        init(_ inner: YapMeshTransport) { self.inner = inner }
        private func wrap(_ channel: YapMeshChannel) -> YapMeshChannel {
            Channel(channel) { [weak self] bytes in self?.lock.withLock { self?.kept.append(bytes) } }
        }
        func start(advertising: YapMeshAdvertisement, events: @escaping @Sendable (YapMeshTransportEvent) -> Void) {
            lock.withLock { for (key, value) in advertising.record { kept.append(Data("\(key)=\(value)".utf8)) } }
            inner.start(advertising: advertising) { [weak self] event in
                if case .incoming(let channel) = event, let self { events(.incoming(self.wrap(channel))) } else { events(event) }
            }
        }
        func dial(_ sighting: YapMeshSighting) async throws -> YapMeshChannel { wrap(try await inner.dial(sighting)) }
        func stop() { inner.stop() }
    }

    func testSomebodyWhoIsNoContactAnyMoreIsLetGo() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
        a.engine.unlock()
        b.engine.unlock()
        await eventually("linked") { !a.status.linked.isEmpty && !b.status.linked.isEmpty }
        a.contacts = []
        a.engine.refresh()
        await eventually("let go") { a.status.linked.isEmpty && b.status.linked.isEmpty }
        do {
            try await a.engine.send("x", to: ben.card)
            XCTFail("sent to somebody who is no contact")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .notAContact) }
        // Ben still has the card, dials, and is not answered.
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(b.status.linked.isEmpty)
    }

    func testAStrangerGetsNotOneByteFromAnEngine() async throws {
        let transport = YapMeshLoopbackTransport(room: .init()), ada = try YapMeshBench.Person("Ada")
        let a = try YapMeshBench.Yap(self, ada, [.init("Ben")], transport)
        a.engine.unlock()
        await eventually("shown") { transport.isRunning }
        for bytes in [Data("GET / HTTP/1.1\r\n\r\n".utf8), Data(count: 60), YapMesh.randomBytes(60), Data(), YapMesh.randomBytes(5_000)] {
            let channel = try transport.connect()
            try await channel.send(bytes)
            do {
                let answer = try await channel.receive(atMost: 65_535)
                XCTFail("\(answer.count) bytes came back")
            } catch {}
        }
        await eventually("nobody is kept") { a.engine.holdings.strangers == 0 }
    }

    // MARK: Over the real network of this Mac

    /// Everything a socket gave back until it was closed.
    private func probe(_ port: UInt16, _ bytes: Data) async throws -> (answer: Data, isClosed: Bool) {
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(handle) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var time = timeval(tv_sec: 14, tv_usec: 0)
        setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { throw YapMesh.Failure.closed }
        _ = bytes.withUnsafeBytes { Darwin.send(handle, $0.baseAddress, $0.count, 0) }
        var answer = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = recv(handle, &buffer, buffer.count, 0)
            if count > 0 { answer.append(contentsOf: buffer[0..<count]); continue }
            return (answer, count == 0 || errno == ECONNRESET)
        }
    }

    func testAStrangerGetsNotOneByteFromTheRealPort() async throws {
        let transport = YapMeshNetworkTransport(usesPeerToPeer: false), ada = try YapMeshBench.Person("Ada")
        let a = try YapMeshBench.Yap(self, ada, [.init("Ben")], transport)
        a.engine.unlock()
        await eventually("a port") { (transport.port ?? 0) != 0 }
        let port = try XCTUnwrap(transport.port)
        let sized = Data([0, 60]) + YapMesh.randomBytes(60)
        for bytes in [Data("GET / HTTP/1.1\r\n\r\n".utf8), sized, Data([0xFF, 0xFF]), Data([0, 0]), Data("hello".utf8)] {
            let result = try await probe(port, bytes)
            XCTAssertEqual(result.answer, Data())
            XCTAssertTrue(result.isClosed)
        }
        // Locked, there is nothing to connect to.
        a.engine.lock()
        XCTAssertNil(transport.port)
        await eventually("closed") {
            do { _ = try await probe(port, sized); return false } catch { return true }
        }
    }

    /// Bonjour, TCP and all, between two engines in this process.
    func testTwoEnginesFindEachOtherOverBonjour() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshNetworkTransport(usesPeerToPeer: false))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshNetworkTransport(usesPeerToPeer: false), kind: .mac)
        a.engine.unlock()
        b.engine.unlock()
        try await a.engine.send("over the air", to: ben.card)
        try await eventually("it arrives", within: 60) { try await b.texts(ada) == ["over the air"] }
        try await b.engine.send("and back", to: ada.card)
        try await eventually("and back", within: 60) { try await a.texts(ben) == ["over the air", "and back"] }
        try await eventually("delivered over Wi-Fi", within: 60) {
            guard case .delivered(over: .lan, _) = try await a.messages(ben)[0].state else { return false }
            return true
        }
    }

    /// Says nothing about how long it takes: that is up to the network of whichever Mac this runs on.
    func testSomebodyWhoWasAwayIsFoundAgain() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshNetworkTransport(usesPeerToPeer: false))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshNetworkTransport(usesPeerToPeer: false), kind: .mac)
        a.engine.unlock()
        b.engine.unlock()
        for round in 0..<3 {
            await eventually("linked, round \(round)", within: 90) { !a.status.linked.isEmpty && !b.status.linked.isEmpty }
            b.engine.lock()
            await eventually("gone, round \(round)") { a.status.linked.isEmpty }
            try await a.engine.send("\(round)", to: ben.card)
            b.engine.unlock()
            try await eventually("it arrives, round \(round)", within: 90) { try await b.texts(ada).count == round + 1 }
        }
    }

    /// The real one, and not only a transport made for a test. Whom it dials was here and is gone, so there
    /// is nobody to resolve.
    func testStoppingEndsAConnectionThatIsStillBeingMade() async throws {
        let endpoint = NWEndpoint.service(
            name: YapMesh.randomBytes(8).hex, type: YapMeshNetworkTransport.serviceType, domain: "local", interface: nil)
        let shown = YapMeshAdvertisement(token: YapMesh.randomBytes(8), ownTag: Data(count: YapperTag.bytes), tags: [])
        for stops in [true, false] {
            let transport = YapMeshNetworkTransport(usesPeerToPeer: false)
            transport.start(advertising: shown) { _ in }
            defer { transport.stop() }
            let isOver = YapMeshBench.Flag(false)
            let dial = Task {
                do {
                    _ = try await transport.dial { _ in endpoint }
                    XCTFail("connected")
                } catch {}
                isOver.isOn = true
            }
            await eventually("it waits") { transport.pendingCount == 1 }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(transport.pendingCount, 1, "nobody has answered")
            if stops {
                transport.stop()
                XCTAssertEqual(transport.pendingCount, 0)
            } else { dial.cancel() }
            await eventually("it ends, and not when the network gives up", within: 3) { isOver.isOn }
            XCTAssertEqual(transport.pendingCount, 0)
        }
    }

    func testNoMoreStrangersAtOnceThanThereIsRoomFor() async throws {
        let transport = YapMeshLoopbackTransport(room: .init())
        let a = try YapMeshBench.Yap(self, .init("Ada"), [.init("Ben")], transport)
        a.engine.unlock()
        await eventually("shown") { transport.isRunning }
        let channels = try (0..<40).map { _ in try transport.connect() }
        await eventually("as many as there may be") { a.engine.holdings.strangers == 32 }
        do {
            _ = try await channels[39].receive(atMost: 65_535)
            XCTFail("answered")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .closed) }
        // Whoever goes makes room.
        channels[0].close()
        await eventually("one less") { a.engine.holdings.strangers == 31 }
        withExtendedLifetime(channels) {}
    }

    /// Taken off the contacts after they had shown who they are, and before the link was made.
    func testSomebodyWhoIsRemovedDuringAHandshakeIsNotLinked() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let transport = YapMeshLoopbackTransport(room: room), a = try YapMeshBench.Yap(self, ada, [ben], transport)
        a.engine.unlock()
        await eventually("shown") { transport.isRunning }
        let keys = try ben.keys(.mac, now: Date()), token = try XCTUnwrap(transport.shown).token
        let roster = try YapMeshRoster(entries: [.init(certificate: keys.certificate, state: .inUse, since: 1)], revision: 1, keys: keys)
        let handshake = YapMeshHandshake(
            keys: keys, hello: YapMeshHello(certificate: keys.certificate, roster: roster, cardRevision: 1, token: Data(count: 8), app: "test"),
            now: Date(), isRemoved: { _ in false })
        let channel = try transport.connect()
        try await channel.send(handshake.dial(
            YapMeshCandidate(identityKey: ada.card.identityKey, shared: keys.pairKey(with: ada.card)), token: token))
        let last = try await handshake.finish(channel.receive(atMost: 65_535))
        a.contacts = []
        a.engine.refresh()
        try await channel.send(last.message)
        await eventually("it is over") { a.engine.holdings.strangers == 0 }
        XCTAssertEqual(a.engine.holdings.links, 0)
        XCTAssertTrue(a.status.linked.isEmpty)
    }
}
