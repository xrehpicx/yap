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
        private var _syncs: [YapSyncPayload] = []
        private var _answer = YapSyncResponse(serverTime: 0, macName: "Mac Studio")
        /// What it answers a sync with, and what it has been sent. `onSync` runs while it answers.
        var answer: YapSyncResponse {
            get { lock.withLock { _answer } }
            set { lock.withLock { _answer = newValue } }
        }
        var syncs: [YapSyncPayload] { lock.withLock { _syncs } }
        var onSync: @Sendable () async -> Void = {}
        /// Runs while it answers any request at all, before it has made up its mind.
        var onRequest: @MainActor @Sendable (_ path: String) async -> Void = { _ in }
        /// What it answers `/v1/logs` and `/v1/telemetry` with. It has neither otherwise.
        var extras: [String: Int] {
            get { lock.withLock { _extras } }
            set { lock.withLock { _extras = newValue } }
        }
        private var _extras: [String: Int] = [:]
        /// What it answers `/v1/remote/selection` with. A Mac from before Reach has none.
        var selection: Data? {
            get { lock.withLock { _selection } }
            set { lock.withLock { _selection = newValue } }
        }
        private var _selection: Data?
        /// A Mac from before sync was encrypted: it says nothing of it, and takes what is in the clear.
        var cannotSeal: Bool {
            get { lock.withLock { _cannotSeal } }
            set { lock.withLock { _cannotSeal = newValue } }
        }
        private var _cannotSeal = false
        /// Takes a sync, and is gone before it has answered.
        var breaksOff: Bool {
            get { lock.withLock { _breaksOff } }
            set { lock.withLock { _breaksOff = newValue } }
        }
        private var _breaksOff = false
        private var _updates: [YapMacUpdateReport?] = []
        private var _refusal = Data()
        /// What it says about its version, one answer after another and then the last again. `nil` is
        /// a Mac that is away. Empty: one from before this.
        var updates: [YapMacUpdateReport?] {
            get { lock.withLock { _updates } }
            set { lock.withLock { _updates = newValue } }
        }
        /// The body of a sync it answers with anything but 200.
        var refusal: Data {
            get { lock.withLock { _refusal } }
            set { lock.withLock { _refusal = newValue } }
        }
        private func nextUpdate() -> YapMacUpdateReport? {
            lock.withLock { _updates.count > 1 ? _updates.removeFirst() : _updates[0] }
        }
        private var _requests: [YapHTTPRequest] = []
        /// For pairing: the token it hands out, its own key, and the tries under way.
        private let token: String
        private var _grantToken: String?
        var grantToken: String? {
            get { lock.withLock { _grantToken } }
            set { lock.withLock { _grantToken = newValue } }
        }
        private var _grantMacName = "MacBook"
        var grantMacName: String {
            get { lock.withLock { _grantMacName } }
            set { lock.withLock { _grantMacName = newValue } }
        }
        /// What it says it is, at the end of a pairing.
        var kind: YapComputeNodeKind {
            get { lock.withLock { _kind } }
            set { lock.withLock { _kind = newValue } }
        }
        private var _kind = YapComputeNodeKind.mac
        private let lasting = YapPhoneSyncPairV2.PrivateKey()
        private var sessions: [YapPhoneSyncPairV2.MacSession] = []
        private var _codes: [String] = []
        /// The number this Mac shows, for each iPhone that knew the PIN.
        var codes: [String] { lock.withLock { _codes } }

        init(token: String) {
            self.token = token
            keys = E2EE.Keys(token: token)
        }

        private func pairing(_ request: YapHTTPRequest) throws -> YapHTTPResponse? {
            switch request.path {
            case YapPhoneSyncPairV2.challengePath:
                let session = try YapPhoneSyncPairV2.MacSession(
                    answering: JSONDecoder().decode(YapPhoneSyncPairV2.ChallengeRequest.self, from: request.body),
                    pin: "731904", macId: "mac-id", lasting: lasting)
                lock.withLock { sessions.append(session) }
                return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(session.response))
            case YapPhoneSyncPairV2.finishPath:
                let phone = try XCTUnwrap(lock.withLock { sessions.popLast() }).verify(
                    JSONDecoder().decode(YapPhoneSyncPairV2.FinishRequest.self, from: request.body))
                lock.withLock { _codes.append(phone.matchCode) }
                let issued = grantToken ?? token
                var grant = YapSyncPairResponse(token: issued, macName: grantMacName, host: "", port: 48391, macId: "mac-id")
                grant.macE2EEPubKey = lasting.publicKey.rawRepresentation
                grant.kind = kind
                return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(phone.seal(JSONEncoder().encode(grant))))
            default:
                return nil
            }
        }

        var mood: Mood {
            get { lock.withLock { _mood } }
            set { lock.withLock { _mood = newValue } }
        }
        var requests: [YapHTTPRequest] { lock.withLock { _requests } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock { _requests.append(request) }
            if let answer = try pairing(request) { return answer }
            if cannotSeal {
                guard request.path == YapRemoteMacAPI.selectionPath, let selection else { return YapHTTPResponse(status: 404) }
                return YapHTTPResponse(status: 200, body: selection)
            }
            let says = ["x-yap-e2ee": "2"]
            guard case .sealed = mood else { return YapHTTPResponse(status: 401, headers: says) }
            guard let raw = E2EE.Header.raw(inAuthorization: request.headers["Authorization"]) else {
                return YapHTTPResponse(status: request.path == "/v1/ping" ? 200 : 401, headers: says)
            }
            var context = E2EE.Context(method: request.method, target: request.path)
            let activeKeys: E2EE.Keys
            let opened: (header: E2EE.Header, frame: E2EE.Frame)
            if let attempt = try? E2EE.open(
                E2EE.Envelope(header: raw, body: request.body), direction: .toMac, context: context, keys: keys) {
                activeKeys = keys
                opened = attempt
            } else if let granted = grantToken {
                let replacementKeys = E2EE.Keys(token: granted)
                activeKeys = replacementKeys
                opened = try E2EE.open(
                    E2EE.Envelope(header: raw, body: request.body), direction: .toMac, context: context, keys: replacementKeys)
            } else {
                activeKeys = keys
                opened = try E2EE.open(
                    E2EE.Envelope(header: raw, body: request.body), direction: .toMac, context: context, keys: keys)
            }
            context.requestSalt = opened.header.salt
            var frame = E2EE.Frame(status: 200)
            await onRequest(request.path)
            if let status = extras[request.path] {
                frame.status = status
                frame.body = status == 200 ? Data(#"{"ok":true,"accepted":1}"#.utf8) : refusal
            } else if request.path == YapRemoteMacAPI.selectionPath, let selection {
                frame.body = selection
            } else if request.path.hasPrefix("/v1/update/"), !updates.isEmpty {
                XCTAssertEqual(opened.frame.headers["x-yap-sync-version"], "2", "said inside the seal")
                guard let report = nextUpdate() else { throw YapPeerSyncError.unreachable("") }
                frame.body = try JSONEncoder().encode(report)
            } else if request.path != E2EE.helloPath {
                guard case .sealed(let status) = mood else { throw YapPeerSyncError.badResponse }
                frame.status = request.path == "/v1/sync" ? status : 404
                if frame.status == 200 {
                    let payload = try JSONDecoder().decode(YapSyncPayload.self, from: opened.frame.body)
                    await onSync()
                    if breaksOff { throw YapPeerSyncError.timedOut }
                    var response = answer
                    response.serverTime = Date().timeIntervalSince1970
                    lock.withLock { _syncs.append(payload) }
                    frame.body = try JSONEncoder().encode(response)
                } else {
                    frame.body = refusal
                }
            }
            let header = E2EE.Header(
                direction: .toPhone, kind: .message, keys: activeKeys, instance: window.instance, sequence: 0,
                timestamp: E2EE.milliseconds(Date()))
            let sealed = try E2EE.seal(frame, header: header, context: context, keys: activeKeys)
            return YapHTTPResponse(status: 200, headers: says, body: sealed.header + sealed.body)
        }
    }

    /// Two Macs on one network, told apart by their address.
    private struct Network: YapSyncTransport {
        var macs: [String: FakeMac]
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            guard let mac = macs[endpoint.name] else { throw YapPeerSyncError.unreachable("") }
            return try await mac.send(request, to: endpoint, timeout: timeout)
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
            compute: YapMacComputeClient(transport: transport), remoteAPI: YapRemoteMacAPI(transport: transport),
            parityTransport: transport)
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

    /// Yap ended while a revert was under way: before the next sync, or during one.
    func testASyncDoesNotBringBackWhatAnInterruptedRevertTakesOut() async throws {
        for isDuringSync in [false, true] {
            let manager = try await launchPinned()
            func journal() -> YapSyncJournal {
                YapSyncJournal(directory: folder.appendingPathComponent("sync"), store: store, voiceprints: nil, isLocked: { false })
            }
            let first = journal(), date = Date()
            let turn = YapTranscriptTurn(speaker: "Maya", text: "hello there", timestamp: date, origin: .mac)
            let dictation = YapDictationItem(rawText: "hi", formattedText: "Hi.", createdAt: date)
            let was = YapVocabularyEntry(spokenForm: "", replacement: "Supabase", updatedAt: date.addingTimeInterval(-5_000))
            var now = was
            (now.replacement, now.updatedAt) = ("Super base", date.addingTimeInterval(-1_000))
            func save(_ word: YapVocabularyEntry) {
                var settings = store.loadSettings()
                settings.vocabulary = [word]
                XCTAssertTrue(store.saveSettings(settings))
            }
            save(now)
            store.saveTurns([turn])
            store.saveHistory([dictation])
            let old = YapSyncSnapshot(vocabulary: [was]), new = YapSyncSnapshot(history: [dictation], vocabulary: [now], turns: [turn])
            let items = YapSyncJournal.changes(from: old, to: new)
            let id = try XCTUnwrap(first.record(items, deviceID: "x", deviceName: "Mac", deviceSymbol: "", trust: .ownDevice, now: date))
            // The Mac still has all of it, and one thing that is new.
            let news = YapDictationItem(rawText: "new", formattedText: "New.", createdAt: date)
            mac.answer = YapSyncResponse(
                dictations: [dictation, news].map(YapSyncDictation.init), vocabulary: [now].map(YapSyncVocabularyEntry.init), snippets: [],
                ambientTurns: [turn].map(YapSyncAmbientTurn.init), serverTime: 0, macName: "Mac Studio")
            first.onStage = { if $0 == .written { throw YapSyncJournal.Interruption() } }
            let all = Set(items.map(\.id))
            let revert: @Sendable () -> Void = {
                do {
                    _ = try first.revert(id, items: all, now: Date())
                    XCTFail("it was not cut short")
                } catch {}
            }
            if isDuringSync { mac.onSync = revert } else { revert() }
            manager.journal = journal()
            let sent = mac.syncs.count
            await manager.syncNow(full: false)
            mac.onSync = {}
            XCTAssertEqual(manager.activity, .idle)

            for _ in 0..<2 {
                XCTAssertEqual(store.loadTurns(), [], "\(isDuringSync)")
                XCTAssertEqual(store.loadHistory().map(\.id), [news.id], "\(isDuringSync)")
                XCTAssertEqual(store.loadSettings().vocabulary.map(\.replacement), ["Supabase"], "\(isDuringSync)")
                XCTAssertEqual(store.loadSyncState().deletedTurnIds, [turn.id], "\(isDuringSync)")
                XCTAssertEqual(store.loadSyncState().deletedDictationIds, [dictation.id], "\(isDuringSync)")
                await manager.syncNow(full: false)
            }
            // The Mac hears of the word: with that sync, or the one right after.
            XCTAssertTrue(mac.syncs[(sent + (isDuringSync ? 1 : 0))...].first?.vocabulary.contains { $0.replacement == "Supabase" } == true)
            XCTAssertEqual(try journal().receipts().last?.status, .reverted)
            try await tearDown()
            try await setUp()
        }
    }

    /// The voices of People & Voices follow a sync, sealed. A Mac that has never heard of them, and
    /// Privacy Lock, cost the sync nothing.
    func testVoicesFollowASyncAndAnOlderMacStillSyncs() async throws {
        let path = "/v1/sync/voiceprints", store = store!
        let voices = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
        let library = YapPeopleLibrary(
            store: store, voiceprints: voices, memory: YapPeopleStore(directory: folder.appendingPathComponent("people")),
            isLocked: { store.loadPrivacyLockEnabled() })
        let manager = launch().manager
        var failures: [YapMacParityExtraFailure?] = []
        manager.onVoicesDue = { mac, client, isCurrent in
            XCTAssertTrue(mac.isPrimarySync)
            do {
                _ = try await YapPeopleVoiceSync.run(with: mac, over: client, library: library, journal: nil, isCurrent: isCurrent)
            } catch { failures.append(error as? YapMacParityExtraFailure) }
        }
        await manager.syncNow(full: false)
        for _ in 0..<200 where failures.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(failures, [.unsupported])
        XCTAssertEqual(manager.activity, .idle)
        XCTAssertNil(store.loadSyncState().lastErrorMessage)
        XCTAssertEqual(mac.syncs.count, 1)
        assertPaired(manager, true)
        XCTAssertFalse(voices.isOptedIn)
        XCTAssertTrue(paths().contains(path), "and only ever sealed")
        XCTAssertFalse(mac.requests.contains { $0.path == path && $0.headers["Authorization"]?.hasPrefix("Yap-E2EE ") != true })

        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(store.saveSettings(settings))
        let asked = paths().filter { $0 == path }.count
        await manager.syncVoices()
        XCTAssertEqual(paths().filter { $0 == path }.count, asked)
        XCTAssertEqual(failures.count, 1)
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

    // MARK: - Versions

    private let phone = YapSyncPeerInfo.current(role: .iPhone, appVersion: "0.1.87 (20)")

    /// As the app makes it: a Mac that does not say which Yap it runs is taken for an old one.
    private func launchStrict(_ versions: YapMacVersionCheck? = nil, over network: Network? = nil) -> YapSyncManager {
        let versions = versions ?? YapMacVersionCheck(gate: .strict, localPeer: phone)
        let transport = YapPhoneSyncE2EETransport(base: network ?? mac, pins: pins, identity: phone)
        let manager = YapSyncManager(
            store: store, client: YapPeerSyncClient(transport: transport), tokens: tokens,
            diagnosticLog: YapDiagnosticLog(directory: folder.appendingPathComponent("log")),
            telemetryStore: YapResourceTelemetryStore(directory: folder.appendingPathComponent("telemetry")),
            telemetryClient: YapResourceTelemetryClient(transport: transport),
            compute: YapMacComputeClient(transport: transport), remoteAPI: YapRemoteMacAPI(transport: transport),
            versions: versions)
        manager.macUpdatePollDelay = 0.01
        return manager
    }

    private func report(
        _ status: YapMacUpdatePhase, _ version: String, peer: YapSyncPeerInfo? = nil, available: String? = nil
    ) -> YapMacUpdateReport {
        YapMacUpdateReport(
            status: status, currentVersion: version, availableVersion: available, message: "",
            peer: peer ?? .current(role: .mac, appVersion: version, updateCapable: true))
    }

    /// What was asked of the Mac sealed: the first request of all goes twice, since the Mac turns it
    /// away until it is.
    private func paths(_ other: FakeMac? = nil) -> [String] {
        (other ?? mac).requests
            .filter { $0.headers["Authorization"]?.hasPrefix("Yap-E2EE ") == true && $0.path != E2EE.helloPath }
            .map(\.path)
    }

    func testNothingIsSentToAMacFromBeforeVersionsWereCompared() async throws {
        let manager = launchStrict()
        await manager.syncNow(full: true)
        let requirement = try XCTUnwrap(manager.peerUpdateRequirement)
        XCTAssertEqual(requirement.side, .mac)
        XCTAssertFalse(requirement.canTriggerRemoteUpdate)
        XCTAssertEqual(manager.activity, .updateRequired(requirement))
        XCTAssertEqual(paths(), ["/v1/update/status"], "not one word of the user's went")
        XCTAssertNil(store.loadSyncState().lastPushedAt)
        assertPaired(manager, true)

        // Every edit asks for a sync. The Mac is left alone, but for someone who asks for one.
        for _ in 0..<20 { await manager.syncNow(full: false) }
        await manager.refreshVibes()
        XCTAssertEqual(paths(), ["/v1/update/status"])
        await manager.syncNow(full: true)
        XCTAssertEqual(paths(), ["/v1/update/status", "/v1/update/status"])

        // Updated by hand.
        mac.updates = [report(.idle, "0.1.90")]
        await manager.syncNow(full: true)
        XCTAssertNil(manager.peerUpdateRequirement)
        XCTAssertEqual(manager.activity, .idle)
        XCTAssertEqual(mac.syncs.count, 1)
    }

    func testAnIPhoneThatIsTooOldSaysSo() async throws {
        mac.updates = [report(.idle, "0.3", peer: YapSyncPeerInfo(
            role: .mac, appVersion: "0.3", syncCompatibilityVersion: 3, minPeerSyncVersion: 3, minPeerAppVersion: "Build 31"))]
        let manager = launchStrict()
        await manager.syncNow(full: true)
        XCTAssertEqual(manager.peerUpdateRequirement, YapPeerUpdateRequirement(
            side: .iPhone, currentVersion: "0.1.87 (20)", requiredVersion: "Build 31"))
        XCTAssertTrue(mac.syncs.isEmpty)
    }

    /// The Mac refuses a sync that got that far, as one would that was changed in between.
    func testA426HoldsTheSyncAndKeepsThePairing() async throws {
        let ahead = YapSyncPeerInfo(
            role: .mac, appVersion: "0.3", syncCompatibilityVersion: 3, minPeerSyncVersion: 3, minPeerAppVersion: "Build 31")
        mac.mood = .sealed(426)
        mac.refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update Yap on this phone", peer: ahead))
        let manager = launch().manager
        await manager.syncNow(full: true)
        XCTAssertEqual(manager.peerUpdateRequirement?.side, .iPhone)
        XCTAssertEqual(manager.peerUpdateRequirement?.requiredVersion, "Build 31")
        assertPaired(manager, true)
        manager.unpair(macID: macID)
        XCTAssertNil(manager.peerUpdateRequirement, "it was about that Mac")
        XCTAssertEqual(manager.activity, .idle)
    }

    /// A photo that is taken right after Yap starts, before there was any sync.
    func testAPhotoThatIsFirstFindsOutAndHoldsTheSync() async throws {
        let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
        let manager = launchStrict(versions)
        XCTAssertNil(manager.peerUpdateRequirement)
        let photos = YapVisualMediaClient(
            transport: YapPhoneSyncE2EETransport(base: mac, pins: pins, identity: phone), versions: versions)
        let photo = YapMediaUploadRequest(moment: YapVisualMoment(capturedAt: Date(), kind: .whiteboard), jpegData: Data([1]))
        let result = await photos.upload(photo, candidates: [endpoint], token: token)
        XCTAssertEqual(result.outcome, .updateRequired)
        await settle { manager.peerUpdateRequirement != nil }
        XCTAssertEqual(manager.peerUpdateRequirement?.side, .mac)
        XCTAssertEqual(paths(), ["/v1/update/status"])
        await manager.syncNow(full: false)
        XCTAssertEqual(paths(), ["/v1/update/status"], "held for the sync as well")

        // Updated: a sync says so, and the photo goes without asking again.
        mac.updates = [report(.idle, "0.1.90")]
        await manager.syncNow(full: true)
        XCTAssertNil(manager.peerUpdateRequirement)
        XCTAssertTrue(versions.isVerified(endpoint, token: token))
        _ = await photos.upload(photo, candidates: [endpoint], token: token)
        XCTAssertEqual(paths().filter { $0 == "/v1/media" }.count, 1)
        XCTAssertEqual(paths().filter { $0 == "/v1/update/status" }.count, 2)

        // Whatever was known goes with the pairing, and another Mac's trouble is not the primary's.
        manager.unpair(macID: macID)
        XCTAssertFalse(versions.isVerified(endpoint, token: token))
        mac.updates = []
        _ = await photos.upload(photo, candidates: [endpoint], token: token)
        await Task.yield()
        XCTAssertNil(manager.peerUpdateRequirement)
    }

    private func upload(_ versions: YapMacVersionCheck) async -> YapMediaUploadOutcome {
        await YapVisualMediaClient(
            transport: YapPhoneSyncE2EETransport(base: mac, pins: pins, identity: phone), versions: versions
        ).upload(
            YapMediaUploadRequest(moment: YapVisualMoment(capturedAt: Date(), kind: .whiteboard), jpegData: Data([1])),
            candidates: [endpoint], token: token
        ).outcome
    }

    /// The Mac said that it fits, and then broke off or answered with an error. It may be back as another Yap.
    func testASyncThatFailsAfterTheMacWasAskedMeansAskingAgain() async throws {
        for breaksOff in [true, false] {
            let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
            let manager = launchStrict(versions)
            mac.updates = [report(.idle, "0.1.90")]
            (mac.breaksOff, mac.mood) = (false, .sealed(200))
            await manager.syncNow(full: true)
            XCTAssertTrue(versions.isVerified(endpoint, token: token))

            if breaksOff { mac.breaksOff = true } else { mac.mood = .sealed(500) }
            await manager.syncNow(full: true)
            guard case .failed = manager.activity else { return XCTFail("\(manager.activity)") }
            XCTAssertFalse(versions.isVerified(endpoint, token: token), "\(breaksOff)")

            mac.updates = [report(.idle, "0.1.89", peer: YapSyncPeerInfo(role: .mac, syncCompatibilityVersion: 1))]
            let outcome = await upload(versions)
            XCTAssertEqual(outcome, .updateRequired)
            XCTAssertFalse(paths().contains("/v1/media"))
        }
    }

    /// The Mac is another Yap by the time a photo gets there, with a sync still out that asked before.
    func testAHoldThatComesDuringASyncOutlivesIt() async throws {
        for breaksOff in [true, false] {
            let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
            let manager = launchStrict(versions)
            let old = report(.idle, "0.1.89", peer: YapSyncPeerInfo(role: .mac, syncCompatibilityVersion: 1))
            mac.updates = [report(.idle, "0.1.90")]
            mac.breaksOff = breaksOff
            mac.onSync = { @MainActor [mac] in
                mac?.updates = [old]
                versions.forgetAll()
                let outcome = await self.upload(versions)
                XCTAssertEqual(outcome, .updateRequired)
                await self.settle { manager.peerUpdateRequirement != nil }
            }
            await manager.syncNow(full: true)
            mac.onSync = {}
            mac.breaksOff = false
            let requirement = try XCTUnwrap(manager.peerUpdateRequirement, "\(breaksOff)")
            XCTAssertEqual(requirement.side, .mac)
            XCTAssertEqual(manager.activity, .updateRequired(requirement), "\(breaksOff)")
            XCTAssertFalse(versions.isVerified(endpoint, token: token))

            // Held for the syncs after it, until the Mac says that it has changed.
            let asked = paths().count
            await manager.syncNow(full: false)
            XCTAssertEqual(paths().count, asked)
            mac.updates = [report(.idle, "0.1.90")]
            await manager.syncNow(full: true)
            XCTAssertNil(manager.peerUpdateRequirement)
            XCTAssertEqual(manager.activity, .idle)
        }
    }

    /// More lines than a sync carries, which go in three requests after it, and more samples than go
    /// in one.
    private func leaveABacklog() {
        let log = YapDiagnosticLog(directory: folder.appendingPathComponent("log"))
        for line in 0..<1_300 { log.log(.sync, "test.line", ["n": line]) }
        let samples = YapResourceTelemetryStore(directory: folder.appendingPathComponent("telemetry"))
        let now = Date()
        for second in 0..<500 {
            XCTAssertTrue(samples.append(YapResourceSample(
                timestamp: now.addingTimeInterval(Double(second - 600)), memoryMB: 100, cpuPercent: 1, activity: .idle)))
        }
    }

    private func count(_ path: String, _ other: FakeMac? = nil) -> Int { paths(other).filter { $0 == path }.count }

    /// What follows a sync by itself has had its turn.
    private func letTheRestGo() async { try? await Task.sleep(for: .milliseconds(300)) }

    private var ahead: YapSyncPeerInfo {
        YapSyncPeerInfo(
            role: .mac, appVersion: "0.3", syncCompatibilityVersion: 3, minPeerSyncVersion: 3, minPeerAppVersion: "Build 31")
    }

    func testABacklogFollowsASync() async throws {
        leaveABacklog()
        mac.updates = [report(.idle, "0.1.90")]
        mac.extras = ["/v1/logs": 200, "/v1/telemetry": 200]
        let manager = launchStrict()
        await manager.syncNow(full: true)
        XCTAssertEqual(count("/v1/logs"), 3)
        await settle { self.count("/v1/telemetry") == 2 && !manager.telemetrySync.isSyncing }
        XCTAssertNil(manager.peerUpdateRequirement)
    }

    /// A photo is turned away, or the lines themselves are, with more of them still to go.
    func testAHoldThatComesWithTheLogsStopsTheRestOfThemAndTheSamples() async throws {
        leaveABacklog()
        for isRefused in [false, true] {
            let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
            let manager = launchStrict(versions)
            let old = report(.idle, "0.1.89", peer: YapSyncPeerInfo(role: .mac, syncCompatibilityVersion: 1))
            mac.updates = [report(.idle, "0.1.90")]
            mac.extras = ["/v1/logs": isRefused ? 426 : 200, "/v1/telemetry": 200]
            mac.refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: ahead))
            if !isRefused {
                mac.onRequest = { [mac] path in
                    guard path == "/v1/logs" else { return }
                    mac?.updates = [old]
                    versions.forgetAll()
                    let outcome = await self.upload(versions)
                    XCTAssertEqual(outcome, .updateRequired)
                    await self.settle { manager.peerUpdateRequirement != nil }
                }
            }
            let before = count("/v1/logs")
            await manager.syncNow(full: true)
            mac.onRequest = { _ in }
            XCTAssertEqual(count("/v1/logs"), before + 1, "\(isRefused)")
            let requirement = try XCTUnwrap(manager.peerUpdateRequirement, "\(isRefused)")
            XCTAssertEqual(requirement.side, isRefused ? .iPhone : .mac)
            XCTAssertEqual(manager.activity, .updateRequired(requirement))
            XCTAssertFalse(versions.isVerified(endpoint, token: token))

            await letTheRestGo()
            for reason in [YapResourceFlushReason.manual, .background, .afterSync] {
                let isSent = await manager.flushResourceTelemetry(reason: reason)
                XCTAssertFalse(isSent)
            }
            XCTAssertEqual(count("/v1/telemetry"), 0, "\(isRefused)")
        }
    }

    /// The same with the samples: turned away themselves, or held while the first of them are out.
    func testAHoldThatComesWithTheSamplesStopsTheRestOfThem() async throws {
        leaveABacklog()
        for isRefused in [false, true] {
            let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
            let manager = launchStrict(versions)
            let old = report(.idle, "0.1.89", peer: YapSyncPeerInfo(role: .mac, syncCompatibilityVersion: 1))
            mac.updates = [old]
            mac.extras = ["/v1/telemetry": isRefused ? 426 : 200]
            mac.refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: ahead))
            if !isRefused {
                mac.onRequest = { path in
                    guard path == "/v1/telemetry" else { return }
                    _ = await self.upload(versions)
                    await self.settle { manager.peerUpdateRequirement != nil }
                }
            }
            let before = count("/v1/telemetry")
            let isSent = await manager.flushResourceTelemetry(reason: .manual)
            XCTAssertFalse(isSent)
            await letTheRestGo()
            mac.onRequest = { _ in }
            XCTAssertEqual(count("/v1/telemetry"), before + 1, "\(isRefused)")
            XCTAssertEqual(manager.peerUpdateRequirement?.side, isRefused ? .iPhone : .mac)
            XCTAssertFalse(manager.telemetrySync.isSyncing)
        }
    }

    /// A second Mac, with a token and an address of its own.
    private func pairASecondMac() -> (id: UUID, mac: FakeMac, network: Network) {
        let id = UUID(), secondToken = String(repeating: "cd", count: 32)
        let second = FakeMac(token: secondToken)
        second.answer = YapSyncResponse(serverTime: 0, macName: "MacBook")
        second.updates = [report(.idle, "0.1.90")]
        tokens.saveToken(secondToken, for: id)
        var paired = YapPairedMac(id: id, macName: "MacBook")
        paired.notePairing(
            via: YapSyncEndpoint(host: "192.168.1.21", port: 48391), reportedHost: "192.168.1.21", reportedPort: 48391)
        var state = store.loadSyncState()
        // An address of its own, too: the typed one is what Settings say it is.
        var first = YapPairedMac(id: macID, macName: "Mac Studio")
        first.notePairing(via: endpoint, reportedHost: endpoint.name, reportedPort: endpoint.port)
        state.upsertPairedMac(first, makePrimary: true)
        state.upsertPairedMac(paired, makePrimary: false)
        store.saveSyncState(state)
        return (id, second, Network(macs: [endpoint.name: mac, "192.168.1.21": second]))
    }

    /// Whatever the outgoing primary answers a sync with, it is not about its replacement.
    func testALateAnswerOfTheOldPrimaryIsNotTakenForTheNewOnes() async throws {
        let second = pairASecondMac()
        mac.updates = [report(.idle, "0.1.90")]
        mac.refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: ahead))
        for status in [426, 200, 401, 500] {
            var state = store.loadSyncState()
            _ = state.setPrimarySyncMac(id: macID)
            store.saveSyncState(state)
            let manager = launchStrict(over: second.network)
            XCTAssertEqual(manager.primaryMac?.id, macID)
            mac.mood = .sealed(status)
            mac.onRequest = { path in
                if path == "/v1/sync" { manager.setPrimarySyncMac(second.id) }
            }
            let asked = count("/v1/sync"), synced = second.mac.syncs.count
            let lastSyncedAt = store.loadSyncState().pairedMac(id: second.id)?.lastSyncedAt
            await manager.syncNow(full: true)
            mac.onRequest = { _ in }
            XCTAssertEqual(count("/v1/sync"), asked + 1)
            XCTAssertEqual(second.mac.syncs.count, synced, "not yet")
            XCTAssertNil(manager.peerUpdateRequirement, "\(status)")
            XCTAssertEqual(manager.activity, .idle, "\(status)")
            XCTAssertEqual(manager.primaryMac?.id, second.id, "\(status)")
            XCTAssertEqual(manager.state.macName, "MacBook", "\(status)")
            XCTAssertEqual(manager.primaryMac?.lastSyncedAt, lastSyncedAt, "\(status)")
            XCTAssertNil(manager.state.lastErrorMessage, "\(status)")
            XCTAssertEqual(Set(store.loadSyncState().macs.map(\.id)), [macID, second.id], "\(status)")

            // And the new one syncs right after.
            await settle { second.mac.syncs.count > synced && manager.activity == .idle }
            XCTAssertNil(manager.peerUpdateRequirement, "\(status)")
            XCTAssertEqual(count("/v1/sync"), asked + 1)
        }
    }

    func testTheOldPrimaryGetsNoMoreLogsAndItsRefusalOfThemHoldsNothing() async throws {
        leaveABacklog()
        let second = pairASecondMac()
        mac.updates = [report(.idle, "0.1.90")]
        mac.refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: ahead))
        for status in [200, 426] {
            var state = store.loadSyncState()
            _ = state.setPrimarySyncMac(id: macID)
            store.saveSyncState(state)
            let manager = launchStrict(over: second.network)
            mac.extras = ["/v1/logs": status, "/v1/telemetry": 200]
            mac.onRequest = { path in
                if path == "/v1/logs" { manager.setPrimarySyncMac(second.id) }
            }
            let logs = count("/v1/logs"), synced = second.mac.syncs.count
            await manager.syncNow(full: true)
            mac.onRequest = { _ in }
            XCTAssertEqual(count("/v1/logs"), logs + 1, "\(status)")
            XCTAssertNil(manager.peerUpdateRequirement, "\(status)")
            await settle { second.mac.syncs.count > synced && manager.activity == .idle }
            await letTheRestGo()
            XCTAssertNil(manager.peerUpdateRequirement, "\(status)")
            XCTAssertEqual(count("/v1/telemetry"), 0, "\(status)")
        }
    }

    /// Re-pairing the same primary Mac with a replacement token cancels and ignores an in-flight telemetry upload.
    func testLateTelemetryFromReplacedPrimaryTokenChangesNothing() async throws {
        mac.updates = [report(.idle, "0.1.90")]
        mac.refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: ahead))
        mac.grantMacName = "Mac Studio"
        var sampleTime = Date()
        for status in [200, 401, 404, 426, 500] {
            var state = store.loadSyncState()
            var primary = YapPairedMac(id: macID, macName: "Mac Studio")
            primary.notePairing(via: endpoint, reportedHost: endpoint.name, reportedPort: endpoint.port)
            state.upsertPairedMac(primary, makePrimary: true)
            store.saveSyncState(state)
            tokens.saveToken(token, for: macID)

            let manager = launchStrict()
            sampleTime = sampleTime.addingTimeInterval(10)
            XCTAssertTrue(manager.telemetryStore.append(
                YapResourceSample(timestamp: sampleTime, memoryMB: 42, cpuPercent: 1.5, activity: .idle)))
            let beforeSyncedAt = manager.telemetrySync.lastSyncedAt
            let replacementToken = String(format: "%064x", status)
            mac.grantToken = replacementToken
            mac.extras = ["/v1/telemetry": status]
            mac.onRequest = { [self] path in
                guard path == "/v1/telemetry" else { return }
                mac.onRequest = { _ in }
                // Pause automatic post-sync telemetry during re-pair so only the old token's
                // late response is exercised before we assert no stale state leaked through.
                var settings = store.loadSettings()
                settings.syncDiagnosticLogsToMac = false
                store.saveSettings(settings)
                let repair = Task { try? await manager.pair(with: endpoint, pin: "731904") }
                await settle { manager.pairingMatchCode != nil }
                manager.answerPairingMatch(true)
                await settle { tokens.loadToken(for: macID) == replacementToken }
                _ = await repair.value
            }
            let sent = await manager.flushResourceTelemetry(reason: .manual)
            mac.onRequest = { _ in }
            await letTheRestGo()
            XCTAssertFalse(sent, "\(status)")
            XCTAssertEqual(manager.primaryMac?.id, macID, "\(status)")
            XCTAssertNil(manager.peerUpdateRequirement, "\(status)")
            XCTAssertNil(manager.telemetrySync.lastFailure, "\(status)")
            XCTAssertEqual(manager.telemetrySync.lastSyncedAt, beforeSyncedAt, "\(status)")
            // Re-enable telemetry and confirm the new pairing has a clean slate (no stale 404
            // unsupported pause, no stale 426 hold, and the sample was not falsely watermarked by 200).
            var restoredSettings = store.loadSettings()
            restoredSettings.syncDiagnosticLogsToMac = true
            store.saveSettings(restoredSettings)
            mac.extras = ["/v1/telemetry": 200]
            let afterRepair = await manager.flushResourceTelemetry(reason: .afterSync)
            XCTAssertTrue(afterRepair, "new pairing must flush cleanly after old token's \(status)")
            XCTAssertNotNil(manager.telemetrySync.lastSyncedAt, "\(status)")
        }
        mac.grantToken = nil
        mac.grantMacName = "MacBook"
    }

    /// Something else that went to the Mac failed while a sync asked it: that answer is from before.
    func testASyncAsksAgainWhenTheMacWasForgottenMeanwhile() async throws {
        for isForgottenEveryTime in [false, true] {
            let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
            let manager = launchStrict(versions)
            mac.updates = [report(.idle, "0.1.90")]
            let asked = count("/v1/update/status"), synced = mac.syncs.count
            let token = token
            mac.onRequest = { path in
                guard path == "/v1/update/status",
                      isForgottenEveryTime || self.count(path) == asked + 1 else { return }
                versions.forget(token: token)
            }
            await manager.syncNow(full: true)
            mac.onRequest = { _ in }
            XCTAssertEqual(count("/v1/update/status"), asked + 2)
            XCTAssertEqual(mac.syncs.count, synced + (isForgottenEveryTime ? 0 : 1))
            XCTAssertEqual(versions.isVerified(endpoint, token: token), !isForgottenEveryTime)
            XCTAssertNil(manager.peerUpdateRequirement)
        }
    }

    func testTheMacIsUpdatedFromHereAndSyncingGoesOn() async throws {
        let old = YapSyncPeerInfo(role: .mac, appVersion: "0.1.90", syncCompatibilityVersion: 1, updateCapable: true)
        mac.updates = [report(.idle, "0.1.90", peer: old)]
        let manager = launchStrict()
        await manager.syncNow(full: true)
        XCTAssertEqual(manager.peerUpdateRequirement?.canTriggerRemoteUpdate, true)

        mac.updates = [
            report(.checking, "0.1.90", peer: old), report(.downloading, "0.1.90", peer: old, available: "0.1.91"),
            report(.readyToInstall, "0.1.90", peer: old, available: "0.1.91"), nil, nil, report(.idle, "0.1.91"),
        ]
        manager.updateMac()
        manager.updateMac()
        await settle { manager.remoteMacUpdateState == .updated(version: "0.1.91") && manager.activity == .idle }
        XCTAssertEqual(paths().filter { $0 == "/v1/update/trigger" }.count, 1)
        XCTAssertNil(manager.peerUpdateRequirement)
        XCTAssertEqual(mac.syncs.count, 1, "by itself")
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

    // MARK: - Pairing with a Mac nearby

    /// The whole of it, as the pairing sheet does it: nothing is kept, and nothing is sent but the
    /// pairing itself, before the user has said that the numbers are the same.
    func testAMacNearbyIsKeptOnlyOnceTheNumbersAreTheSame() async throws {
        let nearby = YapSyncEndpoint(bonjourName: "MacBook")
        var state = store.loadSyncState()
        state.removePairedMac(id: macID)
        store.saveSyncState(state)
        tokens.deleteToken(for: macID)
        let (manager, _) = launch()
        XCTAssertFalse(manager.isPaired)
        // Whether the pairing could carry an ID, each time one is due.
        var due: [Bool] = []
        manager.onYapperIDDue = { [unowned manager] in
            XCTAssertTrue(!due.isEmpty || !self.mac.requests.contains { $0.path == "/v1/sync" })
            due.append(manager.pairedMacs.first.map { YapperHandoffClient.canHandOff(to: $0) && !$0.token.isEmpty } ?? false)
        }

        for same in [false, true] {
            let pairing = Task { try await manager.pair(with: nearby, pin: "731904") }
            await settle { manager.pairingMatchCode != nil }
            await settle { self.mac.codes.count == (same ? 2 : 1) }
            XCTAssertEqual(manager.pairingMatchCode, mac.codes.last)
            XCTAssertFalse(manager.isPaired)
            XCTAssertTrue(store.loadSyncState().macs.isEmpty)
            XCTAssertFalse(mac.requests.contains { $0.path == "/v1/sync" })
            manager.answerPairingMatch(same)
            let result = await pairing.result
            XCTAssertNil(manager.pairingMatchCode)
            guard same else {
                XCTAssertThrowsError(try result.get())
                XCTAssertFalse(manager.isPaired)
                XCTAssertEqual(pins.count, 0)
                continue
            }
            let id = try result.get()
            XCTAssertEqual(tokens.loadToken(for: id), token)
        }
        XCTAssertEqual(due.first, true, "the ID does not wait for the sync")
        let kept = try XCTUnwrap(store.loadSyncState().primaryMac)
        XCTAssertTrue(kept.e2eeRequired)
        XCTAssertNotNil(kept.macE2EEPubKey)
        XCTAssertNil(kept.lastHost)
        XCTAssertEqual(kept.endpointCandidates(), [nearby])
        XCTAssertEqual(pins.count, 1)
        XCTAssertTrue(mac.requests.contains { $0.path == "/v1/sync" }, "synced right away")

        // The Keychain lost the pin, and the first thing after launch is a request.
        pins = Pins()
        let relaunched = launch().manager
        XCTAssertEqual(pins.count, 1)
        await relaunched.syncNow(full: false)
        XCTAssertEqual(relaunched.activity, .idle)
        for request in mac.requests {
            XCTAssertNotEqual(request.path, "/v1/pair")
            XCTAssertFalse(request.headers["Authorization"]?.hasPrefix("Bearer") == true, request.path)
        }
    }

    /// A Mac that was paired before pairings were encrypted from the start, paired once more: still the same
    /// Mac, still the primary, and now one that an ID may go to, without opening anything else.
    func testAnOldPairingMadeAgainCanCarryAnIDAtOnce() async throws {
        let (manager, _) = launch()
        let old = try XCTUnwrap(manager.pairedMacs.first)
        XCTAssertFalse(YapperHandoffClient.canHandOff(to: old))
        mac.grantMacName = "Mac Studio"
        var due: [Bool] = []
        manager.onYapperIDDue = { [unowned manager] in
            due.append(manager.pairedMacs.first.map(YapperHandoffClient.canHandOff) ?? false)
        }
        let pairing = Task { try await manager.pair(with: self.endpoint, pin: "731904") }
        await settle { manager.pairingMatchCode != nil }
        XCTAssertEqual(due, [], "not before the numbers are the same")
        manager.answerPairingMatch(true)
        let id = try await pairing.value
        XCTAssertEqual(id, macID)
        XCTAssertEqual(manager.pairedMacs.map(\.id), [macID])
        XCTAssertEqual(manager.primaryMac?.id, macID)
        XCTAssertEqual(due.first, true)
        XCTAssertFalse(due.contains(false))
    }

    // MARK: - Linux servers

    private func add(_ manager: YapSyncManager, serverOnly: Bool = true, key: Data? = nil) async throws -> UUID {
        let pairing = Task { try await manager.pair(with: endpoint, pin: "731904", serverOnly: serverOnly, serverKey: key) }
        await settle { manager.pairingMatchCode != nil }
        manager.answerPairingMatch(true)
        return try await pairing.value
    }

    /// Paired from either sheet, it is a place to compute and nothing else: it is no Mac, never the
    /// primary, and is sent nothing to keep, with or without a Mac beside it.
    func testALinuxServerIsNeverSyncedWith() async throws {
        for (hasMac, serverOnly) in [(false, true), (false, false), (true, true)] {
            var state = YapSyncState()
            if hasMac {
                var paired = YapPairedMac(id: macID, macName: "Mac Studio")
                paired.notePairing(via: YapSyncEndpoint(host: "192.168.1.2"), reportedHost: nil, reportedPort: nil)
                state.upsertPairedMac(paired, makePrimary: true)
            }
            store.saveSyncState(state)
            mac = FakeMac(token: token)
            mac.kind = .linuxServer
            mac.grantMacName = "Rig"
            let (manager, _) = launch()
            let id = try await add(manager, serverOnly: serverOnly)

            XCTAssertEqual(manager.primaryMac?.id, hasMac ? macID : nil)
            XCTAssertEqual(manager.isPaired, hasMac)
            XCTAssertEqual(manager.pairedMacs.map(\.id), hasMac ? [macID] : [])
            XCTAssertEqual(manager.computeServers.map(\.macName), ["Rig"])
            XCTAssertEqual(manager.computeServers.first?.token, token)
            XCTAssertEqual(tokens.loadToken(for: id), token)
            if !hasMac { await manager.syncNow(full: true) }
            XCTAssertTrue(mac.requests.allSatisfy { !["/v1/sync", "/v1/vibes", "/v1/logs"].contains($0.path) }, "\(mac.requests.map(\.path))")

            // It is there after a restart, and gone when it is unpaired. Pairing again adds no second one.
            let relaunched = launch().manager
            XCTAssertEqual(relaunched.computeServers.map(\.id), [id])
            let again = try await add(relaunched)
            XCTAssertEqual(again, id)
            XCTAssertEqual(relaunched.computeServers.count, 1)
            relaunched.removeComputeServer(id)
            XCTAssertTrue(store.loadSyncState().servers.isEmpty)
            XCTAssertNil(tokens.loadToken(for: id))
            await settle { self.mac.requests.contains { $0.path == "/v1/unpair" } }
        }
    }

    func testAMacIsNotAddedAsAServerNorAnotherServerThanTheQRCodeNames() async throws {
        store.saveSyncState(YapSyncState())
        let (manager, _) = launch()
        await assertThrows { _ = try await self.add(manager) }
        XCTAssertTrue(manager.pairedMacs.isEmpty && manager.computeServers.isEmpty)
        mac.kind = .linuxServer
        do {
            _ = try await manager.pair(with: endpoint, pin: "731904", serverOnly: true, serverKey: Data(count: 32))
            XCTFail("another server than the code names")
        } catch { XCTAssertEqual(error as? YapPeerSyncError, .unauthenticatedRefusal) }
        XCTAssertTrue(manager.computeServers.isEmpty)
    }

    private func assertThrows(_ work: () async throws -> Void, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("did not throw", line: line)
        } catch {}
    }

    /// Where a dictation goes under Privacy Lock: nowhere, until it is allowed, and then only there.
    func testTheLockDecidesWhereADictationGoes() async throws {
        mac.kind = .linuxServer
        let (manager, _) = launch()
        let server = try await add(manager)
        func route(_ change: (inout YapSettings) -> Void) -> [UUID] {
            var settings = YapSettings()
            change(&settings)
            XCTAssertTrue(store.saveSettings(settings, explicitUnlock: true))
            manager.setPrivacyLocked(settings.privacyLockEnabled)
            return manager.computeRoute.macs.map(\.id)
        }
        XCTAssertEqual(route { _ in }, [macID, server])
        XCTAssertEqual(route { $0.privacyLockEnabled = true }, [])
        XCTAssertEqual(route { $0.privacyLockEnabled = true; $0.lockAllowsComputeServers = true }, [server])
        XCTAssertEqual(route { $0.privacyLockEnabled = true; $0.lockAllowsPairedMacs = true }, [macID])
        XCTAssertFalse(manager.route(for: .meetingTitle).usesMac, "no switch lets a saved meeting out")

        // On in the app and not saved yet: as good as saved.
        XCTAssertEqual(route { _ in }, [macID, server])
        XCTAssertTrue(manager.route(for: .meetingTitle).usesMac)
        manager.setPrivacyLocked(true)
        XCTAssertEqual(manager.computeRoute.macs.map(\.id), [])
        XCTAssertFalse(manager.route(for: .meetingTitle).usesMac)

        // Nothing goes out, whoever was chosen, and that is no error.
        _ = route { $0.privacyLockEnabled = true }
        manager.updateComputePreference { $0.choose(.specificMac(server)); $0.fallbackToDeviceIfUnavailable = false }
        let before = mac.requests.count
        let outcome = await manager.offloadDictation(samples16k: [Float](repeating: 0.1, count: 16_000), deadline: 5)
        XCTAssertEqual(outcome, .runOnDevice)
        XCTAssertEqual(mac.requests.count, before)
        XCTAssertNil(manager.openThinClientStream(mode: .dictation))

        // Damaged settings are the lock, and what was allowed under it counts for nothing.
        XCTAssertEqual(route { $0.lockAllowsComputeServers = true }, [server], "that one was chosen")
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.lastPathComponent.contains("settings") && file.pathExtension == "json" { try Data("{".utf8).write(to: file) }
        XCTAssertEqual(manager.computeRoute.macs.map(\.id), [])
    }

    // MARK: - Reach

    private func selected(_ text: String) -> Data {
        Data(#"{"ok":true,"text":"\#(text)","sourceMacName":"Studio","charCount":5,"truncated":false,"capturedAt":1766200000,"reason":null}"#.utf8)
    }

    func testTheSelectionOfTheMacIsKeptForTheKeyboardAndGoesWithTheLock() async throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let manager = try await launchPinned(), kept = YapVoiceMagicStore<YapReachSelectionPayload>(store: store)
        manager.setPrivacyLocked(false)
        mac.selection = selected("Ship the beta")
        guard case .selection(let payload) = try await manager.fetchSelection() else { return XCTFail("nothing") }
        XCTAssertEqual(payload.text, "Ship the beta")
        XCTAssertEqual(kept.load(isPrivacyLocked: false), payload)
        let request = try XCTUnwrap(mac.requests.last { $0.path == YapRemoteMacAPI.selectionPath })
        XCTAssertFalse(request.headers["Authorization"]?.hasPrefix("Bearer") == true, "sealed like everything else")

        // A Mac that declines takes away what the last one left.
        mac.selection = Data(#"{"ok":false,"text":null,"sourceMacName":"Studio","charCount":0,"truncated":false,"capturedAt":1,"reason":"secureField"}"#.utf8)
        let declined = try await manager.fetchSelection()
        XCTAssertEqual(declined, .declined(.secureField))
        XCTAssertNil(kept.load(isPrivacyLocked: false))

        mac.selection = selected("Ship the beta")
        _ = try await manager.fetchSelection()
        manager.setPrivacyLocked(true)
        XCTAssertNil(kept.load(isPrivacyLocked: false), "gone from the file, and not only hidden")
    }

    func testTheSelectionIsNotAskedForNorKeptUnderTheLock() async throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let manager = try await launchPinned(), kept = YapVoiceMagicStore<YapReachSelectionPayload>(store: store)
        mac.selection = selected("Ship the beta")
        manager.setPrivacyLocked(true)
        var outcome = try await manager.fetchSelection()
        XCTAssertEqual(outcome, .privacyLocked)
        XCTAssertEqual(count(YapRemoteMacAPI.selectionPath), 0)

        // On and off again while the Mac answers.
        manager.setPrivacyLocked(false)
        mac.onRequest = { path in
            guard path == YapRemoteMacAPI.selectionPath else { return }
            manager.setPrivacyLocked(true)
            manager.setPrivacyLocked(false)
        }
        outcome = try await manager.fetchSelection()
        XCTAssertEqual(outcome, .privacyLocked)
        XCTAssertNil(kept.load(isPrivacyLocked: false))
        mac.onRequest = { _ in }

        // Only saved, or not to be read: nobody has told the manager.
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        let asked = count(YapRemoteMacAPI.selectionPath)
        outcome = try await manager.fetchSelection()
        XCTAssertEqual(outcome, .privacyLocked)
        try Data("{".utf8).write(to: folder.appendingPathComponent("yap.shared.settings.v1.json"))
        outcome = try await manager.fetchSelection()
        XCTAssertEqual(outcome, .privacyLocked)
        XCTAssertEqual(count(YapRemoteMacAPI.selectionPath), asked)
    }

    /// A pairing that was never sealed, with a Mac that cannot: it still syncs, and what is selected
    /// on it is not asked for.
    func testTheSelectionIsNotAskedOfAMacThatCannotEncrypt() async throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let (manager, _) = launch()
        manager.setPrivacyLocked(false)
        mac.selection = selected("Ship the beta")
        mac.cannotSeal = true
        do {
            let outcome = try await manager.fetchSelection()
            XCTFail("\(outcome)")
        } catch { XCTAssertTrue(error is YapComputeFailure, "\(error)") }
        XCTAssertEqual(count(YapRemoteMacAPI.selectionPath), 0)
        XCTAssertNil(YapVoiceMagicStore<YapReachSelectionPayload>(store: store).load(isPrivacyLocked: false))
    }

    // MARK: - Settings that cannot be saved

    /// Pairs a second Mac, gives both an "Away From This Wi-Fi" host, and has another process
    /// hold the settings until what is returned is closed.
    private func launchWithTwoMacsAndLockedSettings() throws -> (manager: YapSyncManager, secondID: UUID, lock: Int32) {
        let secondID = UUID()
        tokens.saveToken(token, for: secondID)
        var second = YapPairedMac(id: secondID, macName: "MacBook")
        second.manualHost = "book.example.ts.net"
        second.manualPort = 50_000
        var state = store.loadSyncState()
        state.upsertPairedMac(second, makePrimary: false)
        XCTAssertTrue(store.saveAwayHost(YapSyncEndpoint(host: "studio.example.ts.net", port: 48_391), in: &state))
        store.saveSyncState(state)
        let manager = launch().manager
        let lock = open(store.settingsLockURL.path, O_RDWR)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        store.settingsLockWait = 0.02
        return (manager, secondID, lock)
    }

    private func settle(until condition: () -> Bool, line: UInt = #line) async {
        for _ in 0..<3_000 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), line: line)
    }

    // MARK: What Is Left Over

    private func said(_ text: String, secondsAgo: TimeInterval) {
        store.appendTurn(YapTranscriptTurn(speaker: "You", text: text, timestamp: Date().addingTimeInterval(-secondsAgo)))
    }

    private var sent: [String] { mac.syncs.flatMap { $0.ambientTurns.map(\.text) } }

    func testEverythingGoesAtOnceWhileNobodyIsListenedFor() async throws {
        let manager = try await launchPinned()
        said("now", secondsAgo: 0)
        await manager.syncNow(full: false)
        XCTAssertEqual(sent, ["now"])
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(mac.syncs.count, 2, "and nothing follows")
    }

    /// Syncs in between do not put it off, and with Auto Sync off nothing said since is sent.
    func testTheRestFollowsWhenItIsOldEnough() async throws {
        for isAutomatic in [true, false] {
            store.saveTurns([])
            let manager = try await launchPinned()
            manager.isAutoSyncEnabled = { isAutomatic }
            manager.settleTime = 8
            let before = mac.syncs.count
            said("old", secondsAgo: 20)
            said("recent", secondsAgo: 2)
            let asked = Date()
            await manager.syncNow(full: true)
            XCTAssertEqual(mac.syncs.count, before + 1)
            XCTAssertEqual(mac.syncs.last?.ambientTurns.map(\.text), ["old"])
            for _ in 0..<3 {
                try await Task.sleep(for: .seconds(1))
                await manager.syncNow(full: true)
            }
            // A turn is saved with its second and no more: not the one of the last sync.
            try await Task.sleep(for: .seconds(1.1))
            said("since", secondsAgo: 0)
            await settle { self.mac.syncs.last?.ambientTurns.contains { $0.text == "recent" } == true }
            XCTAssertLessThan(Date().timeIntervalSince(asked), 25)
            await settle { manager.activity == .idle }
            let count = mac.syncs.count
            try await Task.sleep(for: .seconds(9))
            XCTAssertEqual(mac.syncs.dropFirst(before).contains { $0.ambientTurns.contains { $0.text == "since" } }, isAutomatic)
            if !isAutomatic { XCTAssertEqual(mac.syncs.count, count) }
        }
    }

    /// What is left over is the old primary's: another Mac gets everything anyway, and one that is
    /// gone gets nothing.
    func testNothingFollowsToAMacThatIsNoLongerThePrimary() async throws {
        for isUnpaired in [true, false] {
            let second = pairASecondMac()
            mac.updates = [report(.idle, "0.1.90")]
            store.saveTurns([])
            let manager = launchStrict(over: second.network)
            manager.settleTime = 3
            said("recent", secondsAgo: 0)
            await manager.syncNow(full: true)
            let asked = mac.syncs.count
            XCTAssertFalse(sent.contains("recent"))
            manager.isAutoSyncEnabled = { false }
            if isUnpaired { manager.unpair(macID: macID) } else { manager.setPrimarySyncMac(second.id) }
            await settle { !second.mac.syncs.isEmpty && manager.activity == .idle }
            try await Task.sleep(for: .seconds(5))
            XCTAssertEqual(mac.syncs.count, asked)
            // Its token went with the pairing.
            tokens.saveToken(token, for: macID)
        }
    }

    /// The Mac turns out to need an update while the rest waits: it is called off there and then. The
    /// first sync that works again finds what is owed by itself.
    func testNothingFollowsToAMacThatIsHeld() async throws {
        let versions = YapMacVersionCheck(gate: .strict, localPeer: phone)
        let manager = launchStrict(versions)
        manager.settleTime = 3
        mac.updates = [report(.idle, "0.1.90")]
        said("recent", secondsAgo: 0)
        await manager.syncNow(full: true)
        XCTAssertEqual(manager.activity, .idle)
        let waiting = try XCTUnwrap(manager.leftOverSync)
        let asked = mac.syncs.count

        mac.updates = []
        versions.forgetAll()
        let outcome = await upload(versions)
        XCTAssertEqual(outcome, .updateRequired)
        await settle { manager.peerUpdateRequirement != nil }
        XCTAssertNil(manager.leftOverSync)
        XCTAssertTrue(waiting.isCancelled)
        try await Task.sleep(for: .seconds(5))
        XCTAssertEqual(mac.syncs.count, asked)

        mac.updates = [report(.idle, "0.1.90")]
        await manager.syncNow(full: true)
        XCTAssertNil(manager.peerUpdateRequirement)
        XCTAssertEqual(mac.syncs.count, asked + 1)
    }

    private func assertAway(_ host: String, _ port: Int, line: UInt = #line) {
        let settings = store.loadSettings()
        XCTAssertEqual(settings.macCompanionHost, host, line: line)
        XCTAssertEqual(settings.macCompanionPort, port, line: line)
    }

    func testAnAwayHostThatCouldNotBeSavedIsSavedOnceItCanBe() async throws {
        for unpairs in [true, false] {
            let (manager, secondID, lock) = try launchWithTwoMacsAndLockedSettings()
            var reloads = 0
            manager.onDataMerged = { reloads += 1 }
            if unpairs { manager.unpair(macID: macID) } else { manager.setPrimarySyncMac(secondID) }
            let before = reloads
            assertAway("studio.example.ts.net", 48_391)
            // The new primary goes by its own host all along.
            XCTAssertEqual(manager.primaryMac?.id, secondID)
            XCTAssertEqual(manager.primaryMac?.manualHost, "book.example.ts.net")
            XCTAssertEqual(manager.state.correctingAwayHost(in: store.loadSettings()).macCompanionHost, "book.example.ts.net")
            // Something else is saved in the sync state meanwhile, and one try is refused.
            manager.setComputeEnabled(false, for: secondID)
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(store.loadSyncState().owesAwayHostToSettings, true)
            close(lock)
            await settle { store.loadSettings().macCompanionHost == "book.example.ts.net" }
            await settle { store.loadSyncState().owesAwayHostToSettings == nil }
            assertAway("book.example.ts.net", 50_000)
            XCTAssertEqual(manager.primaryMac?.manualHost, "book.example.ts.net")
            XCTAssertNil(manager.state.owesAwayHostToSettings)
            XCTAssertGreaterThan(reloads, before, "Yap has to take the host over")
            if !unpairs {
                XCTAssertEqual(manager.state.pairedMac(id: macID)?.manualHost, "studio.example.ts.net")
            }
            try await tearDown()
            try await setUp()
        }
    }

    func testAnAwayHostThatCouldNotBeSavedIsSavedAfterYapWasClosed() async throws {
        var (manager, secondID, lock): (YapSyncManager?, UUID, Int32) = try launchWithTwoMacsAndLockedSettings()
        manager?.setPrimarySyncMac(secondID)
        manager = nil
        close(lock)
        let relaunched = launch().manager
        XCTAssertEqual(relaunched.primaryMac?.manualHost, "book.example.ts.net")
        await settle { store.loadSettings().macCompanionHost == "book.example.ts.net" }
        assertAway("book.example.ts.net", 50_000)
    }

    /// Typed in Mac Sync for the Mac that is the primary already, and then once more.
    func testATypedAwayHostOutlivesSettingsThatCannotBeSaved() async throws {
        let (manager, _, lock) = try launchWithTwoMacsAndLockedSettings()
        manager.setAwayHost(YapSyncEndpoint(host: "typed.example.ts.net", port: 40_000), for: macID)
        manager.setAwayHost(YapSyncEndpoint(host: "typed.example.ts.net", port: 41_000), for: macID)
        XCTAssertEqual(manager.primaryMac?.manualHost, "typed.example.ts.net")
        assertAway("studio.example.ts.net", 48_391)
        close(lock)
        await settle { store.loadSettings().macCompanionPort == 41_000 }
        assertAway("typed.example.ts.net", 41_000)
        XCTAssertEqual(manager.primaryMac?.manualPort, 41_000)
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
