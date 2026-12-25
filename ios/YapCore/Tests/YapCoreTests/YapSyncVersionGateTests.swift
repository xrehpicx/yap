import XCTest

@testable import YapCore

/// Which of a Mac and an iPhone is too old for the other, how that travels, and an update of the Mac
/// followed from here. `native/` compares the two copies of the gate.
final class YapSyncVersionGateTests: XCTestCase {
    private let phone = YapSyncPeerInfo.current(role: .iPhone, appVersion: "0.1.87 (20)")
    private let mac = YapSyncPeerInfo.current(role: .mac, appVersion: "0.1.90", updateCapable: true)
    private let gate = YapSyncVersionGate.strict

    // MARK: The gate

    func testTheCurrentTwoSync() {
        XCTAssertGreaterThanOrEqual(YapSyncVersionGate.currentSyncVersion, YapSyncVersionGate.minPeerSyncVersion)
        XCTAssertEqual(gate.evaluate(local: phone, peer: mac, peerRole: .mac), .compatible)
        XCTAssertEqual(gate.evaluate(local: mac, peer: phone, peerRole: .iPhone), .compatible)
    }

    func testAMacThatSaysNothingIsFromBeforeThis() {
        let expected = YapSyncCompatibility.peerTooOld(
            peerRole: .mac, peerVersion: nil, requiredVersion: "0.1.90", canTriggerRemoteUpdate: false)
        XCTAssertEqual(gate.evaluate(local: phone, peer: nil, peerRole: .mac), expected)
        XCTAssertEqual(gate.evaluate(local: phone, peer: YapSyncPeerInfo(role: .mac), peerRole: .mac), expected)
        XCTAssertEqual(YapSyncVersionGate.lenient.evaluate(local: phone, peer: nil, peerRole: .mac), .compatible)
        XCTAssertEqual(
            gate.evaluate(local: mac, peer: nil, peerRole: .iPhone),
            .peerTooOld(peerRole: .iPhone, peerVersion: nil, requiredVersion: "Build 20", canTriggerRemoteUpdate: false))
    }

    func testEachEndNamesTheSameOne() {
        // A release from the future that no longer syncs with this one.
        let newPhone = YapSyncPeerInfo(
            role: .iPhone, appVersion: "0.3 (40)", syncCompatibilityVersion: 3, minPeerSyncVersion: 3, minPeerAppVersion: "0.3.0")
        XCTAssertEqual(
            gate.evaluate(local: newPhone, peer: mac, peerRole: .mac),
            .peerTooOld(peerRole: .mac, peerVersion: "0.1.90", requiredVersion: "0.3.0", canTriggerRemoteUpdate: true))
        XCTAssertEqual(
            gate.evaluate(local: mac, peer: newPhone, peerRole: .iPhone),
            .selfTooOld(localRole: .mac, localVersion: "0.1.90", requiredVersion: "0.3.0"))
        // One that still takes the older one is fine for both.
        let kind = YapSyncPeerInfo(role: .iPhone, syncCompatibilityVersion: 3, minPeerSyncVersion: 2)
        XCTAssertEqual(gate.evaluate(local: mac, peer: kind, peerRole: .iPhone), .compatible)
        XCTAssertEqual(gate.evaluate(local: kind, peer: mac, peerRole: .mac), .compatible)
    }

    /// A Mac's 0.1.90 and an iPhone's 0.1.87 (20) are from the same day.
    func testAppVersionsAreNeverCompared() {
        var odd = mac
        for version in [nil, "", "0.0.1", "99", "dev"] as [String?] {
            odd.appVersion = version
            XCTAssertEqual(gate.evaluate(local: phone, peer: odd, peerRole: .mac), .compatible)
        }
    }

    // MARK: On the wire

    func testHeadersAndBonjourAndJSONSayTheSame() throws {
        let lowered = Dictionary(uniqueKeysWithValues: phone.headers.map { ($0.key.lowercased(), $0.value) })
        let heard = try XCTUnwrap(YapSyncPeerInfo(headers: lowered))
        XCTAssertEqual(heard.role, .iPhone)
        XCTAssertEqual(heard.appVersion, "0.1.87 (20)")
        XCTAssertEqual(gate.evaluate(local: mac, peer: heard, peerRole: .iPhone), .compatible)
        XCTAssertNil(YapSyncPeerInfo(headers: ["user-agent": "Yap-iOS/1"]))
        XCTAssertEqual(YapSyncPeerInfo(macBonjourFields: mac.bonjourFields), mac)
        XCTAssertEqual(YapSyncPeerInfo(macBonjourFields: ["v": "1"]), YapSyncPeerInfo(role: .mac))
        XCTAssertEqual(try JSONDecoder().decode(YapSyncPeerInfo.self, from: JSONEncoder().encode(mac)), mac)
    }

