import CryptoKit
import Security
import XCTest

@testable import YapCore

/// Sealed iPhone Sync, from the iPhone's side. `PhoneSyncE2EETests.swift` in yap-helper holds the
/// Mac to the same golden vectors.
final class YapPhoneSyncE2EETests: XCTestCase {
    private typealias E2EE = YapPhoneSyncE2EE

    private enum Golden {
        // BEGIN GOLDEN VECTORS (scripts/phone-sync-e2ee-vectors.mjs)
        static let token = "00112233445566778899aabbccddeeff102132435465768798a9bacbdcedfe0f"
        static let keyID = "3f911083cd5b3d7a86b9e43c351ac2f8"
        static let requestHeader = "02010000000000013f911083cd5b3d7a86b9e43c351ac2f8101112131415161718191a1b1c1d1e1f404142434445464748494a4b4c4d4e4f0000000000000007000001a3185c50001b4269b1865b2ddf6e259116085e4d2a047934eff4fcbc4d0116c9a794be17e8"
        static let requestBody = "d41a5180446e062c60b0f3c1e60dfd0504d271bb5d614aa708409b628475f163acecece196771800385157f85e552bcbb3d973380efc1721ee6583818a53d68e640de660340863bf1601c58ae7e015df4dde1e2baf555319e7e9"
        static let queryHeader = "02010000000000013f911083cd5b3d7a86b9e43c351ac2f8202122232425262728292a2b2c2d2e2f404142434445464748494a4b4c4d4e4f0000000100000001000001a3185c50fa976ca120dc62f6e6c47b31bc99c87da459203a16a48cde27e1eb9944d1890672"
        static let queryBody = "12328dd2af882d2fd51e2140fa063b2808057696"
        static let answerHeader = "02020000000000013f911083cd5b3d7a86b9e43c351ac2f8303132333435363738393a3b3c3d3e3f404142434445464748494a4b4c4d4e4f0000000000000000000001a3185c5028d796e6d0c43f5bdd66d9f822bd9cd6930f256bcda480343860bf31e5d53b5005"
        static let answerBody = "8df8430834189d603ff765a013e71b5764b22289b4574d7b33ba1d8a013c43d6447c676c76fe3d4a6ed0b69b1145611b88fba9e504950619ce94d4388d6933218d5e15b0683345cf4dbb83a3e60311fee0bc3ad693f4e73c7a9eae2419a6217c4f402b33ecf95c"
        static let resyncHeader = "02020100000000013f911083cd5b3d7a86b9e43c351ac2f8606162636465666768696a6b6c6d6e6f505152535455565758595a5b5c5d5e5f0000000000000000000001a3185daf90456ce2294f22b43c19a5be1bf2cc0d6e2274c24f674789b637d0e2be33e97732"
        static let resyncBody = "a5f82bef64559985608fd453db979fc79132021c"
        // END GOLDEN VECTORS
    }

    private let token = Golden.token
    private let at: UInt64 = 1_800_000_000_000
    private let mac = YapSyncEndpoint(host: "192.168.1.20", port: 48391)

    // MARK: - Fixtures

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private static func data(_ hex: String) -> Data {
        let digits = Array(hex)
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
    }

    private static func run(_ from: UInt8) -> Data { Data((0..<16).map { from + $0 }) }

    private func header(
        _ keys: E2EE.Keys, direction: E2EE.Direction = .toMac, salt: Data = E2EE.randomBytes(16),
        instance: Data = run(0x40), timestamp: UInt64? = nil
    ) -> E2EE.Header {
        E2EE.Header(direction: direction, keys: keys, salt: salt, instance: instance, sequence: 1, timestamp: timestamp ?? at)
    }

    private func assertFails<T>(
        _ expected: E2EE.Failure, _ work: @autoclosure () throws -> T, _ message: String = "", line: UInt = #line
    ) {
        XCTAssertThrowsError(try work(), message, line: line) {
            XCTAssertEqual($0 as? E2EE.Failure, expected, message, line: line)
        }
    }

    // MARK: - Golden vectors

