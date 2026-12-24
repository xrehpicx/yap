import XCTest
@testable import YapCore

/// Linux compute servers on the iPhone, and what Privacy Lock lets out.
final class YapComputeServerTests: XCTestCase {
    private let mac = YapPairedMac(macName: "Mac Studio", token: "m", lastHost: "10.0.0.2", isPrimarySync: true)
    private let server = YapPairedMac(macName: "Rig", token: "s", lastHost: "10.0.0.9", kind: .linuxServer)
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-server-tests-\(UUID().uuidString)")
        suite = "yap.server.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }

    private func store() -> YapSharedStore { YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false) }

    // MARK: - Never a Mac

    func testAServerIsNeverAmongWhatIsSyncedWith() throws {
        var state = YapSyncState()
        state.upsertPairedMac(server, makePrimary: true)
        XCTAssertTrue(state.macs.isEmpty, "not even when it is asked to be the primary")
        XCTAssertFalse(state.isPaired)

        state.upsertComputeServer(server)
        state.upsertComputeServer(mac)
        XCTAssertEqual(state.servers.map(\.id), [server.id], "and a Mac is no server")
        state.reconcilePairedMacs()
        XCTAssertTrue(state.macs.isEmpty)
        XCTAssertNil(state.primaryMac)
        XCTAssertNil(state.primaryMacAccess(tokens: YapInMemoryTokenStore(token: "t")))

        state.upsertPairedMac(mac, makePrimary: false)
        XCTAssertEqual(state.primaryMac?.id, mac.id)
        state.removePairedMac(id: mac.id)
        XCTAssertFalse(state.isPaired, "with the last Mac gone no server takes its place")
        XCTAssertFalse(state.setPrimarySyncMac(id: server.id))

        let saved = try JSONEncoder().encode(state)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(#""token""#))
        let read = try JSONDecoder().decode(YapSyncState.self, from: saved)
        XCTAssertEqual(read.servers.map(\.kind), [.linuxServer])
        XCTAssertTrue(read.macs.isEmpty)
        state.removeComputeServer(id: server.id)
        XCTAssertNil(state.computeServers)
    }

    /// Nothing said is a Mac, as every Mac says nothing. Anything unknown is not read as one.
    func testOnlyWhatSaysNothingIsAMac() throws {
        func ping(_ extra: String) throws -> YapSyncPing {
            try JSONDecoder().decode(YapSyncPing.self, from: Data(#"{"app":"yap","version":"1","macName":"x"\#(extra)}"#.utf8))
        }
        XCTAssertEqual(try ping("").kind, .mac)
        XCTAssertEqual(try ping(#","kind":"linux-server""#).kind, .linuxServer)
        XCTAssertThrowsError(try ping(#","kind":"toaster""#))
        XCTAssertThrowsError(try JSONDecoder().decode(
            YapSyncPairResponse.self, from: Data(#"{"token":"t","macName":"x","kind":"toaster"}"#.utf8)))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(mac), as: UTF8.self).contains("kind"), "a Mac's record is as it was")
    }

    func testMacsAreAskedBeforeServers() {
        let preference = YapComputePreference(macPriorityOrder: [server.id, mac.id])
        XCTAssertEqual(YapComputeRouter.route(preference: preference, pairedMacs: [server, mac]).macs.map(\.id), [mac.id, server.id])
        let chosen = YapComputeRouter.route(preference: YapComputePreference(mode: .specificMac(server.id)), pairedMacs: [mac, server])
        XCTAssertEqual(chosen.macs.map(\.id), [server.id])
    }

    func testTheParityRoutesAreNeverAskedOfAServer() {
        let fleet = YapMacParityFleet(route: YapComputeRoute(macs: [mac, server]), statuses: [])
        XCTAssertEqual(fleet.macs.map(\.id), [mac.id])
    }

    func testAServerIsAskedForWhatItHas() {
        var one = server
        XCTAssertTrue(one.does(.dictation) && one.does(.meetingTitle), "until it has said")
        one.capabilities = YapMacComputeCapabilities(enabled: true, macName: "Rig", asrModel: "", llmModel: "gemma", llmEnabled: true)
        XCTAssertFalse(one.does(.dictation))
        XCTAssertTrue(one.does(.meetingTitle))
        one.capabilities = YapMacComputeCapabilities(enabled: true, macName: "Rig", asrModel: "whisper", llmEnabled: false)
        XCTAssertTrue(one.does(.dictation))
        XCTAssertFalse(one.does(.meetingTitle))
    }

    // MARK: - Privacy Lock

    func testTheLockLetsNothingOutUntilItIsAllowed() {
        let store = store()
        XCTAssertTrue(store.saveSettings(YapSettings()))
        XCTAssertTrue(store.loadComputeLockGate().allows(mac) && store.loadComputeLockGate().allows(server))

        var settings = YapSettings(privacyLockEnabled: true)
        XCTAssertTrue(store.saveSettings(settings))
        XCTAssertFalse(store.loadComputeLockGate().allows(mac) || store.loadComputeLockGate().allows(server))

        settings.lockAllowsComputeServers = true
        XCTAssertTrue(store.saveSettings(settings))
        XCTAssertFalse(store.loadComputeLockGate().allows(mac))
        XCTAssertTrue(store.loadComputeLockGate().allows(server))
        settings.lockAllowsComputeServers = false
        settings.lockAllowsPairedMacs = true
        XCTAssertTrue(store.saveSettings(settings))
        XCTAssertTrue(store.loadComputeLockGate().allows(mac))
        XCTAssertFalse(store.loadComputeLockGate().allows(server))
    }

    /// Damaged in any way: locked, and what was allowed before counts for nothing.
    func testSettingsThatCannotBeReadAllowNothing() throws {
        var settings = YapSettings(privacyLockEnabled: false)
        settings.lockAllowsPairedMacs = true
        settings.lockAllowsComputeServers = true
        XCTAssertTrue(store().saveSettings(settings))
        XCTAssertTrue(store().loadComputeLockGate().allows(server))
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.contains("settings") && $0.pathExtension == "json" })
        let whole = try Data(contentsOf: file)
        for damage in ["", "{", "[]", "null", #"{"lockAllowsPairedMacs":true,"lockAllowsComputeServers":true}"#] {
            try Data(damage.utf8).write(to: file)
            XCTAssertEqual(store().loadComputeLockGate(), .closed, damage)
        }
        // Locked by the user, then damaged in one of the two switches alone: that one is off.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: whole) as? [String: Any])
        object["privacyLockEnabled"] = true
        object["lockAllowsComputeServers"] = "yes"
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        XCTAssertFalse(store().loadComputeLockGate().allows(server))
    }

    /// Settings saved by a build from before this are strict.
    func testOlderSettingsAreStrict() throws {
        let old = try JSONDecoder().decode(YapSettings.self, from: Data(#"{"privacyLockEnabled":true}"#.utf8))
        XCTAssertFalse(old.lockAllowsPairedMacs || old.lockAllowsComputeServers)
    }

    /// The lock is looked at before the audio goes out, and again before the text is used.
    func testNothingGoesOutAndNothingComesInUnderTheLock() async {
        let transport = Answering()
        let offloader = YapComputeOffloader(api: YapMacComputeAPI(transport: transport))
        let route = YapComputeRoute(macs: [server], fallsBackToDevice: false)
        func offload(_ maySend: @escaping @Sendable (YapPairedMac) -> Bool) async -> YapComputeOffloadReport {
            await offloader.run(
                route: route, audioSeconds: 1, settings: YapSettings(), maySend: maySend, encode: { _ in Data(count: 32_000) })
        }
        let blocked = await offload { _ in false }
        XCTAssertEqual(blocked.outcome, .runOnDevice, "and no error, though this one was chosen without a fallback")
        XCTAssertEqual(blocked.attempts.map(\.failure), [.privacyLocked])
        XCTAssertTrue(transport.paths.isEmpty)

        // On before it was found, while the audio was packed, and while it was read.
        for after in 1...2 {
            let calls = Counter()
            let late = await offload { _ in calls.next() <= after }
            XCTAssertEqual(late.outcome, .runOnDevice)
            XCTAssertEqual(late.attempts.map(\.failure), [.privacyLocked])
            XCTAssertEqual(transport.paths.contains("/v1/compute/transcribe"), after == 2)
        }
        let open = await offload { _ in true }
        XCTAssertEqual(open.outcome.result?.rawText, "heard")
        XCTAssertEqual(open.outcome.result?.needsLocalFormatting, true)
    }

    func testAStreamEndsWhenTheLockComesOn() async {
        let transport = Answering()
        let calls = Counter()
        let stream = YapThinClientStream(
            macID: server.id, mode: .dictation,
            transport: .remoteMac(server, api: YapRemoteMacAPI(transport: transport), maySend: { calls.next() <= 2 }))
        await stream.append([Float](repeating: 0.1, count: 48_000))
        guard case .fallBack(let samples, let failure) = await stream.finish(applyPolish: true, within: 5) else {
            return XCTFail("it went on")
        }
        XCTAssertEqual(failure, .privacyLocked)
        XCTAssertEqual(samples.count, 48_000, "this iPhone reads all of it")
        XCTAssertEqual(transport.paths.filter { $0 == YapRemoteMacAPI.streamChunkPath }.count, 1)
        XCTAssertFalse(transport.paths.contains(YapRemoteMacAPI.streamFinishPath))
    }

    // MARK: - What Is Still To Do Here

    func testTheRestIsDoneOnThisIPhone() async {
        var options = YapDictationOptions(vocabulary: [YapVocabularyEntry(spokenForm: "clod", replacement: "Claude")])
        let polished = YapDictationPipeline.continuing(
            rawText: "um can you ask clod to ship build 42 today", polishedText: "Can you ask clod to ship build 42 today?", options: options)
        XCTAssertEqual(polished.text, "Can you ask clod to ship build 42 today?")
        XCTAssertFalse(polished.options.smartRewriteEnabled, "it was polished once")
        let done = await YapDictationPipeline.run(polished.text, options: polished.options)
        XCTAssertEqual(done.text, "Can you ask Claude to ship build 42 today?", "the vocabulary never left")

        let raw = "do not ship build 42 today please"
        for bad in ["Ship build 42 today, please.", "Do not ship build 43 today, please.", "Sure! Here is a poem.", nil] {
            let kept = YapDictationPipeline.continuing(rawText: raw, polishedText: bad, options: options)
            XCTAssertEqual(kept.text, raw, bad ?? "none")
            XCTAssertTrue(kept.options.smartRewriteEnabled)
        }
        options.smartRewriteEnabled = false
        XCTAssertEqual(YapDictationPipeline.continuing(rawText: raw, polishedText: "Do not ship build 42 today, please.", options: options).text, raw)
    }

    // MARK: - The QR Code

    func testReadsTheQRCodeAndNothingElse() throws {
        let key = Data((0..<32).map { UInt8($0 * 7 % 256) })
        let text = key.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        func link(_ query: String) -> YapServerPairingLink? { URL(string: "yap://pair-server?\(query)").flatMap(YapServerPairingLink.init) }
        let whole = try XCTUnwrap(link("h=192.168.1.20&ts=100.101.102.103&p=48391&c=012345&k=\(text)&n=Raj%E2%80%99s%20Rig"))
        XCTAssertEqual(whole.endpoints.map(\.name), ["192.168.1.20", "100.101.102.103"])
        XCTAssertEqual(whole.code, "012345")
        XCTAssertEqual(whole.key, key)
        XCTAssertEqual(whole.name, "Raj’s Rig")
        XCTAssertEqual(link("h=rig.local&p=48391&c=012345&k=\(text)")?.name, "Linux server")
        XCTAssertEqual(link("h=rig.local&p=48391&c=012345&k=\(text)&n=A%0AB%E2%80%AEC")?.name, "ABC", "one line, and in order")
        for bad in [
            "p=48391&c=012345&k=\(text)", "h=rig&p=0&c=012345&k=\(text)", "h=rig&p=48391&c=12345&k=\(text)",
            "h=rig&p=48391&c=012345&k=AAAA", "h=rig&p=48391&c=012345", "h=a%20b&p=48391&c=012345&k=\(text)"
        ] { XCTAssertNil(link(bad), bad) }
        XCTAssertNil(YapServerPairingLink(try XCTUnwrap(URL(string: "https://pair-server?h=rig&p=48391&c=012345&k=\(text)"))))
    }

    // MARK: - Stand-Ins

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    private final class Answering: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var paths: [String] { lock.withLock { asked } }
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock { asked.append(request.path) }
            let body: String
            switch request.path {
            case "/v1/ping": body = #"{"app":"yap","version":"1","macName":"Rig","kind":"linux-server"}"#
            case YapRemoteMacAPI.streamChunkPath:
                let chunk = try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: request.body)
                body = #"{"sessionId":"\#(chunk.sessionId)","seq":\#(chunk.seq),"partialText":"","acceptedBytes":1}"#
            default: body = #"{"rawText":"heard","formattedText":"heard"}"#
            }
            return YapHTTPResponse(status: 200, body: Data(body.utf8))
        }
    }
}