    /// A ping and a Bonjour record are anyone's to make up, and this is shown on screen.
    func testWhatItSaysIsKeptToAVersion() throws {
        let raw = #"{"role":"mac","appVersion":"0.1‮.90<script>\n\#(String(repeating: "9", count: 400))","syncCompatibilityVersion":-4,"minPeerSyncVersion":"x","updateCapable":"yes"}"#
        let heard = try JSONDecoder().decode(YapSyncPeerInfo.self, from: Data(raw.utf8))
        XCTAssertEqual(heard.appVersion?.count, 32)
        XCTAssertEqual(heard.appVersion?.hasPrefix("0.1.90script9"), true)
        XCTAssertNil(heard.syncCompatibilityVersion)
        XCTAssertNil(heard.minPeerSyncVersion)
        XCTAssertFalse(heard.updateCapable)
    }

    func testAnOlderMacsAnswersStillRead() throws {
        let ping = try JSONDecoder().decode(YapSyncPing.self, from: Data(#"{"app":"yap","version":"1","macName":"Mac","pairingActive":false}"#.utf8))
        XCTAssertNil(ping.peer)
        let odd = try JSONDecoder().decode(YapSyncResponse.self, from: Data(#"{"serverTime":1,"macName":"Mac","peer":7}"#.utf8))
        XCTAssertEqual(odd.serverTime, 1)
    }

    // MARK: 426

    func testOnlyA426AboutVersionsIsAboutVersions() throws {
        let body = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update Yap on this phone", peer: mac))
        XCTAssertThrowsError(try YapPeerSyncClient.check(YapHTTPResponse(status: 426, body: body))) {
            XCTAssertEqual($0 as? YapPeerSyncError, .updateRequired(self.mac))
        }
        let other = Data(#"{"error":"Update Yap on your iPhone to sync with a Mac nearby."}"#.utf8)
        XCTAssertThrowsError(try YapPeerSyncClient.check(YapHTTPResponse(status: 426, body: other))) {
            XCTAssertEqual(($0 as? YapPeerSyncError)?.diagnosticCode, "http_426")
        }
        // A photo waits for the update. It is not one the Mac will never take.
        let upload = YapVisualMediaClient.outcome(for: YapHTTPResponse(status: 426, body: body), sentID: "a")
        XCTAssertEqual(upload, .updateRequired)
        XCTAssertTrue(upload.shouldRetry)
        XCTAssertFalse(upload.mayHaveArrived)
        XCTAssertEqual(
            YapVisualMediaClient.outcome(for: YapHTTPResponse(status: 426, body: other), sentID: "a"), .unsupported)
    }

    // MARK: Every request says it

    private final class Recorder: YapSyncTransport, @unchecked Sendable {
        var sent: [YapHTTPRequest] = []
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            sent.append(request)
            return YapHTTPResponse(status: 404)
        }
    }

    private struct NoPins: YapE2EEPinStoring {
        func hasPin(_ id: UUID) throws -> Bool { false }
        func savePin(_ id: UUID) throws {}
    }

    func testAPairedRequestCarriesTheVersionAndAPingDoesNot() async throws {
        let wire = Recorder()
        let client = YapPeerSyncClient(transport: YapPhoneSyncE2EETransport(base: wire, pins: NoPins(), identity: phone))
        let address = YapSyncEndpoint(host: "192.168.1.20")
        _ = try? await client.ping(address)
        let report = try await client.macUpdateStatus(address, token: "t")
        XCTAssertNil(report, "404: a Mac from before this")
        XCTAssertEqual(wire.sent.map(\.path), ["/v1/ping", "/v1/update/status"])
        XCTAssertTrue(wire.sent[0].headers.isEmpty)
        XCTAssertEqual(wire.sent[1].headers["X-Yap-Sync-Version"], "2")
        XCTAssertEqual(wire.sent[1].headers["Authorization"], "Bearer t")
    }

    // MARK: Photos and Mac parity

    /// A Mac that says it runs `peer`, or nothing for one from before that was asked.
    private final class Wire: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [(host: String, request: YapHTTPRequest)] = []
        private var _peer: YapSyncPeerInfo?
        private var _answer: (YapHTTPRequest) throws -> YapHTTPResponse = { _ in YapHTTPResponse(status: 500) }
        private var _whileAsked: () -> Void = {}

        init(_ peer: YapSyncPeerInfo?) { _peer = peer }
        var peer: YapSyncPeerInfo? { get { lock.withLock { _peer } } set { lock.withLock { _peer = newValue } } }
        var answer: (YapHTTPRequest) throws -> YapHTTPResponse {
            get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } }
        }
        var whileAsked: () -> Void { get { lock.withLock { _whileAsked } } set { lock.withLock { _whileAsked = newValue } } }
        /// Hosts that cannot be reached.
        let down: Set<String> = ["10.0.0.9"]

        var paths: [String] { lock.withLock { _sent.map(\.request.path) } }
        /// All that had something of the user's in it.
        var payloads: [YapHTTPRequest] {
            lock.withLock { _sent.map(\.request) }.filter { ![YapMacUpdateReport.statusPath, "/v1/ping"].contains($0.path) }
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            if down.contains(endpoint.name) { throw YapPeerSyncError.unreachable("") }
            lock.withLock { _sent.append((endpoint.name, request)) }
            if request.path == "/v1/ping" {
                return YapHTTPResponse(
                    status: 200, body: try JSONEncoder().encode(YapSyncPing(macName: "Mac", pairingActive: false)))
            }
            guard request.path == YapMacUpdateReport.statusPath else { return try answer(request) }
            whileAsked()
            guard let peer else { return YapHTTPResponse(status: 404) }
            return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapMacUpdateReport(
                status: .idle, currentVersion: peer.appVersion ?? "", message: "", peer: peer)))
        }
    }

    /// What was told to whoever holds the syncing, which is the sync manager.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(token: String, requirement: YapPeerUpdateRequirement)] = []
        var sides: [YapPeerUpdateRequirement.Side] { lock.withLock { all.map(\.requirement.side) } }
        var tokens: Set<String> { lock.withLock { Set(all.map(\.token)) } }
        func note(_ token: String, _ requirement: YapPeerUpdateRequirement) {
            lock.withLock { all.append((token, requirement)) }
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    }

    private func strictCheck(_ told: Told = Told(), clock: Clock = Clock()) -> YapMacVersionCheck {
        let check = YapMacVersionCheck(gate: .strict, localPeer: phone, now: { clock.now })
        check.onMismatch { told.note($0, $1) }
        return check
    }

    private let address = YapSyncEndpoint(host: "192.168.1.20")
    private let away = YapSyncEndpoint(host: "10.0.0.9")
    private var photo: YapMediaUploadRequest {
        YapMediaUploadRequest(moment: YapVisualMoment(capturedAt: Date(timeIntervalSince1970: 1), kind: .whiteboard), jpegData: Data([1, 2, 3]))
    }
    private var studio: YapPairedMac {
        YapPairedMac(macName: "Studio", token: "t", lastHost: address.name)
    }
    private let oldMac = YapSyncPeerInfo(role: .mac, appVersion: "0.1.89", syncCompatibilityVersion: 1, updateCapable: true)

    private static func saved(_ request: YapHTTPRequest) throws -> YapHTTPResponse {
        let id = try JSONDecoder().decode(YapMediaUploadRequest.self, from: request.body).id
        return YapHTTPResponse(status: 200, body: Data(#"{"id":"\#(id)","saved":true}"#.utf8))
    }

    /// The app's own asks. One that does not would send photos before anything is known.
    func testTheAppsPhotosAskFirst() {
        XCTAssertTrue(YapVisualMediaClient().versions === YapMacVersionCheck.standard)
        XCTAssertEqual(YapMacVersionCheck.standard.gate, .strict)
    }

    func testNoPhotoGoesToAMacThatIsTooOldOrSaysNothing() async {
        for peer in [nil, oldMac] {
            let wire = Wire(peer), told = Told()
            wire.answer = Self.saved
            let client = YapVisualMediaClient(transport: wire, versions: strictCheck(told))
            let result = await client.upload(photo, candidates: [away, address], token: "t")
            XCTAssertEqual(result.outcome, .updateRequired)
            XCTAssertFalse(result.outcome.mayHaveArrived)
            XCTAssertEqual(wire.paths, ["/v1/update/status"], "asked, and sent nothing")
            XCTAssertEqual(told.sides, [.mac])
            XCTAssertEqual(told.tokens, ["t"])
        }
    }

    func testNoPhotoGoesToAMacWhoseVersionCannotBeFoundOut() async {
        let wire = Wire(mac)
        let client = YapVisualMediaClient(transport: wire, versions: strictCheck())
        let silent = await client.upload(photo, candidates: [away], token: "t")
        XCTAssertEqual(silent.outcome, .unreachable)
        XCTAssertTrue(wire.payloads.isEmpty)
    }

    func testAPhotoSaysTheVersionAndTheMacIsAskedOnce() async throws {
        let wire = Wire(mac), told = Told(), clock = Clock()
        wire.answer = Self.saved
        let check = strictCheck(told, clock: clock)
        let client = YapVisualMediaClient(transport: wire, versions: check)
        for _ in 0..<3 {
            let result = await client.upload(photo, candidates: [away, address], token: "t")
            XCTAssertEqual(result.outcome, .saved)
        }
        XCTAssertEqual(wire.paths, ["/v1/update/status", "/v1/media", "/v1/media", "/v1/media"])
        for request in wire.payloads {
            XCTAssertEqual(request.headers["X-Yap-Sync-Version"], "2")
            XCTAssertEqual(request.headers["X-Yap-Peer"], "iPhone")
            XCTAssertEqual(request.headers["Authorization"], "Bearer t")
        }
        XCTAssertTrue(told.sides.isEmpty)
        // Another pairing, another address, another time and a reset each ask again.
        XCTAssertFalse(check.isVerified(address, token: "other"))
        XCTAssertFalse(check.isVerified(away, token: "t"))
        XCTAssertTrue(check.isVerified(address, token: "t"))
        clock.now += YapMacVersionCheck.trust
        XCTAssertFalse(check.isVerified(address, token: "t"))
        clock.now -= 1
        XCTAssertTrue(check.isVerified(address, token: "t"))
        check.forgetAll()
        XCTAssertFalse(check.isVerified(address, token: "t"))
    }

    /// The Mac is not what it was when it was asked.
    func testA426OnAPhotoHoldsItAndTheMacIsAskedAgain() async throws {
        let wire = Wire(mac), told = Told()
        let refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: YapSyncPeerInfo(
            role: .mac, appVersion: "0.3", syncCompatibilityVersion: 3, minPeerSyncVersion: 3, minPeerAppVersion: "Build 31")))
        wire.answer = { _ in YapHTTPResponse(status: 426, body: refusal) }
        let check = strictCheck(told)
        let client = YapVisualMediaClient(transport: wire, versions: check)
        let result = await client.upload(photo, candidates: [address], token: "t")
        XCTAssertEqual(result.outcome, .updateRequired)
        XCTAssertEqual(told.sides, [.iPhone])
        XCTAssertFalse(check.isVerified(address, token: "t"))

        // The photo is neither given up on nor put off: it goes with the first pass after the update.
        var planner = YapVisualUploadPlanner()
        let moment = YapVisualMoment(capturedAt: Date(), kind: .whiteboard), now = Date()
        XCTAssertEqual(planner.record(result.outcome, for: moment, now: now), .stop)
        XCTAssertEqual(planner.batch(from: [moment], privacyLockEnabled: false, now: now), [moment])
        XCTAssertNil(planner.retryDelay(for: [moment], privacyLockEnabled: false, now: now), "not by itself")
        wire.answer = Self.saved
        let after = await client.upload(photo, candidates: [address], token: "t")
        XCTAssertEqual(after.outcome, .saved)
        XCTAssertEqual(wire.paths.filter { $0 == "/v1/update/status" }.count, 2)
    }

    /// A Mac that broke off may come back as another Yap.
    func testAFailedRequestMeansAskingAgain() async {
        let wire = Wire(mac), check = strictCheck()
        wire.answer = Self.saved
        let client = YapVisualMediaClient(transport: wire, versions: check)
        _ = await client.upload(photo, candidates: [address], token: "t")
        XCTAssertTrue(check.isVerified(address, token: "t"))
        wire.answer = { _ in throw YapPeerSyncError.timedOut }
        _ = await client.upload(photo, candidates: [address], token: "t")
        XCTAssertFalse(check.isVerified(address, token: "t"))
        wire.peer = oldMac
        let sent = wire.payloads.count
        let result = await client.upload(photo, candidates: [address], token: "t")
        XCTAssertEqual(result.outcome, .updateRequired)
        XCTAssertEqual(wire.payloads.count, sent)
    }

    /// A sync does not go through `send`, and says itself that it failed.
    func testASyncThatFailedMeansThatEverythingAsksAgain() async throws {
        let wire = Wire(mac), check = strictCheck()
        wire.answer = Self.saved
        XCTAssertNil(check.note(mac, from: address, token: "t"))
        XCTAssertNil(check.note(mac, from: away, token: "t"))
        XCTAssertNil(check.note(mac, from: address, token: "other"))
        check.forget(token: "t")
        XCTAssertFalse(check.isVerified(address, token: "t"))
        XCTAssertFalse(check.isVerified(away, token: "t"), "one Mac, whatever its address")
        XCTAssertTrue(check.isVerified(address, token: "other"))
        wire.peer = oldMac
        let sent = await YapVisualMediaClient(transport: wire, versions: check).upload(photo, candidates: [address], token: "t")
        XCTAssertEqual(sent.outcome, .updateRequired)
        let words = await ask(wire, check)
        XCTAssertEqual(words, .failure(.updateRequired(.mac)))
        XCTAssertTrue(wire.payloads.isEmpty)
    }

    /// The Mac answered, and was forgotten before the answer got here: it may be another Yap by now.
    func testAnAnswerFromBeforeTheMacWasForgottenIsAskedForAgain() async {
        for forgetsAll in [false, true] {
            let wire = Wire(mac), told = Told(), check = strictCheck(told), old = oldMac
            wire.answer = Self.saved
            // `whileAsked` runs before the answer is made up, so the first one is still the newer Yap's.
            let asked = Told()
            wire.whileAsked = {
                asked.note("", YapPeerUpdateRequirement(side: .mac, currentVersion: nil, requiredVersion: nil))
                if asked.sides.count == 1 {
                    if forgetsAll { check.forgetAll() } else { check.forget(token: "t") }
                } else {
                    wire.peer = old
                }
            }
            let result = await YapVisualMediaClient(transport: wire, versions: check)
                .upload(photo, candidates: [address], token: "t")
            XCTAssertEqual(result.outcome, .updateRequired)
            XCTAssertEqual(wire.paths, ["/v1/update/status", "/v1/update/status"])
            XCTAssertTrue(wire.payloads.isEmpty)
            XCTAssertEqual(told.sides, [.mac])
            XCTAssertFalse(check.isVerified(address, token: "t"))
        }
    }

    func testAMacThatIsForgottenOnceWhileAskedStillGetsThePhoto() async {
        let wire = Wire(mac), check = strictCheck(), asked = Told()
        wire.answer = Self.saved
        wire.whileAsked = {
            asked.note("", YapPeerUpdateRequirement(side: .mac, currentVersion: nil, requiredVersion: nil))
            if asked.sides.count == 1 { check.forget(token: "t") }
            check.forget(token: "other")
        }
        let result = await YapVisualMediaClient(transport: wire, versions: check)
            .upload(photo, candidates: [address], token: "t")
        XCTAssertEqual(result.outcome, .saved)
        XCTAssertEqual(wire.paths, ["/v1/update/status", "/v1/update/status", "/v1/media"], "another Mac's do not count")
    }

    func testAMacThatIsForgottenEveryTimeIsAskedTwiceAndSentNothing() async {
        let wire = Wire(mac), told = Told(), check = strictCheck(told)
        wire.answer = Self.saved
        wire.whileAsked = { check.forget(token: "t") }
        let result = await YapVisualMediaClient(transport: wire, versions: check)
            .upload(photo, candidates: [address], token: "t")
        XCTAssertEqual(result.outcome, .unreachable)
        XCTAssertEqual(wire.paths, ["/v1/update/status", "/v1/update/status"])
        let words = await ask(wire, check)
        XCTAssertEqual(words, .failure(.offline))
        XCTAssertEqual(wire.paths.count, 4)
        XCTAssertTrue(wire.payloads.isEmpty)
        XCTAssertTrue(told.sides.isEmpty, "no version is to blame")
        XCTAssertFalse(check.isVerified(address, token: "t"))
    }

    /// Between the answer and the sending.
    func testAMacThatIsForgottenRightBeforeItIsSentSomethingIsNotSentIt() async {
        let wire = Wire(mac), check = strictCheck()
        wire.answer = Self.saved
        do {
            _ = try await check.send(
                YapHTTPRequest(method: "POST", path: "/v1/media"), to: address, token: "t", over: wire,
                timeout: 5, connectTimeout: 5, mayGo: { check.forget(token: "t") })
            XCTFail("sent")
        } catch {
            guard case .unreachable? = error as? YapPeerSyncError else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(wire.payloads.isEmpty)
    }

    func testAnAnswerCountsOnlyForTheGenerationItWasAskedIn() {
        let check = strictCheck()
        for forget in [{ check.forget(token: "t") }, { check.forgetAll() }] {
            let before = check.generation(for: "t")
            forget()
            XCTAssertGreaterThan(check.generation(for: "t"), before)
            XCTAssertNil(check.note(mac, from: address, token: "t", askedIn: before))
            XCTAssertFalse(check.isVerified(address, token: "t"))
            // A stale mismatch from an earlier generation is also ignored rather than holding or forgetting again.
            let afterForget = check.generation(for: "t")
            XCTAssertNil(check.note(oldMac, from: address, token: "t", askedIn: before))
            XCTAssertEqual(check.generation(for: "t"), afterForget)
            XCTAssertNil(check.note(mac, from: address, token: "t", askedIn: check.generation(for: "t")))
            XCTAssertTrue(check.isVerified(address, token: "t"))
        }
        let other = check.generation(for: "other")
        check.forget(token: "t")
        XCTAssertEqual(check.generation(for: "other"), other)
    }

    private func failure(_ body: () async throws -> Void) async -> YapMacParityExtraFailure? {
        do {
            try await body()
            return nil
        } catch {
            return error as? YapMacParityExtraFailure
        }
    }

    private struct Something: Codable, Sendable { var words = "said in a meeting" }

    func testNothingOfAMeetingGoesToAMacThatIsTooOldOrSaysNothing() async throws {
        for peer in [nil, oldMac] {
            for endpoint in YapMacParityEndpoint.allCases {
                let wire = Wire(peer), told = Told()
                let client = YapMacParityClient(transport: wire, versions: strictCheck(told)) { false }
                let failed = await failure { let _: Something = try await client.post(endpoint, Something(), to: self.studio) }
                XCTAssertEqual(failed, .updateRequired(.mac), endpoint.rawValue)
                XCTAssertEqual(wire.paths, ["/v1/update/status"], endpoint.rawValue)
                XCTAssertEqual(told.sides, [.mac])
            }
        }
    }

    func testWhatGoesForAMeetingSaysTheVersionAndA426Holds() async throws {
        let wire = Wire(mac), told = Told(), check = strictCheck(told)
        wire.answer = { _ in YapHTTPResponse(status: 200, body: try JSONEncoder().encode(Something(words: "done"))) }
        let client = YapMacParityClient(transport: wire, versions: check) { false }
        for _ in 0..<2 {
            let answer: Something = try await client.post(.isolateVoice, Something(), to: studio)
            XCTAssertEqual(answer.words, "done")
        }
        XCTAssertEqual(wire.paths, ["/v1/update/status", "/v1/compute/isolate-voice", "/v1/compute/isolate-voice"])
        XCTAssertTrue(wire.payloads.allSatisfy { $0.headers["X-Yap-Sync-Version"] == "2" })

        let refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: oldMac))
        wire.answer = { _ in YapHTTPResponse(status: 426, body: refusal) }
        let failed = await failure { let _: Something = try await client.post(.coverArt, Something(), to: self.studio) }
        XCTAssertEqual(failed, .updateRequired(.mac))
        XCTAssertEqual(told.sides, [.mac])
        XCTAssertFalse(check.isVerified(address, token: "t"))
    }

    /// Asking the Mac takes a moment, and the lock may come on in it.
    func testPrivacyLockComingOnWhileTheMacIsAskedStopsIt() async {
        let locked = Told(), wire = Wire(mac)
        wire.whileAsked = { locked.note("", YapPeerUpdateRequirement(side: .mac, currentVersion: nil, requiredVersion: nil)) }
        let client = YapMacParityClient(transport: wire, versions: strictCheck()) { !locked.sides.isEmpty }
        let failed = await failure { let _: Something = try await client.post(.meetingIntel, Something(), to: self.studio) }
        XCTAssertEqual(failed, .privacyLocked)
        XCTAssertTrue(wire.payloads.isEmpty)
    }

    /// What waits for the Mac goes on waiting: it was not refused for what it is.
    func testAnEventForTheMacIsKeptUntilTheUpdate() async {
        let wire = Wire(mac)
        let client = YapMacParityClient(transport: wire, versions: strictCheck()) { false }
        let sender = YapMacHookSender(client: client)
        let event = YapMacHookTrigger(eventID: "one", event: .meetingEnded)
        let queued = await sender.fire(event, to: nil)
        XCTAssertEqual(queued, .queued)
        wire.peer = oldMac
        let sent = await sender.flush(to: studio)
        let left = await sender.queuedCount
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(left, 1)
        XCTAssertTrue(wire.payloads.isEmpty)
    }

    // The other half of Mac parity, which goes by what a Mac said it can do.

    private func fleet(_ macs: [YapPairedMac]) -> YapMacParityFleet {
        let all = YapMacParityCapabilities(
            neuralTTS: true, ttsEngines: ["phonon"], fluxImageGen: true, mlxEnrich: true, memoryAsk: true,
            __KEEP_MAKIMA_REMOTE__: true, openLoopClosure: true)
        return YapMacParityFleet(route: YapComputeRoute(macs: macs), statuses: macs.map {
            YapMacParityStatus(macID: $0.id, macName: $0.macName, capabilities: all, isReachable: true, checkedAt: Date())
        })
    }

    private func ask(
        _ wire: Wire, _ check: YapMacVersionCheck, privacy: @escaping YapMacParityPrivacyCheck = { .unlocked }
    ) async -> Result<String, YapMacParityFailure> {
        await YapMacParityAPI(transport: wire, versions: check).firstAnswer(
            "/v1/compute/enrich", feature: .mlxEnrich, fleet: fleet([studio]), privacy: privacy, timeout: 5,
            maxResponseBytes: 1_000, now: Date(), as: Something.self, body: { _ in Something() },
            accept: { answer, _ in answer.words })
    }

    func testTheOtherParityRequestsAskFirstToo() async throws {
        for peer in [nil, oldMac] {
            let wire = Wire(peer), told = Told()
            let answer = await ask(wire, strictCheck(told))
            XCTAssertEqual(answer, .failure(.updateRequired(.mac)))
            XCTAssertEqual(wire.paths, ["/v1/update/status"])
            XCTAssertEqual(told.sides, [.mac])
        }
        let wire = Wire(mac), told = Told(), check = strictCheck(told)
        wire.answer = { _ in YapHTTPResponse(status: 200, body: try JSONEncoder().encode(Something(words: "done"))) }
        let good = await ask(wire, check)
        XCTAssertEqual(good, .success("done"))
        XCTAssertEqual(wire.payloads.map { $0.headers["X-Yap-Sync-Version"] }, ["2"])
        let refusal = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update", peer: oldMac))
        wire.answer = { _ in YapHTTPResponse(status: 426, body: refusal) }
        let refused = await ask(wire, check)
        XCTAssertEqual(refused, .failure(.updateRequired(.mac)))
        XCTAssertEqual(told.sides, [.mac])

        let locked = Told(), late = Wire(mac)
        late.whileAsked = { locked.note("", YapPeerUpdateRequirement(side: .mac, currentVersion: nil, requiredVersion: nil)) }
        let stopped = await ask(late, strictCheck(), privacy: { YapMacParityPrivacy(isLocked: !locked.sides.isEmpty) })
        XCTAssertEqual(stopped, .failure(.privacyLocked))
        XCTAssertTrue(late.payloads.isEmpty)
    }

    /// A command is sent once at most, so the Mac is asked while it is being looked for.
    func testNoCommandGoesToAMacThatIsTooOld() async throws {
        for peer in [nil, oldMac, mac] {
            let wire = Wire(peer), mac = studio
            wire.answer = { _ in YapHTTPResponse(status: 200, body: Data(#"{"status":"done","summary":"Opened Safari."}"#.utf8)) }
            let makima = YapRemoteMakimaClient(
                api: YapMacParityAPI(transport: wire, versions: strictCheck()), privacy: { .unlocked })
            let state = await makima.send("open Safari", to: mac, fleet: fleet([mac]))
            if peer == self.mac {
                XCTAssertEqual(wire.paths, ["/v1/ping", "/v1/update/status", "/v1/remote/lyla"])
            } else {
                XCTAssertEqual(state, .failed(.updateRequired(.mac)))
                XCTAssertEqual(wire.paths, ["/v1/ping", "/v1/update/status"])
            }
        }
    }

    /// Between the last look at the lock and the sending there is a task that has to get its turn.
    func testPrivacyLockComingOnBeforeACommandGetsItsTurnStopsIt() async throws {
        final class Lock: @unchecked Sendable {
            private let lock = NSLock()
            private var looks = 0
            let opensFor: Int
            init(opensFor: Int) { self.opensFor = opensFor }
            func look() -> YapMacParityPrivacy {
                lock.withLock {
                    looks += 1
                    return YapMacParityPrivacy(isLocked: looks > opensFor)
                }
            }
        }
        let target = studio
        // Looked at when it is asked for, when the Mac was found, and when it goes.
        for looks in 0...3 {
            let wire = Wire(mac), lock = Lock(opensFor: looks)
            wire.answer = { _ in YapHTTPResponse(status: 200, body: Data(#"{"status":"done","summary":"Opened Safari."}"#.utf8)) }
            let makima = YapRemoteMakimaClient(
                api: YapMacParityAPI(transport: wire, versions: strictCheck()), privacy: { lock.look() })
            let state = await makima.send("open Safari", to: target, fleet: fleet([target]))
            XCTAssertEqual(state, looks < 3 ? .failed(.privacyLocked) : .done(summary: "Opened Safari."), "\(looks)")
            XCTAssertEqual(wire.payloads.count, looks < 3 ? 0 : 1, "\(looks)")
        }

        let wire = Wire(mac), check = strictCheck()
        XCTAssertNil(check.note(mac, from: address, token: "t"))
        let answer = await YapMacParityAPI(transport: wire, versions: check).postOnce(
            YapRemoteMakimaClient.path, body: Something(), to: target, at: address,
            privacy: { YapMacParityPrivacy(isLocked: true) }, timeout: 5, maxResponseBytes: 1_000, as: Something.self)
        guard case .failure(.privacyLocked) = answer else { return XCTFail("\(answer)") }
        XCTAssertTrue(wire.paths.isEmpty)
    }

    // MARK: Following an update

    private func report(
        _ status: YapMacUpdatePhase, _ version: String = "0.1.90", _ available: String? = nil, _ progress: Double? = nil
    ) -> YapMacUpdateReport {
        YapMacUpdateReport(
            status: status, currentVersion: version, availableVersion: available, progress: progress, message: "said", peer: mac)
    }

    func testAnUpdateIsFollowedThroughTheRestart() {
        var tracker = YapRemoteMacUpdateTracker()
        tracker.note(report(.checking))
        XCTAssertEqual(tracker.state.label, "Checking…")
        tracker.note(report(.downloading, "0.1.90", "0.1.91", 0.42))
        XCTAssertEqual(tracker.state.label, "Downloading 0.1.91… 42%")
        tracker.note(report(.readyToInstall, "0.1.90", "0.1.91"))
        for _ in 0..<5 { tracker.noteSilence() }
        XCTAssertEqual(tracker.state.label, "Restarting Mac to finish update…")
        XCTAssertFalse(tracker.isFinished)
        tracker.note(report(.idle, "0.1.91"))
        XCTAssertEqual(tracker.state, .updated(version: "0.1.91"))
        XCTAssertTrue(tracker.isFinished)
        tracker.noteSilence()
        XCTAssertEqual(tracker.state, .updated(version: "0.1.91"))
    }

    func testEveryOtherWayItCanEnd() {
        var same = YapRemoteMacUpdateTracker()
        same.note(report(.upToDate))
        XCTAssertEqual(same.state, .upToDate(version: "0.1.90"))

        var failed = YapRemoteMacUpdateTracker()
        failed.note(report(.failed))
        XCTAssertEqual(failed.state, .failed("said"))

        var away = YapRemoteMacUpdateTracker()
        away.noteSilence()
        XCTAssertTrue(away.isFinished, "nothing was started")

        var old = YapRemoteMacUpdateTracker()
        old.noteUnsupported()
        XCTAssertEqual(old.state.label, YapPeerUpdateRequirement.macInstruction)

        var rolledBack = YapRemoteMacUpdateTracker()
        rolledBack.note(report(.downloading, "0.1.90", "0.1.91", 1))
        rolledBack.noteSilence()
        rolledBack.note(report(.idle))
        guard case .failed = rolledBack.state else { return XCTFail("\(rolledBack.state)") }

        var lost = YapRemoteMacUpdateTracker()
        lost.note(report(.readyToInstall))
        for _ in 0..<1_000 { lost.noteSilence() }
        guard case .failed = lost.state else { return XCTFail("\(lost.state)") }

        var stuck = YapRemoteMacUpdateTracker()
        for _ in 0..<1_000 { stuck.note(report(.readyToInstall)) }
        XCTAssertTrue(stuck.isFinished)
        XCTAssertFalse(stuck.state.isWorking, "the button can be used again")
    }

    // MARK: Words

    func testTheBannerNamesTheEndAndTheVersions() throws {
        let old = try XCTUnwrap(YapPeerUpdateRequirement(gate.evaluate(local: phone, peer: nil, peerRole: .mac)))
        XCTAssertEqual(old.title, "Mac Needs Update")
        XCTAssertFalse(old.canTriggerRemoteUpdate)
        XCTAssertTrue(old.detail(macName: "Mac Studio").contains("before 0.1.90"))
        let behind = YapPeerUpdateRequirement(side: .iPhone, currentVersion: "0.1.87 (20)", requiredVersion: "Build 31")
        XCTAssertEqual(behind.title, "Update Yap on iPhone")
        XCTAssertTrue(behind.detail(macName: "Mac Studio").contains("0.1.87 (20)"))
        XCTAssertTrue(behind.detail(macName: "Mac Studio").contains("Build 31"))
        XCTAssertNil(YapPeerUpdateRequirement(.compatible))
    }
}
