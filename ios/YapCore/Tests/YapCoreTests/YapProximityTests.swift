import Network
import XCTest
@testable import YapCore

/// A Mac reached without a network between it and this iPhone: over Apple's peer-to-peer Wi-Fi,
/// by its Bonjour name alone.
final class YapProximityTests: XCTestCase {
    private let bonjour = YapSyncEndpoint(bonjourName: "Raj’s MacBook Pro")
    private let lan = YapSyncEndpoint(host: "192.168.1.20")
    private let tailscale = YapSyncEndpoint(host: "100.101.102.103")

    /// Notes what it was asked and how long it was given. An address in `dead` takes its whole
    /// connect time to fail, on a clock of its own.
    private final class Recorder: YapSyncTransport, @unchecked Sendable {
        struct Call: Equatable {
            var host: String
            var path: String
            var timeout: TimeInterval
            var connectTimeout: TimeInterval
        }

        private let lock = NSLock()
        private var stored: [Call] = []
        private let answer: @Sendable (YapSyncEndpoint, YapHTTPRequest) throws -> YapHTTPResponse

        init(_ answer: @escaping @Sendable (YapSyncEndpoint, YapHTTPRequest) throws -> YapHTTPResponse) {
            self.answer = answer
        }

        var calls: [Call] { lock.withLock { stored } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await send(request, to: endpoint, timeout: timeout, connectTimeout: timeout)
        }

        func send(
            _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval
        ) async throws -> YapHTTPResponse {
            lock.withLock {
                stored.append(Call(host: endpoint.name, path: request.path, timeout: timeout, connectTimeout: connectTimeout))
            }
            return try answer(endpoint, request)
        }
    }

    // MARK: - The connection

    func testOnlyABonjourNameIsDialedPeerToPeer() {
        XCTAssertTrue(YapNetworkTransport.parameters(for: bonjour).includePeerToPeer)
        for endpoint in [lan, tailscale, YapSyncEndpoint(host: "mac.tailnet.ts.net"), YapSyncEndpoint(host: "mac.local")] {
            XCTAssertFalse(YapNetworkTransport.parameters(for: endpoint).includePeerToPeer, endpoint.name)
        }
        guard case .service(let name, let type, let domain, let interface)? = YapNetworkTransport.nwEndpoint(for: bonjour) else {
            return XCTFail("a Bonjour name is dialed as a service")
        }
        XCTAssertEqual(name, bonjour.name)
        XCTAssertEqual(type, YapPeerSyncConstants.bonjourServiceType)
        XCTAssertEqual(domain, "local.")
        XCTAssertNil(interface, "whichever way it is found first")
    }

    func testABonjourConnectionHasTimeToComeUp() {
        func connect(_ requested: TimeInterval, _ endpoint: YapSyncEndpoint, _ timeout: TimeInterval) -> TimeInterval {
            YapProximity.connectTimeout(requested, to: endpoint, timeout: timeout)
        }
        XCTAssertGreaterThanOrEqual(YapProximity.connectFloor, 4)
        XCTAssertEqual(connect(1, bonjour, 8), YapProximity.connectFloor)
        XCTAssertEqual(connect(6, bonjour, 8), 6, "a longer wait is left alone")
        XCTAssertEqual(connect(1, bonjour, 2), 2, "never past the time for the whole request")
        XCTAssertEqual(connect(1, lan, 8), 1)
        XCTAssertEqual(connect(1, tailscale, 8), 1)
        XCTAssertEqual(connect(8, lan, 3), 3)
    }

    func testOnlyABonjourNameMakesAnyoneWaitLonger() {
        XCTAssertEqual(YapProximity.budget(2.5, reaching: [lan, tailscale]), 2.5)
        XCTAssertEqual(YapProximity.budget(2.5, reaching: [lan, bonjour]), YapProximity.connectFloor)
        XCTAssertEqual(YapProximity.budget(8, reaching: [bonjour]), 8)

        XCTAssertEqual(YapPeerSyncClient.pasteBudget(preferring: nil), YapPeerSyncClient.pasteBudget)
        XCTAssertEqual(YapPeerSyncClient.pasteBudget(preferring: tailscale), YapPeerSyncClient.pasteBudget)
        XCTAssertGreaterThan(YapPeerSyncClient.pasteBudget(preferring: bonjour), YapProximity.connectFloor)
    }