    func testGoldenVectorsSealAndOpenByteForByte() throws {
        let keys = E2EE.Keys(token: token)
        XCTAssertEqual(Self.hex(keys.id), Golden.keyID)
        let hash = Self.hex(Data(SHA256.hash(data: Data(token.utf8))))
        XCTAssertEqual(E2EE.Keys(tokenHash: hash)?.id, keys.id, "the Mac has only the hash")

        let status = "/v1/remote/status?windowMinutes=30&includeCatchUp=true"
        func header(
            _ direction: E2EE.Direction, _ kind: E2EE.Kind = .message, salt: UInt8, instance: UInt8 = 0x40,
            sequence: UInt64 = 0, plus: UInt64
        ) -> E2EE.Header {
            E2EE.Header(
                direction: direction, kind: kind, keys: keys, salt: Self.run(salt), instance: Self.run(instance),
                sequence: sequence, timestamp: at + plus)
        }
        let cases: [(E2EE.Header, E2EE.Context, E2EE.Frame, String, String)] = [
            (
                header(.toMac, salt: 0x10, sequence: 7, plus: 0), E2EE.Context(method: "POST", target: "/v1/sync"),
                E2EE.Frame(
                    headers: ["content-type": "application/json"], body: Data(#"{"text":"Pick up oat milk — 牛奶"}"#.utf8)),
                Golden.requestHeader, Golden.requestBody
            ),
            (
                header(.toMac, salt: 0x20, sequence: 4_294_967_297, plus: 250), E2EE.Context(method: "GET", target: status),
                E2EE.Frame(), Golden.queryHeader, Golden.queryBody
            ),
            (
                header(.toPhone, salt: 0x30, plus: 40),
                E2EE.Context(method: "POST", target: "/v1/sync", requestSalt: Self.run(0x10)),
                E2EE.Frame(
                    status: 200,
                    headers: ["content-type": "application/json; charset=utf-8", "cache-control": "no-store"],
                    body: Data(#"{"ok":true}"#.utf8)),
                Golden.answerHeader, Golden.answerBody
            ),
            (
                header(.toPhone, .resync, salt: 0x60, instance: 0x50, plus: 90_000),
                E2EE.Context(method: "GET", target: status, requestSalt: Self.run(0x20)), E2EE.Frame(status: 200),
                Golden.resyncHeader, Golden.resyncBody
            ),
        ]
        for (header, context, frame, goldenHeader, goldenBody) in cases {
            let sealed = try E2EE.seal(frame, header: header, context: context, keys: keys)
            XCTAssertEqual(Self.hex(sealed.header), goldenHeader)
            XCTAssertEqual(Self.hex(sealed.body), goldenBody)
            XCTAssertEqual(sealed.body.startIndex, 0)
            let golden = E2EE.Envelope(header: Self.data(goldenHeader), body: Self.data(goldenBody))
            let opened = try E2EE.open(golden, direction: header.direction, context: context, keys: keys)
            XCTAssertEqual(opened.header, header)
            XCTAssertEqual(opened.frame, frame)
        }
    }

    // MARK: - Refusals

    func testAnythingChangedDoesNotOpen() throws {
        let keys = E2EE.Keys(token: token)
        let context = E2EE.Context(method: "POST", target: "/v1/paste")
        let sealed = try E2EE.seal(E2EE.Frame(body: Data("hello".utf8)), header: header(keys), context: context, keys: keys)
        XCTAssertEqual(try E2EE.open(sealed, direction: .toMac, context: context, keys: keys).frame.body, Data("hello".utf8))

        // Every byte of the body, its tag included, and every byte of the header.
        for index in sealed.body.indices {
            var bad = sealed
            bad.body[index] ^= 1
            assertFails(.notAuthentic, try E2EE.open(bad, direction: .toMac, context: context, keys: keys), "body \(index)")
        }
        for index in sealed.header.indices {
            var bad = sealed
            bad.header[index] ^= 1
            XCTAssertThrowsError(try E2EE.open(bad, direction: .toMac, context: context, keys: keys), "header \(index)")
        }
        // Another route, method or query, or a request passed off as an answer to another.
        for other in [
            E2EE.Context(method: "POST", target: "/v1/sync"), E2EE.Context(method: "GET", target: "/v1/paste"),
            E2EE.Context(method: "POST", target: "/v1/paste?x=1"), E2EE.Context(method: "POST/v1", target: "/paste"),
            E2EE.Context(method: "POST", target: "/v1/paste", requestSalt: Self.run(1)),
        ] {
            assertFails(.notAuthentic, try E2EE.open(sealed, direction: .toMac, context: other, keys: keys))
        }
        assertFails(.wrongDirection, try E2EE.open(sealed, direction: .toPhone, context: context, keys: keys))
        var version = sealed
        version.header[0] = 1
        assertFails(.unsupportedVersion, try E2EE.open(version, direction: .toMac, context: context, keys: keys))
        var turned = sealed
        turned.header[1] = E2EE.Direction.toPhone.rawValue
        assertFails(.notAuthentic, try E2EE.open(turned, direction: .toPhone, context: context, keys: keys))

        assertFails(.unknownKey, try E2EE.open(
            sealed, direction: .toMac, context: context, keys: E2EE.Keys(token: token + "0")))
        let root = SymmetricKey(data: SHA256.hash(data: Data(token.utf8)))
        assertFails(.wrongEpoch, try E2EE.open(
            sealed, direction: .toMac, context: context, keys: E2EE.Keys(root: root, epoch: 2)))
        XCTAssertNotEqual(E2EE.Keys(root: root, epoch: 2).id, keys.id)
    }

    func testMalformedAndOversizedEnvelopes() throws {
        let keys = E2EE.Keys(token: token)
        let context = E2EE.Context(method: "POST", target: "/v1/sync")
        let sealed = try E2EE.seal(E2EE.Frame(), header: header(keys), context: context, keys: keys)
        func open(_ header: Data, _ body: Data) throws {
            _ = try E2EE.open(E2EE.Envelope(header: header, body: body), direction: .toMac, context: context, keys: keys)
        }
        assertFails(.malformed, try open(Data(), sealed.body))
        assertFails(.malformed, try open(sealed.header.dropLast(), sealed.body))
        assertFails(.malformed, try open(sealed.header + Data([0]), sealed.body))
        assertFails(.malformed, try open(sealed.header, Data()))
        assertFails(.malformed, try open(sealed.header, sealed.body.suffix(15)))
        assertFails(.notAuthentic, try open(sealed.header, sealed.body.dropLast()))
        assertFails(.tooLarge, try open(sealed.header, Data(count: E2EE.maxEnvelopeBytes)))
        assertFails(.tooLarge, try E2EE.seal(
            E2EE.Frame(body: Data(count: E2EE.maxEnvelopeBytes)), header: header(keys), context: context, keys: keys))
        assertFails(.malformed, try E2EE.envelope(inAnswer: Data()))
        assertFails(.malformed, try E2EE.envelope(inAnswer: Data(count: E2EE.Header.bytes + 15)))
        assertFails(.tooLarge, try E2EE.envelope(inAnswer: Data(count: E2EE.maxEnvelopeBytes + 1)))
        for headers in [["X-Upper": "a"], ["a": "b\r\nc"], ["": "a"], ["a b": "c"], ["a": String(repeating: "x", count: 4097)]] {
            assertFails(.malformed, try E2EE.seal(
                E2EE.Frame(headers: headers), header: header(keys), context: context, keys: keys))
        }

        XCTAssertNil(E2EE.Header.raw(inAuthorization: nil))
        XCTAssertNil(E2EE.Header.raw(inAuthorization: "Bearer \(token)"))
        XCTAssertEqual(E2EE.Header.raw(inAuthorization: "yap-e2ee"), Data())
        XCTAssertEqual(E2EE.Header.raw(inAuthorization: "Yap-E2EE !!!!"), Data())
        XCTAssertEqual(E2EE.Header.raw(inAuthorization: "Yap-E2EE " + String(repeating: "A", count: 1 << 16)), Data())
        XCTAssertEqual(E2EE.Header.raw(inAuthorization: E2EE.Header.authorization(sealed.header)), sealed.header)
        for hash in ["", "zz", String(repeating: "g", count: 64), String(repeating: "A", count: 64)] {
            XCTAssertNil(E2EE.Keys(tokenHash: hash))
        }
    }

    // MARK: - Replay window

    func testReplayWindowTakesEachMessageOnceAndOnlyNearItsTime() {
        let keys = E2EE.Keys(token: token)
        let window = E2EE.ReplayWindow()
        let first = header(keys, instance: window.instance)
        XCTAssertEqual(window.admit(first, now: at), .accepted)
        XCTAssertEqual(window.admit(first, now: at), .replayed)
        XCTAssertTrue(window.contains(first))

        let skew = E2EE.maxSkewMilliseconds
        for (timestamp, verdict) in [
            (at - skew, E2EE.ReplayWindow.Verdict.accepted), (at + skew, .accepted), (at - skew - 1, .stale),
            (at + skew + 1, .stale), (0, .stale), (.max, .stale),
        ] {
            XCTAssertEqual(
                window.admit(header(keys, instance: window.instance, timestamp: timestamp), now: at), verdict, "\(timestamp)")
        }
        XCTAssertEqual(window.admit(header(keys, instance: Self.run(9)), now: at), .stale, "another run of Yap")
        XCTAssertNotEqual(E2EE.ReplayWindow().instance, window.instance)
    }

    func testReplayWindowStaysSmallAndNeverTakesWhatItForgot() {
        let keys = E2EE.Keys(token: token)
        let window = E2EE.ReplayWindow(capacity: 16)
        let sent = (0..<200).map { header(keys, instance: window.instance, timestamp: at + UInt64($0)) }
        for message in sent { XCTAssertEqual(window.admit(message, now: at), .accepted) }
        XCTAssertLessThanOrEqual(window.count(keyID: keys.id), 16)
        for message in sent { XCTAssertNotEqual(window.admit(message, now: at), .accepted) }

        // The clock goes back an hour: another instance, so nothing from before counts.
        let before = window.instance
        XCTAssertEqual(window.admit(header(keys, instance: before, timestamp: at - 3_600_000), now: at - 3_600_000), .stale)
        XCTAssertNotEqual(window.instance, before)
        for message in sent { XCTAssertEqual(window.admit(message, now: at), .stale) }
    }

    func testReplayWindowUnderContention() {
        let keys = E2EE.Keys(token: token)
        let window = E2EE.ReplayWindow()
        let instance = window.instance
        let messages = (0..<200).map { header(keys, instance: instance, timestamp: at + UInt64($0)) }
        let lock = NSLock()
        var accepted: [Data: Int] = [:]
        DispatchQueue.concurrentPerform(iterations: 1600) { index in
            let message = messages[index % messages.count]
            guard window.admit(message, now: self.at) == .accepted else { return }
            lock.lock()
            accepted[message.salt, default: 0] += 1
            lock.unlock()
        }
        XCTAssertEqual(accepted.count, messages.count)
        XCTAssertTrue(accepted.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(window.count(keyID: keys.id), messages.count)
    }

    // MARK: - Nothing secret in a description

    func testDescriptionsSayNothing() {
        let keys = E2EE.Keys(token: token)
        let frame = E2EE.Frame(headers: ["etag": "private-etag"], body: Data("private words".utf8))
        var dumped = ""
        dump(keys, to: &dumped)
        dump(frame, to: &dumped)
        let text = "\(keys) \(String(reflecting: keys)) \(frame) \(String(reflecting: frame)) \(dumped)"
        for secret in [token, "private", Golden.keyID, "SymmetricKey"] { XCTAssertFalse(text.contains(secret), secret) }
    }

    // MARK: - Negotiation

    func testRoutes() {
        XCTAssertEqual(E2EE.route(pinned: false, advertised: false), .plaintext)
        XCTAssertEqual(E2EE.route(pinned: false, advertised: true), .offer)
        XCTAssertEqual(E2EE.route(pinned: true, advertised: false), .sealed)
        XCTAssertEqual(E2EE.route(pinned: false, advertised: false, requireEncryption: true), .sealed)
        XCTAssertTrue(E2EE.isAdvertised(in: ["x-yap-e2ee": "2"]))
        XCTAssertTrue(E2EE.isAdvertised(in: ["X-Yap-E2EE": "3, 2"]))
        for value in ["", "1", "22", "2x", String(repeating: "2,", count: 64)] {
            XCTAssertFalse(E2EE.isAdvertised(in: ["x-yap-e2ee": value]), value)
        }
    }

    /// A Mac: Build 12, or one that can open what is sealed. Keeps what came in over the wire.
    private final class FakeMac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let keys: E2EE.Keys
        private let token: String
        private var _requests: [YapHTTPRequest] = []
        private var _acted: [String] = []
        private var _sealing: Bool
        private var _pinned = false
        private var _sealedStatus = 200
        private var window = E2EE.ReplayWindow()
        /// The Mac's clock, in milliseconds ahead of the iPhone's.
        let ahead: Int64
        private let now: UInt64
        private var _tamper: ((YapHTTPRequest, YapHTTPResponse) -> YapHTTPResponse)?

        init(token: String, sealing: Bool, now: UInt64, ahead: Int64 = 0) {
            self.token = token
            keys = E2EE.Keys(token: token)
            _sealing = sealing
            self.now = now
            self.ahead = ahead
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var requests: [YapHTTPRequest] { locked { _requests } }
        /// What it really did, by path.
        var acted: [String] { locked { _acted } }
        var sealing: Bool {
            get { locked { _sealing } }
            set { locked { _sealing = newValue } }
        }
        var tamper: ((YapHTTPRequest, YapHTTPResponse) -> YapHTTPResponse)? {
            get { locked { _tamper } }
            set { locked { _tamper = newValue } }
        }
        /// What it answers a sealed request with, sealed.
        var sealedStatus: Int {
            get { locked { _sealedStatus } }
            set { locked { _sealedStatus = newValue } }
        }
        func restart() { locked { window = E2EE.ReplayWindow() } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            locked {
                _requests.append(request)
                var answer = respond(request)
                if _sealing { answer.headers["x-yap-e2ee"] = "2" }
                return _tamper?(request, answer) ?? answer
            }
        }

        private func respond(_ request: YapHTTPRequest) -> YapHTTPResponse {
            if request.path == "/v1/ping" {
                return YapHTTPResponse(status: 200, body: Data(#"{"app":"yap","version":"1","macName":"Mac","pairingActive":false}"#.utf8))
            }
            if _sealing, let raw = E2EE.Header.raw(inAuthorization: request.headers["Authorization"]) {
                var context = E2EE.Context(method: request.method, target: request.path)
                guard let opened = try? E2EE.open(
                    E2EE.Envelope(header: raw, body: request.body), direction: .toMac, context: context, keys: keys)
                else { return YapHTTPResponse(status: 401) }
                context.requestSalt = opened.header.salt
                let clock = UInt64(Int64(now) + ahead)
                var kind = E2EE.Kind.message
                var frame = E2EE.Frame(status: 200)
                if request.path != E2EE.helloPath {
                    if window.admit(opened.header, now: clock) == .accepted {
                        _pinned = true
                        _acted.append(request.path)
                        frame.status = _sealedStatus
                        frame.headers = ["etag": "\"abc\""]
                        frame.body = Data("sealed:".utf8) + opened.frame.body
                    } else {
                        kind = .resync
                    }
                }
                let header = E2EE.Header(
                    direction: .toPhone, kind: kind, keys: keys, instance: window.instance, sequence: 0, timestamp: clock)
                let sealed = try! E2EE.seal(frame, header: header, context: context, keys: keys)
                return YapHTTPResponse(status: 200, body: sealed.header + sealed.body)
            }
            if request.path == E2EE.helloPath { return YapHTTPResponse(status: 404) }
            guard request.headers["Authorization"] == "Bearer \(token)", !_pinned else { return YapHTTPResponse(status: 401) }
            _acted.append(request.path)
            return YapHTTPResponse(status: 200, body: Data("plain:".utf8) + request.body)
        }
    }

    /// Pins as the Keychain keeps them, and a Keychain that is locked, full or broken.
    private final class Pins: YapE2EEPinStoring, @unchecked Sendable {
        struct Broken: Error {}
        private let lock = NSLock()
        private var kept: Set<UUID> = []
        private var _reads = true
        private var _saves = true

        private func locked<T>(_ body: () throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body()
        }

        var reads: Bool {
            get { locked { _reads } }
            set { locked { _reads = newValue } }
        }
        var saves: Bool {
            get { locked { _saves } }
            set { locked { _saves = newValue } }
        }
        var count: Int { locked { kept.count } }

        func hasPin(_ id: UUID) throws -> Bool {
            try locked {
                guard _reads else { throw Broken() }
                return kept.contains(id)
            }
        }

        func savePin(_ id: UUID) throws {
            try locked {
                guard _saves else { throw Broken() }
                kept.insert(id)
            }
        }
    }

    /// Opens once, for everyone waiting and everyone who comes later.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func open() {
            lock.lock()
            isOpen = true
            let all = waiting
            waiting = []
            lock.unlock()
            all.forEach { $0.resume() }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiting.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    /// A network that decides when, and whether, a request gets to the Mac. `nil` lets it through.
    private struct Network: YapSyncTransport {
        let mac: FakeMac
        let meddle: @Sendable (YapHTTPRequest) async -> YapHTTPResponse?

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            if let forged = await meddle(request) { return forged }
            return try await mac.send(request, to: endpoint, timeout: timeout)
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        /// How many there were before this one.
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value - 1
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [YapHTTPRequest] = []
        var requests: [YapHTTPRequest] { lock.withLock { kept } }
        func add(_ request: YapHTTPRequest) { lock.withLock { kept.append(request) } }
    }

    private let ping = YapHTTPRequest(method: "GET", path: "/v1/ping")

    private func assertNothingWasSentInTheClear(_ requests: [YapHTTPRequest], line: UInt = #line) {
        for request in requests where request.path != "/v1/ping" {
            let wire = String(decoding: request.serialized(hostHeader: "mac"), as: UTF8.self)
            XCTAssertFalse(wire.contains(token), request.path, line: line)
            XCTAssertFalse(wire.contains("private words"), request.path, line: line)
        }
    }

    private func transport(
        _ mac: YapSyncTransport, pins: YapE2EEPinStoring = Pins(), requireEncryption: Bool = false
    ) -> YapPhoneSyncE2EETransport {
        let now = Date(timeIntervalSince1970: Double(at) / 1000)
        return YapPhoneSyncE2EETransport(base: mac, pins: pins, requireEncryption: requireEncryption, now: { now })
    }

    private func request(_ path: String = "/v1/sync", method: String = "POST", body: String = "private words") -> YapHTTPRequest {
        YapHTTPRequest(method: method, path: path, headers: ["Authorization": "Bearer \(token)"], body: Data(body.utf8))
    }

    private func send(_ request: YapHTTPRequest, _ transport: YapPhoneSyncE2EETransport) async throws -> String {
        let answer = try await transport.send(request, to: mac, timeout: 5)
        return answer.status == 200 ? String(decoding: answer.body, as: UTF8.self) : "\(answer.status)"
    }

    private func assertRefused(
        _ request: YapHTTPRequest, _ transport: YapPhoneSyncE2EETransport, _ expected: YapPeerSyncError, line: UInt = #line
    ) async {
        do {
            let answer = try await send(request, transport)
            XCTFail("expected \(expected), got \(answer)", line: line)
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, expected, line: line)
        }
    }

    func testABuild12MacGetsExactlyWhatItAlwaysGot() async throws {
        let old = FakeMac(token: token, sealing: false, now: at)
        let transport = transport(old)
        let sent = [
            YapHTTPRequest(method: "GET", path: "/v1/ping"), request(), request("/v1/vibes", method: "GET", body: ""), request(),
        ]
        for request in sent { _ = try await transport.send(request, to: mac, timeout: 5) }
        XCTAssertEqual(old.requests, sent, "no probe, no header, not a byte of difference")
    }

    func testAnUpgradedMacIsSealedAfterItSaysSoAndTheTokenIsNeverSentAgain() async throws {
        let new = FakeMac(token: token, sealing: true, now: at)
        let transport = transport(new)
        _ = try await transport.send(YapHTTPRequest(method: "GET", path: "/v1/ping"), to: mac, timeout: 5)
        let first = try await send(request(), transport)
        XCTAssertEqual(first, "sealed:private words")
        let answer = try await transport.send(request("/v1/artwork/x", method: "GET", body: ""), to: mac, timeout: 5)
        XCTAssertEqual(answer.headers["etag"], "\"abc\"")
        XCTAssertEqual(new.requests.map(\.path), ["/v1/ping", E2EE.helloPath, "/v1/sync", "/v1/artwork/x"])
        for request in new.requests {
            let wire = String(decoding: request.serialized(hostHeader: "mac"), as: UTF8.self)
            XCTAssertFalse(wire.contains(token))
            XCTAssertFalse(wire.contains("private words"))
        }
    }

    func testAPinnedMacIsNeverSpokenToInTheClearAgain() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let pins = Pins()
        let first = transport(mac, pins: pins)
        _ = try await first.send(YapHTTPRequest(method: "GET", path: "/v1/ping"), to: self.mac, timeout: 5)
        _ = try await send(request(), first)

        // Everything on the way now claims to be a Build 12 Mac, and would take plaintext.
        mac.sealing = false
        let before = mac.requests.count
        await assertRefused(request(), first, YapPhoneSyncE2EETransport.noLongerSealed)
        // So does a new launch, from what the pin says.
        await assertRefused(request(), transport(mac, pins: pins), YapPhoneSyncE2EETransport.noLongerSealed)
        for request in mac.requests.dropFirst(before) {
            XCTAssertTrue(request.headers["Authorization"]?.hasPrefix("Yap-E2EE ") == true)
        }
        // An answer in the clear is not believed, whatever it says.
        mac.sealing = true
        for status in [200, 304, 403, 404, 500] {
            mac.tamper = { _, _ in YapHTTPResponse(status: status, body: Data("forged".utf8)) }
            await assertRefused(request(), first, .badResponse)
        }
        mac.tamper = { _, _ in YapHTTPResponse(status: 503, body: Data("forged".utf8)) }
        let busy = try await first.send(request(), to: self.mac, timeout: 5)
        XCTAssertEqual(busy, YapHTTPResponse(status: 503), "the status alone")
        mac.tamper = nil
        let again = try await send(request(), first)
        XCTAssertEqual(again, "sealed:private words")
    }

    /// What makes the app forget a Mac is `.unauthorized`, and nothing else.
    func testOnlyASealedRefusalSaysThatAPinnedPairingIsOver() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let pins = Pins()
        let transport = transport(mac, pins: pins)
        let client = YapPeerSyncClient(transport: transport)
        let upload = YapDiagnosticLogUpload(deviceId: "A", deviceName: "iPhone", lines: ["x"])
        _ = try await transport.send(ping, to: self.mac, timeout: 5)
        _ = try await send(request(), transport)

        func failure(_ client: YapPeerSyncClient) async -> YapPeerSyncError? {
            do {
                try await client.uploadLogs(self.mac, token: token, upload: upload)
                return nil
            } catch {
                return error as? YapPeerSyncError
            }
        }
        mac.tamper = { _, _ in YapHTTPResponse(status: 401, headers: ["x-yap-e2ee": "2"], body: Data("{}".utf8)) }
        let forged = await failure(client)
        XCTAssertEqual(forged, .unauthenticatedRefusal)
        let relaunched = await failure(YapPeerSyncClient(transport: self.transport(mac, pins: pins)))
        XCTAssertEqual(relaunched, .unauthenticatedRefusal, "at the hello as well")
        XCTAssertEqual(YapMacComputeAPI.failure(for: YapPeerSyncError.unauthenticatedRefusal), .badResponse)
        mac.tamper = { _, _ in YapHTTPResponse(status: 401) }
        let old = await failure(client)
        XCTAssertEqual(old, YapPhoneSyncE2EETransport.noLongerSealed)
        mac.tamper = { _, _ in YapHTTPResponse(status: 403, headers: ["x-yap-e2ee": "2"]) }
        let forbidden = await failure(client)
        XCTAssertEqual(forbidden, .badResponse)

        mac.tamper = nil
        mac.sealedStatus = 401
        let real = await failure(client)
        XCTAssertEqual(real, .unauthorized)

        // Never sealed, so nothing better can be had: a Mac may still say so in the clear.
        for sealing in [false, true] {
            let stranger = FakeMac(token: "another", sealing: sealing, now: at)
            let fresh = self.transport(stranger)
            _ = try await fresh.send(ping, to: self.mac, timeout: 5)
            let unpaired = await failure(YapPeerSyncClient(transport: fresh))
            XCTAssertEqual(unpaired, .unauthorized)
        }
    }

    // MARK: - Two at once

    func testAnOfferThatFailsAfterAnotherPinnedSendsNothingInTheClear() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let offers = Counter()
        let bothAsked = Gate(), firstIsDone = Gate()
        let sent = Log()
        let network = Network(mac: mac) { request in
            sent.add(request)
            guard request.path == E2EE.helloPath else { return nil }
            switch offers.next() {
            case 0:
                await bothAsked.wait()
                return nil
            case 1:
                bothAsked.open()
                await firstIsDone.wait()
                return YapHTTPResponse(status: 404)
            default:
                return nil
            }
        }
        let transport = transport(network)
        _ = try await transport.send(ping, to: self.mac, timeout: 30)

        let results = await withTaskGroup(of: Result<String, Error>.self) { group in
            for path in ["/v1/a", "/v1/b"] {
                group.addTask {
                    do { return .success(try await self.send(self.request(path), transport)) } catch { return .failure(error) }
                }
            }
            var results: [Result<String, Error>] = []
            for await result in group {
                results.append(result)
                firstIsDone.open()
            }
            return results
        }
        XCTAssertEqual(try results[0].get(), "sealed:private words")
        XCTAssertThrowsError(try results[1].get()) {
            XCTAssertEqual($0 as? YapPeerSyncError, YapPhoneSyncE2EETransport.noLongerSealed)
        }
        let after = try await send(request("/v1/c"), transport)
        XCTAssertEqual(after, "sealed:private words")
        XCTAssertEqual(mac.acted.count, 2)
        assertNothingWasSentInTheClear(sent.requests)
    }

    func testAPlaintextRequestOvertakenByAPinIsNotTurnedAwayForGood() async throws {
        for status in [401, 403] {
            let mac = FakeMac(token: token, sealing: true, now: at)
            let onItsWay = Gate(), pinned = Gate()
            let network = Network(mac: mac) { request in
                guard request.path == "/v1/early" else { return nil }
                onItsWay.open()
                await pinned.wait()
                return YapHTTPResponse(status: status)
            }
            let transport = transport(network)
            // Before the Mac has said anything about itself.
            async let early = send(request("/v1/early"), transport)
            await onItsWay.wait()
            _ = try await transport.send(ping, to: self.mac, timeout: 30)
            _ = try await send(request(), transport)
            pinned.open()
            do {
                let answer = try await early
                XCTFail("expected a refusal, got \(answer)")
            } catch {
                // Sent again sealed for a 401, and that was turned away in the clear too.
                XCTAssertEqual(
                    error as? YapPeerSyncError,
                    status == 401 ? YapPhoneSyncE2EETransport.noLongerSealed : .unauthenticatedRefusal)
            }
        }
    }

    // MARK: - A Keychain that fails

    func testAPinThatCannotBeReadIsNotTakenForNone() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let pins = Pins()
        let first = transport(mac, pins: pins)
        _ = try await first.send(ping, to: self.mac, timeout: 5)
        _ = try await send(request(), first)
        XCTAssertEqual(pins.count, 1)

        // Launched again with the Keychain locked, and someone posing as a Build 12 Mac.
        mac.sealing = false
        pins.reads = false
        let second = transport(mac, pins: pins)
        let before = mac.requests.count
        for _ in 0..<2 { await assertRefused(request(), second, YapPhoneSyncE2EETransport.pinUnavailable) }
        XCTAssertEqual(mac.requests.count, before, "nothing was sent at all")
        // Finding a Mac has nothing to do with it.
        _ = try await second.send(ping, to: self.mac, timeout: 5)

        // Nothing was remembered of it: the pin counts as soon as it can be read.
        pins.reads = true
        await assertRefused(request(), second, YapPhoneSyncE2EETransport.noLongerSealed)
        mac.sealing = true
        let answer = try await send(request(), second)
        XCTAssertEqual(answer, "sealed:private words")
        assertNothingWasSentInTheClear(mac.requests)
    }

    func testAPinThatCannotBeSavedStopsTheRequestAndStillHolds() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let pins = Pins()
        pins.saves = false
        let first = transport(mac, pins: pins)
        _ = try await first.send(ping, to: self.mac, timeout: 5)
        for _ in 0..<2 { await assertRefused(request(), first, YapPhoneSyncE2EETransport.pinUnavailable) }
        XCTAssertEqual(mac.acted, [])
        // Sealed from here on all the same, whatever the Mac now claims to be.
        mac.sealing = false
        pins.saves = true
        await assertRefused(request(), first, YapPhoneSyncE2EETransport.noLongerSealed)
        XCTAssertEqual(pins.count, 1, "written down as soon as it could be")
        await assertRefused(request(), transport(mac, pins: pins), YapPhoneSyncE2EETransport.noLongerSealed)
        mac.sealing = true
        let answer = try await send(request(), first)
        XCTAssertEqual(answer, "sealed:private words")
        assertNothingWasSentInTheClear(mac.requests)
    }

    func testOnlyAKeychainThatSaysSoHasNoPin() throws {
        XCTAssertTrue(try YapKeychainPinStore.isFound(errSecSuccess))
        XCTAssertFalse(try YapKeychainPinStore.isFound(errSecItemNotFound))
        for status in [errSecInteractionNotAllowed, errSecNotAvailable, errSecAuthFailed, errSecIO, errSecDecode] {
            XCTAssertThrowsError(try YapKeychainPinStore.isFound(status)) {
                XCTAssertEqual($0 as? YapKeychainPinStore.Failure, .init(status: status))
            }
        }
    }

    func testRequiringEncryptionRefusesABuild12Mac() async {
        let old = FakeMac(token: token, sealing: false, now: at)
        await assertRefused(request(), transport(old, requireEncryption: true), YapPhoneSyncE2EETransport.noLongerSealed)
        XCTAssertEqual(old.requests.map(\.path), [E2EE.helloPath])
        XCTAssertEqual(old.acted, [])
    }

    /// The strict one seals from the first request, and what it learns counts for the others.
    func testTheStrictTransportSealsAtOnceAndSharesWhatItKnows() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let transport = transport(mac), strict = transport.requiringEncryption
        let answer = try await strict.send(request("/v1/trace"), to: self.mac, timeout: 5)
        XCTAssertEqual(String(decoding: answer.body, as: UTF8.self), "sealed:private words")
        assertNothingWasSentInTheClear(mac.requests)
        _ = try await send(request("/v1/sync"), transport)
        XCTAssertEqual(mac.requests.map(\.path), [E2EE.helloPath, "/v1/trace", "/v1/sync"])
        assertNothingWasSentInTheClear(mac.requests)

        let old = FakeMac(token: token, sealing: false, now: at)
        let mixed = self.transport(old)
        do {
            _ = try await mixed.requiringEncryption.send(request("/v1/trace"), to: self.mac, timeout: 5)
            XCTFail("sent to a Mac that cannot open it")
        } catch { XCTAssertEqual(error as? YapPeerSyncError, YapPhoneSyncE2EETransport.noLongerSealed) }
        XCTAssertEqual(old.acted, [])
        // What may go to such a Mac still does.
        let plain = try await send(request("/v1/sync"), mixed)
        XCTAssertEqual(plain, "plain:private words")
    }

