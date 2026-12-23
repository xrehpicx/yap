import XCTest
import YapCore

/// `YapRemoteMacSessionService` itself, against a Mac that is a script: what the Ambient
/// deck shows when a control and a look cross, when an answer is lost, and when Privacy
/// Lock comes on while the Mac is still answering.
///
/// The service is in the app's target and needs ActivityKit, so these cannot be in the
/// YapCore package's tests. `run-on-simulator.sh`, next to this file, compiles the two
/// together and runs them on a simulator. The store is the test's own, never Yap's.
@MainActor
final class YapRemoteMacServiceTests: XCTestCase {
    /// The Macs. A request gets what `answer` said when it was sent, after `meanwhile`. Both
    /// are by path, or by host and path (`"192.168.1.21/v1/remote/status"`) for one Mac only.
    private final class ScriptedMac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String: String] = [:]
        private var hooks: [String: @Sendable () async -> Void] = [:]

        /// `body` is what requests to `path` are answered with. `nil`: they time out.
        func answer(_ path: String, _ body: String?) { lock.withLock { bodies[path] = body } }
        func meanwhile(_ path: String, _ hook: (@Sendable () async -> Void)?) { lock.withLock { hooks[path] = hook } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
            let own = "\(endpoint.name)\(path)"
            let (body, hook) = lock.withLock { (bodies[own] ?? bodies[path], hooks[own] ?? hooks[path]) }
            await hook?()
            guard let body else { throw YapPeerSyncError.timedOut }
            return YapHTTPResponse(status: 200, body: Data(body.utf8))
        }
    }

    private nonisolated static let status = "/v1/remote/status"
    private nonisolated static let action = "/v1/remote/action"
    private nonisolated static let idle = #"{"macName":"Mac Studio","mode":"idle"}"#
    private nonisolated static let listening = #"{"macName":"Mac Studio","mode":"ambient","startedAt":9,"recentLine":"example"}"#
    private nonisolated static let caughtUp = #"{"ok":true,"status":{"macName":"Mac Studio","mode":"ambient","startedAt":9,"catchUpBullets":["a point"]}}"#
    private nonisolated static let stopped = #"{"ok":true,"status":\#(idle)}"#
    private nonisolated static let started = #"{"ok":true,"status":\#(listening)}"#

    private let macID = UUID()
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!
    private var mac: ScriptedMac!
    private var service: YapRemoteMacSessionService!

    override func setUp() async throws {
        try await super.setUp()
        let id = UUID().uuidString
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-remote-mac-\(id)", isDirectory: true)
        suite = "com.yap-dictate.ios.remote-mac-tests.\(id)"
        store = YapSharedStore(
            customContainerURL: folder,
            customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        XCTAssertFalse(store.isUsingAppGroupContainer)
        // No Live Activity: these are about what the service keeps.
        store.setRemoteMacLiveActivityEnabled(false)
        mac = ScriptedMac()
        service = YapRemoteMacSessionService(store: store, api: YapRemoteMacAPI(transport: mac))
        let paired = YapPairedMac(
            id: macID, macName: "Mac Studio", token: "token", lastHost: "192.168.1.20", pairedAt: Date(timeIntervalSince1970: 1)
        )
        service.pairedMacs = { [paired] }
    }

    override func tearDown() async throws {
        service = nil
        store = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    /// Privacy Lock as `YapDictationBridge` sets it: saved first, then the service is told.
    private func setLock(_ on: Bool) {
        var settings = store.loadSettings()
        settings.privacyLockEnabled = on
        store.saveSettings(settings, explicitUnlock: !on)
        service.settingsChanged()
    }

    private var state: YapPairedMacState? { service.macStatuses.first?.state }

    /// The look `control` asks for is a task of its own: waits for what it leaves.
    private func waitForStaleSession(file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where service.sessions.first?.isStale != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(service.sessions.first?.isStale, true, "the look that timed out kept the session", file: file, line: line)
    }

    func testListeningStaysWhenTheLookAfterStartAmbientTimesOut() async throws {
        mac.answer(Self.status, Self.idle)
        await service.refresh()
        XCTAssertEqual(state, .standby)

        mac.answer(Self.action, Self.started)
        mac.answer(Self.status, nil)
        let outcome = await service.control(.startAmbient, macID: macID, drawnFor: .standby)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(state, .listening)
        try await waitForStaleSession()
        XCTAssertEqual(state, .listening)
    }

    func testALockTurnedOnWhileAControlIsAnsweredKeepsNoWords() async throws {
        mac.answer(Self.status, Self.idle)
        await service.refresh()
        mac.answer(Self.action, Self.started)
        mac.answer(Self.status, nil)
        mac.meanwhile(Self.action) { [weak self] in await self?.setLock(true) }

        let outcome = await service.control(.startAmbient, macID: macID, drawnFor: .standby)
        XCTAssertEqual(outcome, .done)
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        XCTAssertEqual(service.sessions.first?.status.mode, .ambient)
        XCTAssertNil(service.sessions.first?.status.recentLine)
        XCTAssertNil(service.macStatuses.first?.session?.status.recentLine)

        // Off again before the Mac has answered anything else: there is nothing to show.
        setLock(false)
        XCTAssertNotNil(service.sessions.first)
        XCTAssertNil(service.sessions.first?.status.recentLine)
        XCTAssertNil(service.macStatuses.first?.latestLine)
        // Nor does the look that times out bring it back.
        try await waitForStaleSession()
        XCTAssertNil(service.sessions.first?.status.recentLine)
    }

    func testALockTurnedOnWhileALookIsAnsweredKeepsNoWords() async throws {
        mac.answer(Self.status, Self.listening)
        mac.meanwhile(Self.status) { [weak self] in await self?.setLock(true) }
        await service.refresh()
        XCTAssertEqual(service.sessions.first?.status.mode, .ambient)
        XCTAssertNil(service.sessions.first?.status.recentLine)
        mac.meanwhile(Self.status, nil)
        setLock(false)
        XCTAssertNil(service.sessions.first?.status.recentLine)
        // The Mac, asked with the lock off, may say it.
        await service.refresh()
        XCTAssertEqual(service.sessions.first?.status.recentLine, "example")
    }

    func testALockTurnedOnAndOffBetweenLooksKeepsNoWords() async throws {
        mac.answer(Self.status, Self.listening)
        await service.refresh()
        XCTAssertEqual(service.sessions.first?.status.recentLine, "example")
        setLock(true)
        setLock(false)
        // What the poller keeps is cleared in a task of its own.
        try await Task.sleep(for: .milliseconds(200))
        mac.answer(Self.status, nil)
        await service.refresh()
        XCTAssertEqual(service.sessions.first?.isStale, true)
        XCTAssertNil(service.sessions.first?.status.recentLine)
    }
    /// A second Mac, at `192.168.1.21`.
    private func pairAnother() -> UUID {
        let second = YapPairedMac(
            id: UUID(), macName: "MacBook Pro", token: "token", lastHost: "192.168.1.21",
            pairedAt: Date(timeIntervalSince1970: 2)
        )
        let first = service.pairedMacs()
        service.pairedMacs = { first + [second] }
        return second.id
    }

    func testAMacThatAnswersUnderTheLockKeepsNoWordsWhenAnotherAnswersAfterIt() async throws {
        let other = pairAnother()
        mac.answer(Self.status, Self.listening)
        // The first Mac answers with the lock on. The second answers once it is off again.
        mac.meanwhile("192.168.1.20\(Self.status)") { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            await self?.setLock(true)
        }
        mac.meanwhile("192.168.1.21\(Self.status)") { [weak self] in
            for _ in 0..<500 {
                if await self?.store.loadPrivacyLockEnabled() == true { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            try? await Task.sleep(for: .milliseconds(1_000))
            await self?.setLock(false)
        }
        await service.refresh()
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        XCTAssertEqual(service.sessions.map(\.macID), [macID, other])
        XCTAssertNil(service.sessions.first?.status.recentLine, "it answered under the lock")
        XCTAssertEqual(service.sessions.last?.status.recentLine, "example")
    }

    func testSettingsThatCannotBeReadKeepNoWords() async throws {
        // A new install, with nothing saved, is not locked.
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        mac.answer(Self.status, Self.listening)
        await service.refresh()
        XCTAssertEqual(service.sessions.first?.status.recentLine, "example")

        setLock(true)
        let key = "yap.shared.settings.v1"
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: folder.appendingPathComponent("\(key).json"))
        try XCTUnwrap(UserDefaults(suiteName: suite)).set(garbage, forKey: key)
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        await service.refresh()
        XCTAssertEqual(service.sessions.first?.status.mode, .ambient)
        XCTAssertNil(service.sessions.first?.status.recentLine)
        XCTAssertNil(service.macStatuses.first?.latestLine)
    }

    func testALateAnswerToStartAmbientDoesNotUndoAStop() async throws {
        mac.answer(Self.status, Self.idle)
        await service.refresh()
        XCTAssertEqual(state, .standby)

        // Listen is sent first and answered last. While it is on its way the Mac is seen
        // listening, Stop is pressed and answered, and then the Mac goes quiet.
        mac.answer(Self.action, Self.started)
        mac.meanwhile(Self.action) { [weak self, mac] in
            mac?.meanwhile(Self.action, nil)
            mac?.answer(Self.status, Self.listening)
            await self?.stopWhileListenIsUnderWay()
        }
        let outcome = await service.control(.startAmbient, macID: macID, drawnFor: .standby)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(state, .standby)
        XCTAssertTrue(service.sessions.isEmpty)
        // Nor does a look that times out bring it back.
        for _ in 0..<5 {
            await service.refresh()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(state, .standby)
        XCTAssertTrue(service.sessions.isEmpty)
    }

    private func stopWhileListenIsUnderWay() async {
        await service.refresh()
        XCTAssertEqual(state, .listening)
        mac.answer(Self.action, Self.stopped)
        mac.answer(Self.status, nil)
        let stop = await service.control(.stopSession, macID: macID, drawnFor: .listening)
        XCTAssertEqual(stop, .done)
        XCTAssertEqual(state, .standby)
    }

    func testCatchUpIsKeptWhenMarkIsAnsweredBeforeIt() async throws {
        mac.answer(Self.status, Self.listening)
        await service.refresh()
        let id = try XCTUnwrap(service.sessions.first?.id)
        // Catch-Up takes the Mac a while; Mark is pressed meanwhile and answered first.
        mac.answer(Self.action, Self.caughtUp)
        mac.meanwhile(Self.action) { [weak self, mac] in
            mac?.meanwhile(Self.action, nil)
            mac?.answer(Self.action, Self.started)
            guard let self else { return }
            await self.service.perform(.markMoment, macID: self.macID, sessionID: id)
        }
        await service.perform(.catchUp, macID: macID, sessionID: id)
        XCTAssertEqual(service.catchUpBullets[id]?.bullets, ["a point"])
    }
}
