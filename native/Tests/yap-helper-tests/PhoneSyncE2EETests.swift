import CryptoKit
import Network
import XCTest

@testable import yap_helper

/// Sealed iPhone Sync, from the Mac's side. `YapPhoneSyncE2EETests.swift` in YapCore holds the
/// iPhone to the same golden vectors.
final class PhoneSyncE2EETests: XCTestCase {
    private typealias E2EE = PhoneSyncE2EE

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
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-phone-sync-e2ee-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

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

    // MARK: - The same on both sides

    /// The envelope is written out twice. Fails when only one of the two was changed.
    func testBothSidesHoldTheSameCodeAndVectors() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let theirs = root.appendingPathComponent("ios/YapCore/Sources/YapCore/PhoneSync/YapPhoneSyncE2EE.swift")
        guard FileManager.default.fileExists(atPath: theirs.path) else { throw XCTSkip("no iOS sources here") }
        let mine = root.appendingPathComponent("native/Sources/yap-helper/PhoneSync/PhoneSyncE2EE.swift")
        XCTAssertTrue(
            try String(contentsOf: theirs, encoding: .utf8).replacingOccurrences(of: "YapPhoneSyncE2EE", with: "PhoneSyncE2EE")
                == String(contentsOf: mine, encoding: .utf8))
        // So is pairing v2.
        let pairs = ["ios/YapCore/Sources/YapCore/PhoneSync/Yap", "native/Sources/yap-helper/PhoneSync/"].map {
            root.appendingPathComponent($0 + "PhoneSyncPairV2.swift")
        }
        XCTAssertTrue(
            try String(contentsOf: pairs[0], encoding: .utf8).replacingOccurrences(of: "YapPhoneSync", with: "PhoneSync")
                == String(contentsOf: pairs[1], encoding: .utf8))

