import Security
import XCTest
@testable import YapCore
import YapTelemetry

/// `YapSyncManager` keeping, and giving up, a paired Mac when a sync is refused. A Mac that has
/// been encrypted with is only forgotten when the refusal opens with the pairing's own key:
/// anyone on the same Wi-Fi can answer 401 in the clear.
///
/// The manager is in the app's target, so this cannot be in the YapCore package's tests.
/// `run-on-simulator.sh`, next to this file, compiles the two together and runs them on a
/// simulator. The store and the tokens are the test's own, never Yap's.
@MainActor
final class YapSyncManagerPairingTests: XCTestCase {
    private typealias E2EE = YapPhoneSyncE2EE

    private final class Pins: YapE2EEPinStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: Set<UUID> = []
        var count: Int { lock.withLock { kept.count } }
        func hasPin(_ id: UUID) throws -> Bool { lock.withLock { kept.contains(id) } }
        func savePin(_ id: UUID) throws { lock.withLock { _ = kept.insert(id) } }
    }

    /// The paired Mac, or whoever answers in its place.
    private final class FakeMac: YapSyncTransport, @unchecked Sendable {
        enum Mood {
            /// Answers sealed requests, with this status inside.
            case sealed(Int)
            /// Answers everything with 401 in the clear, and says it can do v2.
            case refusesInTheClear
        }

        private let lock = NSLock()
        private let keys: E2EE.Keys
        private let window = E2EE.ReplayWindow()
        private var _mood = Mood.sealed(200)
        private var _requests: [YapHTTPRequest] = []

        init(token: String) { keys = E2EE.Keys(token: token) }

        var mood: Mood {
            get { lock.withLock { _mood } }
            set { lock.withLock { _mood = newValue } }
        }
        var requests: [YapHTTPRequest] { lock.withLock { _requests } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock { _requests.append(request) }
            let says = ["x-yap-e2ee": "2"]
            guard case .sealed(let status) = mood else { return YapHTTPResponse(status: 401, headers: says) }
            guard let raw = E2EE.Header.raw(inAuthorization: request.headers["Authorization"]) else {
                return YapHTTPResponse(status: request.path == "/v1/ping" ? 200 : 401, headers: says)
            }
            var context = E2EE.Context(method: request.method, target: request.path)
            let opened = try E2EE.open(
                E2EE.Envelope(header: raw, body: request.body), direction: .toMac, context: context, keys: keys)
            context.requestSalt = opened.header.salt
            var frame = E2EE.Frame(status: 200)
            if request.path != E2EE.helloPath {
                frame.status = request.path == "/v1/sync" ? status : 404
                if frame.status == 200 {
                    frame.body = try JSONEncoder().encode(
                        YapSyncResponse(serverTime: Date().timeIntervalSince1970, macName: "Mac Studio"))
                }
            }
            let header = E2EE.Header(
                direction: .toPhone, kind: .message, keys: keys, instance: window.instance, sequence: 0,
                timestamp: E2EE.milliseconds(Date()))
            let sealed = try E2EE.seal(frame, header: header, context: context, keys: keys)
            return YapHTTPResponse(status: 200, headers: says, body: sealed.header + sealed.body)
        }
    }

    private let token = String(repeating: "ab", count: 32)
    private let macID = UUID()
    private let endpoint = YapSyncEndpoint(host: "192.168.1.20", port: 48391)
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!
    private var tokens: YapInMemoryTokenStore!
    private var pins: Pins!
    private var mac: FakeMac!

    override func setUp() async throws {
        try await super.setUp()
        let id = UUID().uuidString
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sync-manager-\(id)", isDirectory: true)
        suite = "com.yap-dictate.ios.sync-manager-tests.\(id)"
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false)
        XCTAssertFalse(store.isUsingAppGroupContainer)
        tokens = YapInMemoryTokenStore()
        tokens.saveToken(token, for: macID)
        pins = Pins()
        mac = FakeMac(token: token)

        var paired = YapPairedMac(id: macID, macName: "Mac Studio")
        paired.notePairing(via: endpoint, reportedHost: nil, reportedPort: nil)
        var state = store.loadSyncState()
        state.upsertPairedMac(paired, makePrimary: true)
        store.saveSyncState(state)
    }

    override func tearDown() async throws {
        store = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    /// Yap as it is launched: everything it knows comes from the store, the tokens and the pins.
    private func launch() -> (manager: YapSyncManager, transport: YapPhoneSyncE2EETransport) {
        let transport = YapPhoneSyncE2EETransport(base: mac, pins: pins)
        let manager = YapSyncManager(
            store: store, client: YapPeerSyncClient(transport: transport), tokens: tokens,
            diagnosticLog: YapDiagnosticLog(directory: folder.appendingPathComponent("log")),
            telemetryStore: YapResourceTelemetryStore(directory: folder.appendingPathComponent("telemetry")),
            telemetryClient: YapResourceTelemetryClient(transport: transport),
            compute: YapMacComputeClient(transport: transport), remoteAPI: YapRemoteMacAPI(transport: transport))
        return (manager, transport)
    }

    private func assertPaired(_ manager: YapSyncManager, _ expected: Bool, line: UInt = #line) {
        XCTAssertEqual(manager.isPaired, expected, line: line)
        XCTAssertEqual(manager.primaryMac?.id, expected ? macID : nil, line: line)
        XCTAssertEqual(store.loadSyncState().macs.map(\.id), expected ? [macID] : [], line: line)
        XCTAssertEqual(tokens.loadToken(for: macID), expected ? token : nil, line: line)
    }

    /// Pairs, finds out that the Mac can do v2, and syncs once.
    private func launchPinned() async throws -> YapSyncManager {
        let (manager, transport) = launch()
        _ = try await transport.send(YapHTTPRequest(method: "GET", path: "/v1/ping"), to: endpoint, timeout: 5)
        await manager.syncNow(full: false)
        XCTAssertEqual(manager.activity, .idle)
        XCTAssertEqual(pins.count, 1)
        assertPaired(manager, true)
        return manager
    }

    func testARefusalInTheClearDoesNotUnpairAnEncryptedMac() async throws {
        let manager = try await launchPinned()
        mac.mood = .refusesInTheClear
        let relaunched = launch().manager
        for manager in [manager, manager, relaunched] {
            await manager.syncNow(full: false)
            XCTAssertEqual(
                manager.activity, .failed(try XCTUnwrap(YapPeerSyncError.unauthenticatedRefusal.errorDescription)))
            assertPaired(manager, true)
        }
        // Whoever that was is gone, and nothing has to be paired again.
        mac.mood = .sealed(200)
        await manager.syncNow(full: false)
        XCTAssertEqual(manager.activity, .idle)
        assertPaired(manager, true)
        for request in mac.requests where request.path != "/v1/ping" {
            XCTAssertTrue(request.headers["Authorization"]?.hasPrefix("Yap-E2EE ") == true, request.path)
        }
    }

    func testARefusalSealedWithThePairingsKeyUnpairs() async throws {
        let manager = try await launchPinned()
        mac.mood = .sealed(401)
        await manager.syncNow(full: false)
        assertPaired(manager, false)
        assertPaired(launch().manager, false)
    }

    func testAMacNeverEncryptedWithCanStillUnpairInTheClear() async {
        mac.mood = .refusesInTheClear
        let manager = launch().manager
        assertPaired(manager, true)
        await manager.syncNow(full: false)
        XCTAssertEqual(pins.count, 0)
        assertPaired(manager, false)
    }

    /// The pin store the app uses, as itself. Under a name of its own.
    func testTheKeychainPinStoreRemembers() throws {
        let service = "com.yap-dictate.ios.sync-tests.\(UUID().uuidString)"
        let id = UUID()
        defer {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
            UserDefaults.standard.removeObject(forKey: "yap.sync.simulatorPin.\(service).e2ee-pin.\(id.uuidString)")
        }
        XCTAssertFalse(try YapKeychainPinStore(service: service).hasPin(id))
        for _ in 0..<2 { try YapKeychainPinStore(service: service).savePin(id) }
        XCTAssertTrue(try YapKeychainPinStore(service: service).hasPin(id))
        XCTAssertFalse(try YapKeychainPinStore(service: service).hasPin(UUID()))
    }
}