    // MARK: - Makima

    /// What Makima sends and asks is sealed from the first request, also to a Mac this iPhone was paired with before
    /// either of them could, and is not sent to one that cannot. Only the ping has nothing to hide.
    func testMakimasRequestsAreNeverSentInTheClear() async throws {
        struct Words: Codable { var words = "private words" }
        let paired = YapPairedMac(macName: "Studio", token: token, lastHost: "192.168.1.20"), chat = "/v1/compute/chat", makima = "/v1/remote/lyla"
        let question = YapComputeChatRequest(messages: [["role": "user", "content": "private words"]], maxTokens: 10)
        func parity(_ mac: FakeMac) -> YapMacParityAPI {
            YapMacParityAPI(transport: transport(mac), versions: YapMacVersionCheck(gate: .lenient))
        }
        func post(_ api: YapMacParityAPI) async -> Result<Words, YapMacParityFailure> {
            await api.postOnce(
                makima, body: Words(), to: paired, at: mac, privacy: { .unlocked }, timeout: 5, maxResponseBytes: 1_000, as: Words.self)
        }

        let studio = FakeMac(token: token, sealing: true, now: at)
        let found = await parity(studio).reach(paired, preferring: nil)
        XCTAssertNotNil(try? found.get())
        XCTAssertEqual(studio.requests.map(\.path), ["/v1/ping"], "asked without a token, so it goes as it is")
        // Each on its own: none leans on what another has found out.
        for path in ["/v1/compute/capabilities", makima, chat] {
            let mac = FakeMac(token: token, sealing: true, now: at)
            switch path {
            case makima: _ = await post(parity(mac))
            case chat: _ = await YapMacComputeAPI(transport: transport(mac)).chat(self.mac, token: token, request: question, timeout: 5, connectTimeout: 5)
            default: _ = await parity(mac).status(of: paired)
            }
            XCTAssertEqual(mac.requests.map(\.path), [E2EE.helloPath, path])
            XCTAssertEqual(mac.acted, [path])
            assertNothingWasSentInTheClear(mac.requests)
        }

        let old = FakeMac(token: token, sealing: false, now: at), api = parity(old)
        let status = await api.status(of: paired)
        XCTAssertEqual(status.refusal, YapMacParityFailure.updateMac)
        XCTAssertEqual(status.unavailability(for: .__KEEP_MAKIMA_REMOTE__), YapMacParityFailure.updateMac, "it is there, and too old")
        let sent = await post(api)
        XCTAssertNil(try? sent.get())
        let compute = YapMacComputeAPI(transport: transport(old))
        let answer = await compute.chat(mac, token: token, request: question, timeout: 5, connectTimeout: 5)
        XCTAssertEqual(answer, .failure(.server(426)))
        XCTAssertEqual(old.acted, [])
        assertNothingWasSentInTheClear(old.requests)
        // A dictation still goes to such a Mac, as before.
        _ = await compute.capabilities(mac, token: token, timeout: 5)
        XCTAssertEqual(old.acted, ["/v1/compute/capabilities"])
    }