        func vectors(_ url: URL) throws -> Substring {
            let text = try String(contentsOf: url, encoding: .utf8)
            let start = try XCTUnwrap(text.range(of: "// BEGIN GOLDEN" + " VECTORS"))
            let end = try XCTUnwrap(text.range(of: "// END GOLDEN" + " VECTORS"))
            return text[start.lowerBound..<end.lowerBound]
        }
        let test = root.appendingPathComponent("ios/YapCore/Tests/YapCoreTests/YapPhoneSyncE2EETests.swift")
        XCTAssertEqual(try vectors(test), try vectors(URL(fileURLWithPath: #filePath)))
    }

    // MARK: - The engine

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private struct Rig {
        let engine: PhoneSyncEngine
        let clock: Clock
        let token: String
        var keys: E2EE.Keys { E2EE.Keys(token: token) }
    }

    private let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391)
    private let logs = Data(#"{"lines":["sync.ok"]}"#.utf8)

    /// A Mac with one paired iPhone, in a folder of the test's own.
    private func makeRig(requireEncryption: Bool = false) throws -> Rig {
        let clock = Clock()
        let engine = makeEngine(PhoneSyncDeviceStore(url: devicesURL), clock, requireEncryption: requireEncryption)
        return Rig(
            engine: engine, clock: clock, token: try engine.devices.pair(deviceId: "IPHONE-1", deviceName: "iPhone"))
    }

    private func makeEngine(
        _ devices: PhoneSyncDeviceStore, _ clock: Clock, requireEncryption: Bool = false
    ) -> PhoneSyncEngine {
        var host = PhoneSyncEngine.Host(readConfig: { Config() }, applyConfig: { _ in })
        host.macName = { "Test Mac" }
        host.macId = { "MAC" }
        host.historyURL = tmp.appendingPathComponent("history.jsonl")
        host.now = { clock.now }
        host.requireEncryption = requireEncryption
        return PhoneSyncEngine(
            host: host, devices: devices, stateURL: tmp.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: logURL),
            telemetry: PhoneResourceTelemetryStore(root: tmp.appendingPathComponent("telemetry")))
    }

    private var devicesURL: URL { tmp.appendingPathComponent("devices.json") }
    private var logURL: URL { tmp.appendingPathComponent("iphone.log") }
    private var logged: Int {
        ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").components(separatedBy: "sync.ok").count - 1
    }

    private func plain(_ rig: Rig) async -> Int {
        await rig.engine.respond(
            to: PhoneSyncHTTPRequest(
                method: "POST", path: "/v1/logs", headers: ["authorization": "Bearer \(rig.token)"], body: logs),
            connection: connection
        ).status
    }

    private func sealed(
        _ rig: Rig, _ path: String = "/v1/logs", method: String = "POST", body: Data? = nil, instance: Data? = nil,
        timestamp: UInt64? = nil
    ) throws -> (request: PhoneSyncHTTPRequest, context: E2EE.Context) {
        let header = header(
            rig.keys, instance: instance ?? rig.engine.sealedWindow.instance,
            timestamp: timestamp ?? E2EE.milliseconds(rig.clock.now))
        var context = E2EE.Context(method: method, target: path)
        let envelope = try E2EE.seal(E2EE.Frame(body: body ?? logs), header: header, context: context, keys: rig.keys)
        context.requestSalt = header.salt
        return (
            PhoneSyncHTTPRequest(
                method: method, path: path, headers: ["authorization": E2EE.Header.authorization(envelope.header)],
                body: envelope.body),
            context
        )
    }

    private func answer(
        _ rig: Rig, _ sealed: (request: PhoneSyncHTTPRequest, context: E2EE.Context)
    ) async throws -> (header: E2EE.Header, frame: E2EE.Frame) {
        let response = await rig.engine.respond(to: sealed.request, connection: connection)
        XCTAssertEqual(response.status, 200)
        return try E2EE.open(
            E2EE.envelope(inAnswer: response.body), direction: .toPhone, context: sealed.context, keys: rig.keys)
    }

    func testSealedRequestIsDoneOnceAndItsAnswerSealed() async throws {
        let rig = try makeRig()
        let request = try sealed(rig)
        XCTAssertNil(rig.engine.refusalBeforeBody(for: request.request))
        XCTAssertTrue(rig.engine.isPairedCaller(request.request))
        let first = try await answer(rig, request)
        XCTAssertEqual(first.header.kind, .message)
        XCTAssertEqual(first.frame.status, 200)
        XCTAssertEqual(first.frame.headers["content-type"], PhoneSyncHTTPResponse.jsonContentType)
        XCTAssertEqual(try JSONDecoder().decode(PhoneSyncLogsResponse.self, from: first.frame.body).written, 1)
        XCTAssertEqual(logged, 1)

        // The very same bytes again: refused from the headers alone, and again with the body.
        XCTAssertEqual(rig.engine.refusalBeforeBody(for: request.request)?.status, 401)
        let replayed = await rig.engine.respond(to: request.request, connection: connection)
        XCTAssertEqual(replayed.status, 400)
        XCTAssertEqual(logged, 1)

        // What a route refuses is told sealed as well.
        let missing = try await answer(rig, try sealed(rig, "/v1/nothing", method: "GET", body: Data()))
        XCTAssertEqual(missing.frame.status, 404)
    }

    func testStaleRequestsAreNotDoneAndSayWhatTimeItIs() async throws {
        let rig = try makeRig()
        let now = E2EE.milliseconds(rig.clock.now)
        for request in [
            try sealed(rig, timestamp: now - 300_001), try sealed(rig, timestamp: now + 300_001),
            try sealed(rig, instance: Self.run(9)), try sealed(rig, instance: E2EE.Header.unknownInstance),
        ] {
            let told = try await answer(rig, request)
            XCTAssertEqual(told.header.kind, .resync)
            XCTAssertEqual(told.header.timestamp, now)
            XCTAssertEqual(told.header.instance, rig.engine.sealedWindow.instance)
            XCTAssertEqual(told.frame.body, Data())
        }
        XCTAssertEqual(logged, 0)
        XCTAssertNil(rig.engine.devices.devices[0].e2eeVersion)
    }

    func testTamperedAndForeignRequestsAreRefused() async throws {
        let rig = try makeRig()
        let good = try sealed(rig).request
        var body = good
        body.body[0] ^= 1
        var path = good
        path.path = "/v1/sync"
        var query = good
        query.query = "x=1"
        var web = good
        web.headers["origin"] = "https://evil.example"
        var garbage = good
        garbage.headers["authorization"] = "Yap-E2EE nonsense"
        for (request, status) in [(body, 400), (path, 401), (query, 401), (web, 403), (garbage, 401)] {
            let response = await rig.engine.respond(to: request, connection: connection)
            XCTAssertEqual(response.status, status)
        }
        // Not from any iPhone paired here, whatever it asks for and however much it announces.
        let stranger = Rig(engine: rig.engine, clock: rig.clock, token: PhoneSyncCrypto.makeToken())
        for path in ["/v1/logs", E2EE.helloPath, PhoneSyncComputeRoute.transcribe] {
            let request = try sealed(stranger, path).request
            XCTAssertEqual(rig.engine.refusalBeforeBody(for: request)?.status, 401)
            XCTAssertEqual(rig.engine.bodyLimit(for: request), PhoneSyncProtocol.maxBodyBytes + 4096)
        }
        XCTAssertEqual(
            rig.engine.bodyLimit(for: try sealed(rig, PhoneSyncComputeRoute.transcribe).request),
            PhoneSyncProtocol.maxComputeBodyBytes + 4096)
        XCTAssertEqual(logged, 0)

        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        let unpaired = await rig.engine.respond(to: good, connection: connection)
        XCTAssertEqual(unpaired.status, 401)
    }

    func testSealedContentsAreHeldToTheRoutesOwnLimit() async throws {
        let rig = try makeRig()
        let over = try sealed(
            rig, PhoneSyncTelemetry.path, body: Data(count: PhoneSyncTelemetry.maxBodyBytes + 1))
        XCTAssertLessThanOrEqual(over.request.body.count, rig.engine.bodyLimit(for: over.request))
        let refused = try await answer(rig, over)
        XCTAssertEqual(refused.frame.status, 413)
    }

    func testAMeetingTitleIsAskedForAndAnsweredSealed() async throws {
        var config = Config()
        config.phoneSyncComputeEnabled = true
        let clock = Clock()
        var host = PhoneSyncEngine.Host(readConfig: { [config] in config }, applyConfig: { _ in })
        host.historyURL = tmp.appendingPathComponent("history.jsonl")
        host.now = { clock.now }
        host.compute.meetingTitle = { _ in PhoneSyncMeetingTitleOutput(title: "Bleed Gate Crash Fix") }
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: devicesURL), stateURL: tmp.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: logURL),
            telemetry: PhoneResourceTelemetryStore(root: tmp.appendingPathComponent("telemetry")))
        let rig = Rig(
            engine: engine, clock: clock, token: try engine.devices.pair(deviceId: "IPHONE-1", deviceName: "iPhone"))
        let path = PhoneSyncComputeRoute.meetingTitle

        let request = try sealed(rig, path, body: Data(#"{"transcript":"You: Fix the crash in the bleed gate"}"#.utf8))
        let raw = await engine.respond(to: request.request, connection: connection)
        XCTAssertNil(raw.body.range(of: Data("Bleed".utf8)), "nobody on the network can read it")
        let titled = try E2EE.open(
            E2EE.envelope(inAnswer: raw.body), direction: .toPhone, context: request.context, keys: rig.keys)
        XCTAssertEqual(titled.frame.status, 200)
        XCTAssertEqual(
            try JSONDecoder().decode(PhoneSyncMeetingTitleResponse.self, from: titled.frame.body).title, "Bleed Gate Crash Fix")

        let over = try await answer(
            rig, try sealed(rig, path, body: Data(count: PhoneSyncProtocol.maxMeetingTitleBodyBytes + 1)))
        XCTAssertEqual(over.frame.status, 413)
    }

    // MARK: - Build 12

    func testABuild12IPhoneIsServedUntilItIsUpgradedAndNeverAfter() async throws {
        let rig = try makeRig()
        for _ in 0..<2 {
            let status = await plain(rig)
            XCTAssertEqual(status, 200)
        }
        // The hello alone changes nothing: requests in the clear may still be on their way.
        let hello = try sealed(rig, E2EE.helloPath, body: Data(), instance: E2EE.Header.unknownInstance)
        for _ in 0..<2 {
            let told = try await answer(rig, hello)
            XCTAssertEqual(told.header.instance, rig.engine.sealedWindow.instance)
        }
        let during = await plain(rig)
        XCTAssertEqual(during, 200)

        _ = try await answer(rig, try sealed(rig))
        let after = await plain(rig)
        XCTAssertEqual(after, 401, "the token alone gets nobody in now")
        let bearer = PhoneSyncHTTPRequest(
            method: "POST", path: PhoneSyncMedia.path, headers: ["authorization": "Bearer \(rig.token)"])
        XCTAssertNotNil(rig.engine.refusalBeforeBody(for: bearer))
        XCTAssertNotNil(rig.engine.mediaAdmission(of: bearer))
        XCTAssertEqual(rig.engine.bodyLimit(for: bearer), PhoneSyncProtocol.maxBodyBytes)
        XCTAssertEqual(PhoneSyncDeviceStore(url: devicesURL).devices[0].e2eeVersion, 2, "nor after a relaunch")
        rig.engine.devices.markSynced(deviceId: "IPHONE-1", deviceName: "Renamed", at: rig.clock.now)
        XCTAssertEqual(rig.engine.devices.devices[0].e2eeVersion, 2)

        // Another iPhone still on Build 12 is not held to it, and pairing again starts over.
        let other = Rig(
            engine: rig.engine, clock: rig.clock, token: try rig.engine.devices.pair(deviceId: "IPHONE-2", deviceName: "Old"))
        let old = await plain(other)
        XCTAssertEqual(old, 200)
        let again = Rig(
            engine: rig.engine, clock: rig.clock, token: try rig.engine.devices.pair(deviceId: "IPHONE-1", deviceName: "iPhone"))
        let repaired = await plain(again)
        XCTAssertEqual(repaired, 200)
    }

    func testDevicesSavedByBuild12StillLoad() throws {
        let hash = PhoneSyncCrypto.sha256Hex(token)
        try Data(#"{"version":1,"devices":[{"deviceId":"A","deviceName":"iPhone","tokenHash":"\#(hash)","pairedAt":1}]}"#.utf8)
            .write(to: devicesURL)
        let device = try XCTUnwrap(PhoneSyncDeviceStore(url: devicesURL).authenticate(token: token))
        XCTAssertNil(device.e2eeVersion)
        XCTAssertEqual(E2EE.Keys(tokenHash: device.tokenHash)?.id, E2EE.Keys(token: token).id)
    }

    // MARK: - What is on disk

    /// Runs `body` while nothing can be written next to the devices file.
    private func whileDiskRefuses<T>(_ body: () async throws -> T) async throws -> T {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tmp.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path) }
        return try await body()
    }

    func testASealedRequestIsNotDoneUntilThePinIsOnDisk() async throws {
        let rig = try makeRig()
        try await whileDiskRefuses {
            for _ in 0..<2 {
                let told = try await answer(rig, try sealed(rig))
                XCTAssertEqual(told.frame.status, 500)
                XCTAssertNil(rig.engine.devices.devices[0].e2eeVersion, "not said to be saved")
                let after = await plain(rig)
                XCTAssertEqual(after, 401, "the token alone gets nobody in, saved or not")
            }
        }
        XCTAssertEqual(logged, 0)
        XCTAssertNil(PhoneSyncDeviceStore(url: devicesURL).devices[0].e2eeVersion)

        // Another change that can be saved again does not lose it, nor count as having saved it.
        rig.engine.devices.markSynced(deviceId: "IPHONE-1", deviceName: nil, at: rig.clock.now)
        let still = await plain(rig)
        XCTAssertEqual(still, 401)

        let told = try await answer(rig, try sealed(rig))
        XCTAssertEqual(told.frame.status, 200)
        XCTAssertEqual(logged, 1)
        XCTAssertEqual(PhoneSyncDeviceStore(url: devicesURL).devices[0].e2eeVersion, 2)
        let after = await plain(rig)
        XCTAssertEqual(after, 401)
    }

    func testPairingAndUnpairingCountOnlyOnceSaved() async throws {
        let rig = try makeRig()
        let code = rig.engine.pairing.begin()
        try await whileDiskRefuses {
            XCTAssertThrowsError(try rig.engine.devices.pair(deviceId: "IPHONE-2", deviceName: "New")) {
                XCTAssertEqual($0 as? PhoneSyncDeviceStore.Failure, .notSaved)
            }
            let body = Data(#"{"pin":"\#(code.pin)","deviceName":"New","deviceId":"IPHONE-2"}"#.utf8)
            let refused = await rig.engine.respond(
                to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/pair", body: body), connection: connection)
            XCTAssertEqual(refused.status, 500)
            XCTAssertFalse(rig.engine.devices.unpair(deviceId: "IPHONE-1"))
        }
        XCTAssertEqual(rig.engine.devices.devices.map(\.deviceId), ["IPHONE-1"])
        XCTAssertEqual(PhoneSyncDeviceStore(url: devicesURL).devices, rig.engine.devices.devices)
        XCTAssertTrue(rig.engine.devices.unpair(deviceId: "IPHONE-1"))
        // Unpaired between its request being opened and being answered.
        let gone = PhoneSyncDevice(
            deviceId: "IPHONE-1", deviceName: "", tokenHash: PhoneSyncCrypto.sha256Hex(rig.token), pairedAt: 0)
        XCTAssertFalse(try rig.engine.devices.markEncrypted(gone))
    }

    /// Whatever is where the devices file should be, it is not followed, not waited for, not
    /// taken for an empty list and not written over, and no iPhone is told to forget this Mac.
    func testADevicesFileThatIsNotOneIsAnErrorAndNotAnEmptyList() async throws {
        let paired = try makeRig()
        _ = try await answer(paired, try sealed(paired))
        let real = tmp.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: devicesURL, to: real)
        // As an older Yap would have it, were it to be believed.
        let kept = try String(contentsOf: real, encoding: .utf8).replacingOccurrences(of: "\"e2eeVersion\" : 2,", with: "")
        XCTAssertFalse(kept.contains("e2eeVersion"))
        try Data(kept.utf8).write(to: real)

        let path = devicesURL.path
        let plants: [(String, () throws -> Void)] = [
            ("symlink", { try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: real.path) }),
            ("dangling", { try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: real.path + ".no") }),
            ("folder", { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false) }),
            ("pipe", { XCTAssertEqual(mkfifo(path, 0o600), 0) }),
            ("huge", { try Data(count: 1024 * 1024 + 1).write(to: URL(fileURLWithPath: path)) }),
        ]
        for (name, plant) in plants {
            try plant()
            let store = PhoneSyncDeviceStore(url: devicesURL)
            XCTAssertFalse(store.isReadable, name)
            XCTAssertTrue(store.devices.isEmpty, name)
            XCTAssertNil(store.authenticate(token: paired.token), name)
            XCTAssertFalse(store.unpair(deviceId: "IPHONE-1"), name)
            XCTAssertThrowsError(try store.pair(deviceId: "IPHONE-3", deviceName: "New"), name) {
                XCTAssertEqual($0 as? PhoneSyncDeviceStore.Failure, .unreadable, name)
            }
            let rig = Rig(engine: makeEngine(store, paired.clock), clock: paired.clock, token: paired.token)
            let status = await plain(rig)
            XCTAssertEqual(status, 503, name)
            let request = try sealed(rig).request
            let response = await rig.engine.respond(to: request, connection: connection)
            XCTAssertEqual(response.status, 503, name)
            XCTAssertEqual(rig.engine.refusalBeforeBody(for: request)?.status, 503, name)
            XCTAssertNil(rig.engine.refusalBeforeBody(for: PhoneSyncHTTPRequest(method: "GET", path: "/v1/ping")), name)

            // Not remembered: once the file is itself again, so is the Mac.
            try FileManager.default.removeItem(atPath: path)
            XCTAssertTrue(store.isReadable, name)
        }
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), kept, "never written through a link")
        XCTAssertEqual(logged, 1)
    }

    func testADevicesFileOthersCouldReadIsMadePrivate() throws {
        _ = try makeRig()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: devicesURL.path)
        XCTAssertEqual(PhoneSyncDeviceStore(url: devicesURL).devices.count, 1)
        let mode = try FileManager.default.attributesOfItem(atPath: devicesURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testRequiringEncryptionRefusesBuild12() async throws {
        let rig = try makeRig(requireEncryption: true)
        let status = await plain(rig)
        XCTAssertEqual(status, 401)
        let told = try await answer(rig, try sealed(rig))
        XCTAssertEqual(told.frame.status, 200)
    }

    // MARK: - Over a socket

    func testLoopbackAdvertisesAndAnswersSealed() async throws {
        let rig = try makeRig()
        let server = YapPhoneSyncServer(
            engine: rig.engine, preferredPort: 0, advertise: false,
            addresses: { PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: nil) })
        server.start()
        defer { server.stop() }
        for _ in 0..<400 where server.status.port == nil { try await Task.sleep(nanoseconds: 15_000_000) }
        let port = try XCTUnwrap(server.status.port)

        func http(_ request: PhoneSyncHTTPRequest) async throws -> (HTTPURLResponse, Data) {
            var out = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(request.path)")!)
            out.httpMethod = request.method
            out.timeoutInterval = 20
            for (name, value) in request.headers { out.setValue(value, forHTTPHeaderField: name) }
            if request.method == "POST" { out.httpBody = request.body }
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: out)
            return (try XCTUnwrap(response as? HTTPURLResponse), data)
        }
        let ping = try await http(PhoneSyncHTTPRequest(method: "GET", path: "/v1/ping"))
        XCTAssertEqual(ping.0.value(forHTTPHeaderField: E2EE.advertisementHeader), "2")
        // What Build 13 on an iPhone hears for a token in the clear, once it is too late for one.
        let stranger = try await http(PhoneSyncHTTPRequest(method: "POST", path: "/v1/logs", body: logs))
        XCTAssertEqual(stranger.0.statusCode, 401)
        XCTAssertEqual(stranger.0.value(forHTTPHeaderField: E2EE.advertisementHeader), "2")

        let request = try sealed(rig)
        let (response, data) = try await http(request.request)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("written"))
        let opened = try E2EE.open(
            E2EE.envelope(inAnswer: data), direction: .toPhone, context: request.context, keys: rig.keys)
        XCTAssertEqual(opened.frame.body, Data(#"{"written":1}"#.utf8))
    }
}