    /// The real transport, to a name nobody answers to: not given up on after the second that an
    /// address gets, and not waited for past the time there is.
    func testTheOnlyAddressOfAMacIsGivenTheFloor() async {
        let nobody = YapSyncEndpoint(bonjourName: "yap-test-\(UUID().uuidString)")
        for (timeout, least) in [(6.0, YapProximity.connectFloor), (1.5, 1.5)] {
            let startedAt = Date()
            do {
                _ = try await YapProximity.walk(
                    [nobody], timeout: timeout, connectTimeout: 0.5,
                    isUnreachable: { if case YapPeerSyncError.unreachable = $0 { return true } else { return false } }
                ) { endpoint, left, connect in
                    try await YapNetworkTransport().send(
                        YapHTTPRequest(method: "GET", path: "/v1/ping"), to: endpoint, timeout: left, connectTimeout: connect)
                }
                XCTFail("nobody is there")
            } catch {}
            let took = Date().timeIntervalSince(startedAt)
            XCTAssertGreaterThanOrEqual(took, least - 0.1)
            XCTAssertLessThan(took, timeout + 0.5)
        }
    }

    // MARK: - The caller's own time

    /// Every address but `alive` takes all the time it is given to say nothing.
    private final class DeadAir: YapSyncTransport, @unchecked Sendable {
        struct Call { var host: String; var connectTimeout: TimeInterval; var at: Date }
        private let lock = NSLock()
        private var _calls: [Call] = []
        private let alive: String?
        private let body: String
        var calls: [Call] { lock.withLock { _calls } }

        init(alive: String? = nil, body: String = "{}") {
            self.alive = alive
            self.body = body
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await send(request, to: endpoint, timeout: timeout, connectTimeout: timeout)
        }

        func send(
            _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval
        ) async throws -> YapHTTPResponse {
            lock.withLock { _calls.append(Call(host: endpoint.name, connectTimeout: connectTimeout, at: Date())) }
            if endpoint.name == alive { return YapHTTPResponse(status: 200, body: Data(body.utf8)) }
            try await Task.sleep(for: .seconds(min(timeout, connectTimeout)))
            throw YapPeerSyncError.unreachable("no route")
        }
    }

    private var everyWay: YapPairedMac {
        YapPairedMac(
            macName: "Raj’s MacBook Pro", token: "token", bonjourServiceName: bonjour.name,
            lastHost: lan.name, manualHost: tailscale.name)
    }

    private var bonjourOnly: YapPairedMac {
        YapPairedMac(macName: "Raj’s MacBook Pro", token: "token", bonjourServiceName: bonjour.name)
    }

    func testABonjourNameNeverMakesARequestLongerThanItsCallerSaid() async throws {
        for mac in [everyWay, bonjourOnly] {
            let chunk = YapComputeStreamChunkRequest(sessionId: "s", seq: 0, mode: .dictation, audioBase64: "")
            let finish = YapComputeStreamFinishRequest(sessionId: "s", mode: .dictation, applyPolish: false, language: nil)
            let asks: [(String, TimeInterval, (YapRemoteMacAPI) async throws -> Void)] = [
                ("status", 3, { _ = try await $0.fetchRemoteStatus(from: mac) }),
                ("chunk", 4, { _ = try await $0.sendStreamChunk(chunk, to: mac) }),
                ("finish", 5, { _ = try await $0.finishStream(finish, on: mac, timeout: 5) }),
                ("cancel", 2, { await $0.cancelStream(sessionId: "s", on: mac) })
            ]
            await withTaskGroup(of: Void.self) { group in
                for (name, limit, ask) in asks {
                    let ask = UncheckedAsk(ask: ask)
                    group.addTask {
                        let startedAt = Date()
                        try? await ask.ask(YapRemoteMacAPI(transport: DeadAir()))
                        XCTAssertLessThan(Date().timeIntervalSince(startedAt), limit + 0.4, name)
                    }
                }
            }
        }
    }

    private struct UncheckedAsk: @unchecked Sendable {
        let ask: (YapRemoteMacAPI) async throws -> Void
    }