    func testAForgedHintDoesNotLockOutABuild12Mac() async throws {
        let old = FakeMac(token: token, sealing: false, now: at)
        old.tamper = { _, answer in
            var answer = answer
            answer.headers["x-yap-e2ee"] = "2"
            return answer
        }
        let transport = transport(old)
        _ = try await transport.send(YapHTTPRequest(method: "GET", path: "/v1/ping"), to: mac, timeout: 5)
        let answer = try await send(request(), transport)
        XCTAssertEqual(answer, "plain:private words")
    }

    func testALostPinHealsAndTheRequestIsDoneOnce() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let first = transport(mac)
        _ = try await first.send(YapHTTPRequest(method: "GET", path: "/v1/ping"), to: self.mac, timeout: 5)
        _ = try await send(request(), first)
        let answer = try await send(request("/v1/paste"), transport(mac))
        XCTAssertEqual(answer, "sealed:private words")
        XCTAssertEqual(mac.acted, ["/v1/sync", "/v1/paste"])
    }

    func testARestartedMacAndAClockHoursOffAreCaughtUpWithOnce() async throws {
        for ahead: Int64 in [-7_200_000, 7_200_000] {
            let mac = FakeMac(token: token, sealing: true, now: at, ahead: ahead)
            let transport = transport(mac, requireEncryption: true)
            _ = try await send(request("/v1/one"), transport)
            mac.restart()
            _ = try await send(request("/v1/two"), transport)
            XCTAssertEqual(mac.acted, ["/v1/one", "/v1/two"])
            XCTAssertEqual(mac.requests.map(\.path), [E2EE.helloPath, "/v1/one", "/v1/two", "/v1/two"])
        }
    }

    func testAnAnswerToAnotherRequestIsRefused() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let transport = transport(mac, requireEncryption: true)
        let kept = NSMutableArray()
        mac.tamper = { request, answer in
            guard request.path != E2EE.helloPath else { return answer }
            kept.add(answer.body)
            return YapHTTPResponse(status: 200, body: kept[0] as! Data)
        }
        _ = try await send(request(), transport)
        await assertRefused(request(), transport, .badResponse)
    }

    func testAHelloNobodyAnswersCountsAsNothingSent() async {
        struct Silent: YapSyncTransport {
            func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
                throw YapPeerSyncError.timedOut
            }
        }
        let transport = YapPhoneSyncE2EETransport(base: Silent(), pins: Pins(), requireEncryption: true)
        await assertRefused(request(), transport, .unreachable("No answer in time."))
    }

    func testManyRequestsAtOnceAreEachDoneOnce() async throws {
        let mac = FakeMac(token: token, sealing: true, now: at)
        let transport = transport(mac)
        _ = try await transport.send(YapHTTPRequest(method: "GET", path: "/v1/ping"), to: self.mac, timeout: 5)
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<40 {
                group.addTask { try await self.send(self.request("/v1/\(index)", body: "\(index)"), transport) }
            }
            for try await answer in group { XCTAssertTrue(answer.hasPrefix("sealed:")) }
        }
        XCTAssertEqual(Set(mac.acted).count, 40)
        XCTAssertEqual(mac.acted.count, 40)
    }
}