    /// Bonjour is tried before Tailscale, and is given no more of the three seconds than it was
    /// before it could go over peer-to-peer.
    func testAMacAwayFromHomeIsReachedOverTailscaleInTime() async throws {
        let air = DeadAir(alive: tailscale.name, body: #"{"mode":"idle"}"#)
        let startedAt = Date()
        _ = try await YapRemoteMacAPI(transport: air).fetchRemoteStatus(from: everyWay)
        XCTAssertEqual(air.calls.map(\.host), [bonjour.name, lan.name, tailscale.name])
        for call in air.calls { XCTAssertLessThanOrEqual(call.connectTimeout, YapRemoteMacTiming.connectTimeout) }
        let last = try XCTUnwrap(air.calls.last)
        XCTAssertLessThan(last.at.timeIntervalSince(startedAt), 2 * YapRemoteMacTiming.connectTimeout + 0.5)
    }

    /// On a plane with an old address on file: the name was cut short to try that, and is given
    /// what is left once that has failed.
    func testABonjourNameThatWasCutShortIsTriedAgain() async throws {
        let air = DeadAir()
        let finish = YapComputeStreamFinishRequest(sessionId: "s", mode: .dictation, applyPolish: false, language: nil)
        _ = try? await YapRemoteMacAPI(transport: air).finishStream(finish, on: everyWay, timeout: 6)
        XCTAssertEqual(air.calls.map(\.host), [bonjour.name, lan.name, tailscale.name, bonjour.name])
        XCTAssertGreaterThan(try XCTUnwrap(air.calls.last).connectTimeout, 2)
        XCTAssertLessThanOrEqual(try XCTUnwrap(air.calls.last).connectTimeout, YapProximity.connectFloor)

        // One that says why at once is not asked twice.
        let recorder = Recorder { _, _ in throw YapPeerSyncError.unreachable("refused") }
        _ = try? await YapRemoteMacAPI(transport: recorder).fetchRemoteStatus(from: everyWay)
        XCTAssertEqual(recorder.calls.map(\.host), [bonjour.name, lan.name, tailscale.name])
    }

    /// A dictation's audio, to a Mac found while the user talked: peer-to-peer Wi-Fi may have to
    /// come up again, within that Mac's own time. One that was found this instant is there.
    func testAMacFoundAMomentAgoIsGivenTimeToComeBack() async {
        let route = YapComputeRouter.route(preference: YapComputePreference(), pairedMacs: [bonjourOnly])
        let mac = route.macs.first
        XCTAssertNotNil(mac)
        let ping = Data(#"{"app":"yap","version":"1","macName":"Mac","pairingActive":false}"#.utf8)
        func connectTime(known: YapSyncEndpoint?, deadline: TimeInterval) async -> TimeInterval? {
            let recorder = Recorder { _, request in
                guard request.path == "/v1/ping" else { throw YapPeerSyncError.unreachable("gone") }
                return YapHTTPResponse(status: 200, body: ping)
            }
            _ = await YapComputeOffloader(api: YapMacComputeAPI(transport: recorder)).run(
                route: route, audioSeconds: 2, settings: YapSettings(),
                knownEndpoints: known.flatMap { endpoint in mac.map { [$0.id: endpoint] } } ?? [:],
                deadline: deadline, encode: { _ in Data(count: 64) })
            return recorder.calls.first { $0.path == "/v1/compute/transcribe" }?.connectTimeout
        }
        let remembered = await connectTime(known: bonjour, deadline: 6)
        XCTAssertEqual(remembered, YapProximity.connectFloor)
        let short = await connectTime(known: bonjour, deadline: 2)
        XCTAssertLessThanOrEqual(short ?? .infinity, 2, "never past the deadline")
        for (known, why) in [(nil, "just found"), (tailscale, "no Bonjour name")] as [(YapSyncEndpoint?, String)] {
            let connect = await connectTime(known: known, deadline: 6)
            XCTAssertEqual(connect, YapComputeTiming.connectTimeout, why)
        }
    }

    /// The Mac went away in the middle of a dictation, and nothing that was sent to it comes back
    /// in time, the goodbye included. This iPhone starts reading when its deadline is up.
    func testAStreamIsAbandonedWithoutWaitingForTheMac() async throws {
        let samples = [Float](repeating: 0.1, count: 16_000 * 2)
        for stuckInFinish in [false, true] {
            let cancelled = YapOneAnswer<String>()
            let goodbye = YapOneAnswer<Bool>()
            let stream = YapThinClientStream(macID: UUID(), sessionId: "gone", transport: .init(
                sendChunk: { chunk in
                    if !stuckInFinish {
                        // Hears of being cancelled, as a connection does.
                        do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.give("chunk"); throw error }
                    }
                    return try JSONDecoder().decode(
                        YapComputeStreamChunkResponse.self, from: Data(#"{"sessionId":"gone","seq":\#(chunk.seq)}"#.utf8))
                },
                finish: { _ in
                    do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.give("finish"); throw error }
                    throw YapComputeFailure.timeout
                },
                cancel: { _ in
                    try? await Task.sleep(for: .seconds(3))
                    goodbye.give(true)
                }))
            let startedAt = Date()
            let outcome = await yapWithDeadline(0.5) {
                await stream.append(samples)
                return await stream.finish()
            }
            XCTAssertNil(outcome, "the deadline is up")
            let kept = await stream.abandon(.timeout)
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1.5, "not the three seconds the goodbye takes")
            XCTAssertEqual(kept.count, samples.count)
            let ended = await cancelled.wait()
            XCTAssertEqual(ended, stuckInFinish ? "finish" : "chunk", "what was on its way is not left running")
            let told = await goodbye.wait()
            XCTAssertTrue(told, "the Mac hears of it all the same")
        }
    }

    // MARK: - In the background

    /// Yap can be kept running for hours by a recording. Real rounds of the real poller.
    @MainActor
    func testNoMacIsLookedForInTheBackgroundUnlessItsSessionIsShown() async throws {
        let counter = Recorder { _, _ in YapHTTPResponse(status: 200, body: Data(#"{"mode":"idle"}"#.utf8)) }
        let poller = YapRemoteMacSessionPoller(api: YapRemoteMacAPI(transport: counter))
        let mac = bonjourOnly
        var inBackground = true
        var showsSession = false
        var rounds = 0
        let loop = YapRemoteMacPollLoop(
            isInBackground: { inBackground }, showsSession: { showsSession }, unansweredRounds: { 0 },
            sleep: { _ in try await Task.sleep(for: .milliseconds(5)) },
            round: {
                _ = await poller.poll(macs: [mac], preference: YapRemoteLiveMirrorPreference())
                rounds += 1
            })
        func settle(until done: () -> Bool) async throws {
            for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(done())
        }

        loop.start()
        try await settle { !loop.isRunning }
        XCTAssertEqual(counter.calls.count, 0, "nothing is shown, so nobody is asked")

        // A session is up on the Lock Screen: it is followed, until it is over.
        showsSession = true
        loop.start()
        try await settle { rounds >= 3 }
        XCTAssertTrue(loop.isRunning)
        showsSession = false
        try await settle { !loop.isRunning }
        let asked = counter.calls.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(counter.calls.count, asked)

        // In front again.
        inBackground = false
        loop.start()
        try await settle { counter.calls.count >= asked + 3 }
        // And away.
        inBackground = true
        try await settle { !loop.isRunning }
        loop.stop()

        XCTAssertGreaterThanOrEqual(
            YapRemoteMacPollLoop.interval(isInBackground: true, showsSession: true, unansweredRounds: 0), 15)
        XCTAssertEqual(YapRemoteMacPollLoop.interval(isInBackground: false, showsSession: true, unansweredRounds: 0), 2)
        XCTAssertEqual(YapRemoteMacPollLoop.interval(isInBackground: false, showsSession: false, unansweredRounds: 9), 60)
    }

    // MARK: - Pairing with no network

    /// What a Mac that is on no network answers, as this and earlier builds of it write it.
    /// Pairing itself is in `YapPairingV2Tests`.
    func testPairingWithoutAnAddressKeepsTheBonjourName() throws {
        for host in [nil, #""""#, #""fe80::1c2a:3bff:fe4d:5e6f""#, #""fe80::1%awdl0""#, #""169.254.10.1""#] as [String?] {
            let body = #"{"token":"token","macName":"Raj’s MacBook Pro","port":48391"#
                + (host.map { #","host":\#($0)"# } ?? "") + "}"
            let response = try JSONDecoder().decode(YapSyncPairResponse.self, from: Data(body.utf8))

            var mac = YapPairedMac(macName: response.macName)
            mac.notePairing(via: bonjour, reportedHost: response.host, reportedPort: response.port)
            XCTAssertEqual(mac.bonjourServiceName, bonjour.name)
            XCTAssertEqual(mac.bonjourDomain, "local.")
            XCTAssertNil(mac.lastHost, host ?? "none")
            XCTAssertNil(mac.localEndpoint)
            XCTAssertEqual(mac.endpointCandidates(), [bonjour])

            var state = YapSyncState(deviceId: "iphone-1")
            state.upsertPairedMac(mac, makePrimary: true)
            XCTAssertTrue(state.isPaired)
            XCTAssertEqual(state.endpoint, bonjour, "without one, nothing syncs")
            XCTAssertNil(state.fallbackEndpoint)
            XCTAssertEqual(state.endpointCandidates(), [bonjour])

            // And after Yap was closed.
            let kept = try JSONDecoder().decode(YapSyncState.self, from: JSONEncoder().encode(state))
            XCTAssertEqual(kept.endpointCandidates(), [bonjour])
            XCTAssertEqual(kept.primaryMac?.endpointCandidates(), [bonjour])
        }
    }

    /// Paired at home once, now again on a plane: the address from then is not where the Mac is.
    func testAnAddressFromBeforeIsForgotten() throws {
        for host in [nil, "", "fe80::1%awdl0", "169.254.10.1"] as [String?] {
            var mac = YapPairedMac(macName: "Mac")
            mac.notePairing(via: bonjour, reportedHost: lan.name, reportedPort: nil)
            XCTAssertEqual(mac.endpointCandidates(), [bonjour, lan])
            mac.notePairing(via: bonjour, reportedHost: host, reportedPort: nil)
            XCTAssertNil(mac.lastHost, host ?? "none")
            XCTAssertEqual(mac.endpointCandidates(), [bonjour])
            var state = YapSyncState(deviceId: "iphone-1")
            state.upsertPairedMac(mac, makePrimary: true)
            XCTAssertEqual(state.endpointCandidates(), [bonjour])
        }
    }

    /// As a build before this wrote it down.
    func testALinkLocalAddressOnFileIsNotReadBack() throws {
        for host in ["fe80::1c2a:3bff:fe4d:5e6f", "fe80::1%awdl0", "169.254.10.1"] {
            let link = YapSyncEndpoint(host: host)
            let mac = YapPairedMac(
                macName: "Mac", bonjourServiceName: bonjour.name, lastHost: host, isPrimarySync: true,
                lastWorkingEndpoint: link)
            var state = YapSyncState(
                deviceId: "iphone-1", endpoint: bonjour, fallbackEndpoint: link, lastWorkingEndpoint: link,
                macName: "Mac", isPaired: true)
            state.pairedMacs = [mac]
            var kept = try JSONDecoder().decode(YapSyncState.self, from: JSONEncoder().encode(state))
            XCTAssertEqual(kept.endpointCandidates(), [bonjour], host)
            kept.reconcilePairedMacs()
            XCTAssertNil(kept.primaryMac?.lastHost)
            XCTAssertEqual(kept.primaryMac?.endpointCandidates(), [bonjour], host)
        }
        // Everything else of it is.
        var full = YapSyncState(
            deviceId: "iphone-1", endpoint: bonjour, fallbackEndpoint: lan, lastWorkingEndpoint: tailscale, macName: "Mac",
            isPaired: true, lastSyncedAt: 1, lastServerTime: 2, lastPushedAt: 3, lastErrorMessage: "no",
            deletedDictationIds: [UUID()], autoFilledTailscaleHost: tailscale.name)
        full.deletedTurnIds = [UUID()]
        full.owesAwayHostToSettings = true
        full.pairedMacs = [YapPairedMac(macName: "Mac", lastHost: lan.name, pairedAt: Date(timeIntervalSince1970: 5))]
        XCTAssertEqual(try JSONDecoder().decode(YapSyncState.self, from: JSONEncoder().encode(full)), full)
    }

    func testAnAddressThatLastsIsStillKept() {
        for host in ["192.168.1.20", "100.101.102.103", "fd7a:115c:a1e0::1", "feb-mac.local"] {
            var mac = YapPairedMac(macName: "Mac")
            mac.notePairing(via: bonjour, reportedHost: host, reportedPort: nil)
            XCTAssertEqual(mac.lastHost, host)
        }
    }

    /// Paired at home, last reached over Tailscale, now on a plane: the name is still tried.
    func testTheBonjourNameStaysAmongTheAddresses() {
        var mac = YapPairedMac(macName: "Raj’s MacBook Pro")
        mac.notePairing(via: bonjour, reportedHost: lan.name, reportedPort: nil)
        mac.manualHost = tailscale.name
        mac.lastWorkingEndpoint = tailscale
        XCTAssertEqual(mac.endpointCandidates(), [tailscale, bonjour, lan])

        var state = YapSyncState(deviceId: "iphone-1")
        state.upsertPairedMac(mac, makePrimary: true)
        XCTAssertEqual(state.endpointCandidates(extra: tailscale), [tailscale, bonjour, lan])
    }

    /// Nothing here asks what the iPhone is connected to: peer-to-peer Wi-Fi works with none.
    func testNothingWaitsForAWiFiNetwork() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for path in [
            "YapCore/Sources/YapCore/YapPeerSync.swift", "Yap/Services/YapSyncManager.swift",
            "Yap/Services/YapMacComputeClient.swift", "Yap/Services/YapVisualMediaSync.swift"
        ] {
            let source = try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            for guardian in ["NWPathMonitor", "requiredInterfaceType", "prohibitedInterfaceTypes", "SCNetworkReachability"] {
                XCTAssertFalse(source.contains(guardian), "\(path): \(guardian)")
            }
        }
    }
}
