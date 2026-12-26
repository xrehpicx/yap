import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Network
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@testable import yap_helper

final class PhoneSyncTests: XCTestCase {
    private var tmp: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-phone-sync-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - Fixtures

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// Stands in for the app: the config, and what the engine asked of it. Main thread only.
    private final class FakeApp: @unchecked Sendable {
        var config = Config()
        var applyCount = 0
        var historyReloads = 0
        var turns: [YapSyncAmbientTurn] = []
        /// Stands in for `learned.json` as the app holds it.
        var learned = LearnedStore()
        var learnedApplies = 0
    }

    /// Where a rig reads Vibes and cover art from. Set before the request that reads it.
    private final class VibesBox: @unchecked Sendable {
        var environment = PhoneSyncVibesEnvironment()
    }

    /// Stands in for this Mac's screen, keyboard focus and keyboard, so a paste in a test never
    /// reaches a real app. Main thread only.
    private final class FakeMac: @unchecked Sendable {
        var unlocked = true
        var trusted = true
        var front: PhoneSyncPasteApp? = PhoneSyncPasteApp(
            name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", pid: 4242)
        var element: PhoneSyncPasteElement? = PhoneSyncPasteElement(role: "AXTextArea", inWebEngine: true)
        /// What the next looks at the focused element find, before `element` again.
        var upcoming: [PhoneSyncPasteElement] = []
        var insertSucceeds = true
        /// Every question the engine put, in order.
        var asked: [String] = []
        var typed: [String] = []

        var environment: PhoneSyncPasteEnvironment {
            PhoneSyncPasteEnvironment(
                sessionUnlocked: {
                    self.asked.append("session")
                    return self.unlocked
                },
                accessibilityTrusted: {
                    self.asked.append("trust")
                    return self.trusted
                },
                frontmostApp: {
                    self.asked.append("front")
                    return self.front
                },
                focusedElement: { _ in
                    self.asked.append("element")
                    return self.upcoming.isEmpty ? self.element : self.upcoming.removeFirst()
                })
        }
    }

    /// Stands in for this Mac's speech model and local LLM, so no test loads a real one. The
    /// engine calls it from several threads, so everything it holds is behind a lock.
    private final class FakeCompute: @unchecked Sendable {
        struct State {
            var ready = true
            var status = PhoneSyncComputeStatus(
                macModel: "Apple M4 Max", asrModel: "Parakeet v3", asrReady: true, formatterReady: true,
                repairReady: true, llmModel: "Gemma 4 E2B (MLX)", llmRunning: true, llmInstalled: true,
                llmEnabled: true)
            /// A dictation is in progress on this Mac.
            var dictating = false
            /// How many more times the engine is told this Mac is dictating before it is idle again.
            var dictatingChecks = 0
            var transcribeJobs: [PhoneSyncTranscribeJob] = []
            var polishJobs: [PhoneSyncPolishJob] = []
            var titleJobs: [PhoneSyncMeetingTitleJob] = []
            var chatJobs: [PhoneSyncChatJob] = []
            /// What is written so far, one after the other.
            var chatPieces: [String] = []
            var title: String?
            var output = PhoneSyncTranscribeOutput(
                rawText: "um ship it on thursday", formattedText: "Ship it on Thursday.", asrModel: "Parakeet v3",
                llmModel: "Gemma 4 E2B (MLX)", polishApplied: true, asrMs: 185, neuralMs: 19, polishMs: 190)
            var error: Error?
            /// How long a job takes. A job cut short while it waits counts as a cancellation.
            var delay: TimeInterval = 0
            var cancellations = 0
            var polished: String?
            /// This Mac starts dictating once it has been asked this many more times, without
            /// anyone being told: `interactiveDictationBegan()` is never called for it.
            var dictatesAfterChecks: Int?
            /// A step that cannot be cut short, as the recognizer is halfway through a take.
            var stubborn: TimeInterval = 0
            /// Run once the recognizer has the job, before the job asks whether it may go on.
            var midJob: (() -> Void)?
            /// Transcriptions that got past that question.
            var carriedOn = 0
        }

        private let lock = NSLock()
        private var state = State()

        func with<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        private func work() async throws {
            let (delay, error) = with { ($0.delay, $0.error) }
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    with { $0.cancellations += 1 }
                    throw error
                }
            }
            if let error { throw error }
            let stubborn = with { $0.stubborn }
            if stubborn > 0 {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + stubborn) { continuation.resume() }
                }
            }
        }

        func host(temporaryDirectory: URL, busyWait: TimeInterval) -> PhoneSyncComputeHost {
            PhoneSyncComputeHost(
                isReady: { self.with { $0.ready } },
                status: { self.with { $0.status } },
                isInteractiveDictationActive: {
                    self.with { state in
                        if state.dictatingChecks > 0 {
                            state.dictatingChecks -= 1
                            return true
                        }
                        if let left = state.dictatesAfterChecks {
                            if left > 0 {
                                state.dictatesAfterChecks = left - 1
                            } else {
                                state.dictatesAfterChecks = nil
                                state.dictating = true
                            }
                        }
                        return state.dictating
                    }
                },
                transcribe: { job in
                    self.with { $0.transcribeJobs.append(job) }
                    try await self.work()
                    self.with { $0.midJob }?()
                    // What the pipeline asks before each step after the recognizer.
                    try await job.checkpoint()
                    return self.with { state in
                        state.carriedOn += 1
                        return state.output
                    }
                },
                polish: { job in
                    self.with { $0.polishJobs.append(job) }
                    try await self.work()
                    return self.with { state in
                        PhoneSyncPolishOutput(
                            text: state.polished ?? job.text, polished: state.polished != nil,
                            llmModel: state.status.llmModel)
                    }
                },
                meetingTitle: { job in
                    self.with { $0.titleJobs.append(job) }
                    try await self.work()
                    return self.with { PhoneSyncMeetingTitleOutput(title: $0.title, llmModel: $0.status.llmModel) }
                },
                chat: { job, onText in
                    self.with { $0.chatJobs.append(job) }
                    for piece in self.with({ $0.chatPieces }) {
                        onText(piece)
                        try await Task.sleep(for: .milliseconds(60))
                    }
                    try await self.work()
                    return ("{}", self.with { $0.status.llmModel })
                },
                busyWait: busyWait,
                temporaryDirectory: temporaryDirectory)
        }
    }

    /// Every status a server published, in order.
    private final class StatusLog: @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [YapPhoneSyncServer.Status] = []

        func append(_ status: YapPhoneSyncServer.Status) {
            lock.lock()
            statuses.append(status)
            lock.unlock()
        }

        /// The server went down and is up again.
        var restarted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return statuses.contains { !$0.isRunning } && statuses.last?.isRunning == true
        }
    }

    private struct Rig {
        let engine: PhoneSyncEngine
        let app: FakeApp
        let mac: FakeMac
        let clock: Clock
        let devicesURL: URL
        let stateURL: URL
        let historyURL: URL
        /// Stands in for `~/Library/Logs/yap/iphone.log`, so no test writes to the real one.
        let logURL: URL
        let vibes: VibesBox
        let compute: FakeCompute
        /// Where a compressed file sent to be transcribed lives for the moment it is opened.
        let computeTmp: URL
    }

    private func makeRig(
        name: String = "rig", pin: String? = nil, maxLogBytes: UInt64 = PhoneSyncProtocol.maxLogFileBytes,
        syncsLearned: Bool = false, recentTurns: ((Date) async -> [YapSyncAmbientTurn])? = nil,
        computeBusyWait: TimeInterval = 0.08
    ) -> Rig {
        let app = FakeApp()
        let vibes = VibesBox()
        // Never this Mac's real meetings and covers: an empty folder of the test's own.
        vibes.environment = vibesEnvironment("\(name)-vibes")
        let mac = FakeMac()
        let clock = Clock(t0)
        let dir = tmp.appendingPathComponent(name, isDirectory: true)
        let devicesURL = dir.appendingPathComponent("phone-sync-devices.json")
        let stateURL = dir.appendingPathComponent("phone-sync-state.json")
        let historyURL = dir.appendingPathComponent("history.jsonl")
        let logURL = dir.appendingPathComponent("Logs/yap/iphone.log")
        let compute = FakeCompute()
        let computeTmp = dir.appendingPathComponent("compute-tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: computeTmp, withIntermediateDirectories: true)
        var host = PhoneSyncEngine.Host(
            readConfig: { app.config },
            applyConfig: { next in
                app.config = next
                app.applyCount += 1
            },
            historyURL: historyURL,
            historyChanged: { app.historyReloads += 1 },
            recentTurns: recentTurns ?? { _ in app.turns },
            macName: { "Raj’s MacBook Pro" },
            macId: { PhoneSyncTests.macId },
            fallbackHost: { "192.168.1.20" },
            now: { clock.now },
            pasteEnvironment: mac.environment,
            insertPaste: { text, _ in
                guard mac.insertSucceeds else { return false }
                mac.typed.append(text)
                return true
            },
            pasteSettleDelay: 0,
            applyLearned: { next in
                app.learned = next
                app.learnedApplies += 1
            },
            vibesEnvironment: { vibes.environment },
            compute: compute.host(temporaryDirectory: computeTmp, busyWait: computeBusyWait)
        )
        if syncsLearned { host.readLearned = { app.learned } }
        let pairing = pin.map { fixed in PhoneSyncPairing(now: { clock.now }, makePIN: { fixed }) }
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: devicesURL), stateURL: stateURL, pairing: pairing,
            diagnosticLog: PhoneSyncDiagnosticLog(url: logURL, maxBytes: maxLogBytes))
        return Rig(
            engine: engine, app: app, mac: mac, clock: clock, devicesURL: devicesURL, stateURL: stateURL,
            historyURL: historyURL, logURL: logURL, vibes: vibes, compute: compute, computeTmp: computeTmp)
    }

    /// Folders of the test's own for everything Vibes reads, vault off. The Mac is in India, so
    /// its days start five and a half hours before UTC's.
    private func vibesEnvironment(_ name: String) -> PhoneSyncVibesEnvironment {
        let base = tmp.appendingPathComponent(name, isDirectory: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        var environment = PhoneSyncVibesEnvironment()
        environment.meetingsRoot = base.appendingPathComponent("Meetings", isDirectory: true)
        environment.historyURL = base.appendingPathComponent("history.jsonl")
        environment.homeCovers = base.appendingPathComponent("home/covers", isDirectory: true)
        environment.ambientCovers = base.appendingPathComponent("ambient/covers", isDirectory: true)
        environment.vibeCovers = base.appendingPathComponent("vibes/covers", isDirectory: true)
        environment.personaURL = base.appendingPathComponent("vibe-persona.json")
        environment.ambientVaultLocked = false
        environment.calendar = calendar
        return environment
    }

    private let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391)
    /// What tells the rig's Mac from another, never this Mac's own.
    private static let macId = "5F1C0A7E-3B2D-5C4E-9A6F-0D1E2B3C4A5F"

    private func request(
        _ method: String, _ path: String, token: String? = nil, json: Any? = nil
    ) throws -> PhoneSyncHTTPRequest {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return PhoneSyncHTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private func object(_ response: PhoneSyncHTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    /// Pairs "Raj’s iPhone" and returns its bearer token.
    private func pair(_ rig: Rig, deviceId: String = "IPHONE-1", name: String = "Raj’s iPhone") async throws -> String {
        let code = rig.engine.pairing.begin()
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/pair", json: ["pin": code.pin, "deviceName": name, "deviceId": deviceId]),
            connection: connection)
        XCTAssertEqual(response.status, 200)
        return try XCTUnwrap(try object(response)["token"] as? String)
    }

    private func sync(_ rig: Rig, token: String, _ payload: [String: Any]) async throws -> YapSyncResponse {
        var body: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]
        body.merge(payload) { _, new in new }
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: body), connection: connection)
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        return try JSONDecoder().decode(YapSyncResponse.self, from: response.body)
    }

    private func writeHistory(_ entries: [HistoryEntry], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lines = try entries.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    private func macEntry(_ text: String, secondsAfterT0 offset: TimeInterval) -> HistoryEntry {
        HistoryEntry(
            at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(offset)), text: text, raw: nil,
            audioSeconds: 2, transcribeMs: 40, delivery: "pasted")
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    // MARK: - 1. Pairing code: generation, expiry, single use, rate limit

    func testPINIsSixUniformDigitsWithLeadingZerosKept() {
        var seen = Set<String>()
        var leadingDigits = Set<Character>()
        for _ in 0..<2000 {
            let pin = PhoneSyncCrypto.makePIN()
            XCTAssertEqual(pin.count, 6)
            XCTAssertTrue(pin.allSatisfy { $0.isASCII && $0.isNumber }, pin)
            seen.insert(pin)
            leadingDigits.insert(pin.first!)
        }
        // 2000 draws from a million: repeats are rare, and every leading digit (0 included) shows up.
        XCTAssertGreaterThan(seen.count, 1980)
        XCTAssertEqual(leadingDigits.count, 10)
    }

    func testPairingCodeExpiresAfterFiveMinutes() {
        let clock = Clock(t0)
        let pairing = PhoneSyncPairing(now: { clock.now }, makePIN: { "004217" })
        XCTAssertFalse(pairing.isActive)
        XCTAssertFalse(pairing.redeem("004217"), "no code is live before Pair iPhone is clicked")

        let code = pairing.begin()
        XCTAssertEqual(code.pin, "004217")
        XCTAssertEqual(code.expiresAt, t0.addingTimeInterval(300))
        clock.now = t0.addingTimeInterval(299)
        XCTAssertTrue(pairing.isActive)

        clock.now = t0.addingTimeInterval(300)
        XCTAssertFalse(pairing.isActive)
        XCTAssertNil(pairing.current)
        XCTAssertFalse(pairing.redeem("004217"), "an expired code is refused even when right")
    }

    func testPairingCodeIsSingleUse() {
        let pairing = PhoneSyncPairing(now: { self.t0 }, makePIN: { "123456" })
        pairing.begin()
        XCTAssertTrue(pairing.redeem("123456"))
        XCTAssertFalse(pairing.isActive)
        XCTAssertFalse(pairing.redeem("123456"))
    }

    func testPairingCodeDiesAfterFiveWrongGuesses() {
        let pairing = PhoneSyncPairing(now: { self.t0 }, makePIN: { "123456" })
        pairing.begin()
        for guess in ["000000", "111111", "222222", "333333"] {
            XCTAssertFalse(pairing.redeem(guess))
            XCTAssertTrue(pairing.isActive)
        }
        XCTAssertFalse(pairing.redeem("444444"))
        XCTAssertFalse(pairing.isActive, "the fifth wrong guess ends the code")
        XCTAssertFalse(pairing.redeem("123456"), "the right code no longer works")

        // Four misses still leave room for the right answer, and a new code resets the count.
        pairing.begin()
        for guess in ["000000", "111111", "222222", "333333"] { XCTAssertFalse(pairing.redeem(guess)) }
        XCTAssertTrue(pairing.redeem("123456"))
    }

    func testCancelAndRestartReplaceTheCode() {
        var pins = ["111111", "222222"]
        let pairing = PhoneSyncPairing(now: { self.t0 }, makePIN: { pins.removeFirst() })
        pairing.begin()
        pairing.begin()
        XCTAssertFalse(pairing.redeem("111111"), "an earlier code is replaced by the next one")
        XCTAssertTrue(pairing.redeem("222222"))
        pairing.cancel()
        XCTAssertFalse(pairing.isActive)
    }

    // MARK: - 2. Tokens, paired devices, unpair

    func testTokenIsSixtyFourHexAndComparedInConstantTime() {
        let token = PhoneSyncCrypto.makeToken()
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertNotEqual(token, PhoneSyncCrypto.makeToken())

        XCTAssertTrue(PhoneSyncCrypto.constantTimeEquals("abc", "abc"))
        XCTAssertFalse(PhoneSyncCrypto.constantTimeEquals("abc", "abd"))
        XCTAssertFalse(PhoneSyncCrypto.constantTimeEquals("abc", "abcd"))
        XCTAssertFalse(PhoneSyncCrypto.constantTimeEquals("", "a"))
        XCTAssertTrue(PhoneSyncCrypto.constantTimeEquals("", ""))
    }

    func testDeviceStoreKeepsOnlyTokenHashesInAPrivateFile() throws {
        let url = tmp.appendingPathComponent("devices/phone-sync-devices.json")
        let store = PhoneSyncDeviceStore(url: url)
        XCTAssertTrue(store.devices.isEmpty)

        let token = try store.pair(deviceId: "IPHONE-1", deviceName: "Raj’s iPhone", now: t0)
        XCTAssertEqual(try permissions(url), 0o600)
        let onDisk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(onDisk.contains(token), "the bearer token itself is never written to disk")
        XCTAssertTrue(onDisk.contains(PhoneSyncCrypto.sha256Hex(token)))

        XCTAssertEqual(store.authenticate(token: token)?.deviceId, "IPHONE-1")
        XCTAssertNil(store.authenticate(token: PhoneSyncCrypto.makeToken()))
        XCTAssertNil(store.authenticate(token: ""))

        // A second store reading the same file sees the same device (survives a relaunch).
        XCTAssertEqual(PhoneSyncDeviceStore(url: url).authenticate(token: token)?.deviceName, "Raj’s iPhone")

        // Pairing the same iPhone again retires its old token.
        let second = try store.pair(deviceId: "iphone-1", deviceName: "Raj’s iPhone", now: t0.addingTimeInterval(60))
        XCTAssertEqual(store.devices.count, 1)
        XCTAssertNil(store.authenticate(token: token))
        XCTAssertNotNil(store.authenticate(token: second))

        store.markSynced(deviceId: "IPHONE-1", deviceName: "Raj’s iPhone 17", at: t0.addingTimeInterval(120))
        XCTAssertEqual(store.devices.first?.lastSyncedAt, t0.addingTimeInterval(120).timeIntervalSince1970)
        XCTAssertEqual(store.devices.first?.deviceName, "Raj’s iPhone 17")
        XCTAssertEqual(try permissions(url), 0o600)

        XCTAssertTrue(store.unpair(deviceId: "IPHONE-1"))
        XCTAssertNil(store.authenticate(token: second))
        XCTAssertFalse(store.unpair(deviceId: "IPHONE-1"))
        XCTAssertTrue(PhoneSyncDeviceStore(url: url).devices.isEmpty)
    }

    func testPairEndpointIssuesTokenAndRefusesBadOrSpentCodes() async throws {
        let rig = makeRig(pin: "480215")

        // No code showing: refused, with the exact error the iPhone expects.
        let pairBody: [String: Any] = ["pin": "480215", "deviceName": "Raj’s iPhone", "deviceId": "IPHONE-1"]
        let early = await rig.engine.respond(to: try request("POST", "/v1/pair", json: pairBody), connection: connection)
        XCTAssertEqual(early.status, 403)
        XCTAssertEqual(try object(early) as? [String: String], ["error": "Invalid or expired pairing code"])

        rig.engine.pairing.begin()
        var wrong = pairBody
        wrong["pin"] = "000000"
        let miss = await rig.engine.respond(to: try request("POST", "/v1/pair", json: wrong), connection: connection)
        XCTAssertEqual(miss.status, 403)
        XCTAssertEqual(try object(miss) as? [String: String], ["error": "Invalid or expired pairing code"])
        XCTAssertTrue(rig.engine.devices.devices.isEmpty)

        let garbage = await rig.engine.respond(
            to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/pair", body: Data("{nope".utf8)), connection: connection)
        XCTAssertEqual(garbage.status, 400)

        let hit = await rig.engine.respond(to: try request("POST", "/v1/pair", json: pairBody), connection: connection)
        XCTAssertEqual(hit.status, 200)
        let json = try object(hit)
        XCTAssertEqual(Set(json.keys), ["token", "macName", "host", "port", "macId"])
        XCTAssertEqual(json["macId"] as? String, Self.macId)
        let token = try XCTUnwrap(json["token"] as? String)
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(json["host"] as? String, "192.168.1.20")
        XCTAssertEqual(json["port"] as? Int, 48391)
        XCTAssertEqual(rig.engine.devices.devices.map(\.deviceName), ["Raj’s iPhone"])

        // The code is spent.
        let replay = await rig.engine.respond(to: try request("POST", "/v1/pair", json: pairBody), connection: connection)
        XCTAssertEqual(replay.status, 403)
    }

    func testPairEndpointLocksOutAfterFiveWrongCodes() async throws {
        let rig = makeRig(pin: "480215")
        rig.engine.pairing.begin()
        for attempt in 0..<5 {
            let body: [String: Any] = ["pin": String(format: "%06d", attempt), "deviceName": "x", "deviceId": "ATTACKER"]
            let response = await rig.engine.respond(to: try request("POST", "/v1/pair", json: body), connection: connection)
            XCTAssertEqual(response.status, 403)
        }
        let right: [String: Any] = ["pin": "480215", "deviceName": "x", "deviceId": "ATTACKER"]
        let response = await rig.engine.respond(to: try request("POST", "/v1/pair", json: right), connection: connection)
        XCTAssertEqual(response.status, 403, "after five misses even the right code is refused")
        XCTAssertTrue(rig.engine.devices.devices.isEmpty)

        let ping = await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection)
        XCTAssertEqual(try object(ping)["pairingActive"] as? Bool, false)
    }

    func testSyncNeedsAValidBearerTokenAndUnpairRevokesIt() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let body: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]

        let missing = await rig.engine.respond(to: try request("POST", "/v1/sync", json: body), connection: connection)
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(missing.headers["WWW-Authenticate"], "Bearer")
        XCTAssertEqual(try object(missing) as? [String: String], ["error": "Unauthorized"])

        for bad in [PhoneSyncCrypto.makeToken(), String(token.dropLast()), token.uppercased(), token + "00", ""] {
            let response = await rig.engine.respond(
                to: try request("POST", "/v1/sync", token: bad, json: body), connection: connection)
            XCTAssertEqual(response.status, 401, bad)
        }
        var basic = try request("POST", "/v1/sync", json: body)
        basic.headers["authorization"] = "Basic \(token)"
        let wrongScheme = await rig.engine.respond(to: basic, connection: connection)
        XCTAssertEqual(wrongScheme.status, 401)

        let good = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: body), connection: connection)
        XCTAssertEqual(good.status, 200)

        XCTAssertTrue(rig.engine.devices.unpair(deviceId: "IPHONE-1"))
        let revoked = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: body), connection: connection)
        XCTAssertEqual(revoked.status, 401, "an unpaired iPhone is turned away at once")
    }

    func testPingGivesNothingPrivateAndRoutesAreStrict() async throws {
        let rig = makeRig()
        rig.app.config.vocabulary = ["Kubernetes"]
        let ping = await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection)
        XCTAssertEqual(ping.status, 200)
        let json = try object(ping)
        XCTAssertEqual(Set(json.keys), ["app", "version", "macName", "pairingActive", "computeAvailable"])
        XCTAssertEqual(json["app"] as? String, "yap")
        XCTAssertEqual(json["version"] as? String, "1")
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(json["pairingActive"] as? Bool, false)

        rig.engine.pairing.begin()
        let active = await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection)
        XCTAssertEqual(try object(active)["pairingActive"] as? Bool, true)
        XCTAssertFalse(String(decoding: active.body, as: UTF8.self).contains(rig.engine.pairing.current!.pin))

        let wrongMethod = await rig.engine.respond(to: try request("POST", "/v1/ping"), connection: connection)
        XCTAssertEqual(wrongMethod.status, 405)
        let getSync = await rig.engine.respond(to: try request("GET", "/v1/sync"), connection: connection)
        XCTAssertEqual(getSync.status, 405)
        let unknown = await rig.engine.respond(to: try request("GET", "/v1/devices"), connection: connection)
        XCTAssertEqual(unknown.status, 404)
        let traversal = await rig.engine.respond(to: try request("GET", "/v1/ping/../sync"), connection: connection)
        XCTAssertEqual(traversal.status, 404)

        // A request a browser made on a web page's behalf carries `Origin` and gets nothing.
        var fromBrowser = try request("GET", "/v1/ping")
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        XCTAssertFalse(String(decoding: browser.body, as: UTF8.self).contains("MacBook"))
        var guess = try request(
            "POST", "/v1/pair",
            json: ["pin": rig.engine.pairing.current!.pin, "deviceName": "x", "deviceId": "WEB"])
        guess.headers["origin"] = "http://192.168.1.20:48391"
        let guessed = await rig.engine.respond(to: guess, connection: connection)
        XCTAssertEqual(guessed.status, 403)
        XCTAssertTrue(rig.engine.devices.devices.isEmpty)
        XCTAssertTrue(rig.engine.pairing.isActive, "and it does not use up the code")
    }

    // MARK: - 3. HTTP parser

    private func parse(_ chunks: [String]) -> PhoneSyncHTTPAccumulator.Result {
        var accumulator = PhoneSyncHTTPAccumulator()
        var result = PhoneSyncHTTPAccumulator.Result.incomplete
        for chunk in chunks { result = accumulator.append(Data(chunk.utf8)) }
        return result
    }

    private func status(_ result: PhoneSyncHTTPAccumulator.Result) -> Int? {
        if case .failure(let status, _) = result { return status }
        return nil
    }

    func testParserReadsARequestHoweverItIsSplit() {
        let whole = "POST /v1/sync?x=1 HTTP/1.1\r\nHost: mac.local:48391\r\nAuthorization: Bearer abc\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"since\":0.5}"
        let expected = PhoneSyncHTTPRequest(
            method: "POST", path: "/v1/sync",
            headers: [
                "host": "mac.local:48391", "authorization": "Bearer abc", "content-type": "application/json",
                "content-length": "13",
            ],
            body: Data("{\"since\":0.5}".utf8), query: "x=1")
        XCTAssertEqual(parse([whole]), .request(expected))
        XCTAssertEqual(parse(whole.map(String.init)), .request(expected), "one byte at a time")

        XCTAssertEqual(parse(["GET /v1/ping HTTP/1.1\r\nHost: x\r\n"]), .incomplete)
        XCTAssertEqual(
            parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: 5\r\n\r\n", "{}"]), .incomplete,
            "waits for the whole body")
        XCTAssertEqual(
            parse(["GET /v1/ping HTTP/1.1\r\nHost: x\r\n\r\n"]),
            .request(PhoneSyncHTTPRequest(method: "GET", path: "/v1/ping", headers: ["host": "x"])))
    }

    func testParserRefusesWhatItDoesNotFullyUnderstand() {
        XCTAssertEqual(status(parse(["GARBAGE\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["GET  /v1/ping HTTP/1.1\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["GET v1/ping HTTP/1.1\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["GET /v1/ping HTTP/2.0\r\n\r\n"])), 505)
        XCTAssertEqual(status(parse(["GET /v1/ping HTTP/1.1\r\nNoColonHere\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["GET /v1/ping HTTP/1.1\r\nBad Name: x\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["GET /v1/ping HTTP/1.1\r\nA: b\r\n folded\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["GET /v1/ping HTTP/1.1\r\nA: b\nInjected: c\r\n\r\n"])), 400)

        // Bodies: a length is required, must be a plain number, single, and at most 2 MB.
        XCTAssertEqual(status(parse(["POST /v1/sync HTTP/1.1\r\nHost: x\r\n\r\n"])), 411)
        XCTAssertEqual(status(parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: -1\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: 1e3\r\n\r\n"])), 400)
        XCTAssertEqual(status(parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n"])), 400)
        XCTAssertEqual(
            status(parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}"])), 400)
        XCTAssertEqual(
            status(parse(["POST /v1/sync HTTP/1.1\r\nAuthorization: Bearer a\r\nAuthorization: Bearer b\r\nContent-Length: 0\r\n\r\n"])),
            400)
        XCTAssertEqual(
            status(parse(["POST /v1/sync HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"])), 501)
        XCTAssertEqual(
            status(parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: \(PhoneSyncProtocol.maxBodyBytes + 1)\r\n\r\n"])),
            413, "an oversized body is refused from its header, before any of it is read")
        if case .request = parse(["POST /v1/sync HTTP/1.1\r\nContent-Length: \(PhoneSyncProtocol.maxBodyBytes)\r\n\r\n", String(repeating: " ", count: PhoneSyncProtocol.maxBodyBytes)]) {
        } else {
            XCTFail("exactly 2 MB is allowed")
        }

        // Headers that never end are cut off.
        let endless = "GET /v1/ping HTTP/1.1\r\n" + String(repeating: "X-Pad: \(String(repeating: "a", count: 100))\r\n", count: 200)
        XCTAssertEqual(status(parse([endless])), 431)
        let manyHeaders = "GET /v1/ping HTTP/1.1\r\n" + String(repeating: "A: b\r\n", count: 150) + "\r\n"
        XCTAssertEqual(status(parse([manyHeaders])), 431)
    }

    func testResponsesAlwaysCloseAndNeverCache() {
        let text = String(decoding: PhoneSyncHTTPResponse.error(403, "Invalid or expired pairing code").serialized(), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 403 Forbidden\r\n"))
        XCTAssertTrue(text.contains("Content-Type: application/json; charset=utf-8\r\n"))
        XCTAssertTrue(text.contains("Content-Length: 43\r\n"))
        XCTAssertTrue(text.contains("Connection: close\r\n"))
        XCTAssertTrue(text.contains("Cache-Control: no-store\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n{\"error\":\"Invalid or expired pairing code\"}"))
    }

    // MARK: - 4. Loopback HTTP round trip

    private func startServer(
        _ engine: PhoneSyncEngine, preferredPort: UInt16 = 0, requestTimeout: TimeInterval = 15
    ) async throws -> (server: YapPhoneSyncServer, port: UInt16) {
        let server = YapPhoneSyncServer(
            engine: engine, preferredPort: preferredPort, advertise: false, requestTimeout: requestTimeout,
            addresses: { PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: "100.101.102.103") })
        server.start()
        for _ in 0..<400 {
            if server.status.isRunning, let port = server.status.port { return (server, port) }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTFail("server did not start: \(server.status)")
        throw CancellationError()
    }

    private func http(
        _ method: String, _ path: String, port: UInt16, token: String? = nil, json: Any? = nil
    ) async throws -> (status: Int, json: [String: Any], headers: [String: String]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = 10
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields { headers["\(key)".lowercased()] = "\(value)" }
        return (http.statusCode, body, headers)
    }

    /// Sends raw bytes and returns everything the server says before it hangs up.
    private func raw(_ bytes: Data, port: UInt16, timeout: TimeInterval = 8) async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            let connection = NWConnection(
                host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let queue = DispatchQueue(label: "yap.phone-sync.test-client")
            var received = Data()
            var finished = false
            func finish() {
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: String(decoding: received, as: UTF8.self))
            }
            func read() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    if let data { received.append(data) }
                    if complete || error != nil { finish() } else { read() }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !bytes.isEmpty { connection.send(content: bytes, completion: .contentProcessed { _ in }) }
                    read()
                case .failed, .cancelled, .waiting:
                    finish()
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { finish() }
            connection.start(queue: queue)
        }
    }

    func testLoopbackRoundTripPingPairAndSync() async throws {
        let rig = makeRig(pin: "731904")
        rig.app.config.replacements = ["gonna": "going to"]
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }

        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(ping.status, 200)
        XCTAssertEqual(ping.json["app"] as? String, "yap")
        XCTAssertEqual(ping.json["version"] as? String, "1")
        XCTAssertEqual(ping.json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(ping.json["pairingActive"] as? Bool, false)
        XCTAssertEqual(ping.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(ping.headers["connection"], "close")

        // Not paired: sync is 401; and pairing with no code showing is 403.
        let payload: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]
        let unauthenticated = try await http("POST", "/v1/sync", port: port, json: payload)
        XCTAssertEqual(unauthenticated.status, 401)
        let forged = try await http("POST", "/v1/sync", port: port, token: PhoneSyncCrypto.makeToken(), json: payload)
        XCTAssertEqual(forged.status, 401)
        let pairBody: [String: Any] = ["pin": "731904", "deviceName": "Raj’s iPhone", "deviceId": "IPHONE-1"]
        let tooEarly = try await http("POST", "/v1/pair", port: port, json: pairBody)
        XCTAssertEqual(tooEarly.status, 403)
        XCTAssertEqual(tooEarly.json["error"] as? String, "Invalid or expired pairing code")

        rig.engine.pairing.begin()
        let pinging = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(pinging.json["pairingActive"] as? Bool, true)
        let wrong = try await http(
            "POST", "/v1/pair", port: port, json: ["pin": "000000", "deviceName": "x", "deviceId": "IPHONE-1"])
        XCTAssertEqual(wrong.status, 403)

        let paired = try await http("POST", "/v1/pair", port: port, json: pairBody)
        XCTAssertEqual(paired.status, 200)
        let token = try XCTUnwrap(paired.json["token"] as? String)
        XCTAssertEqual(token.count, 64)
        XCTAssertEqual(paired.json["port"] as? Int, Int(port), "the port in the reply is the one really bound")
        XCTAssertEqual(paired.json["host"] as? String, "192.168.1.20", "loopback is never handed out as the host")
        XCTAssertEqual(paired.json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(
            paired.json["tailscaleHost"] as? String, "100.101.102.103",
            "the Tailscale address goes along even when the iPhone paired over Wi-Fi, and without the port")

        var first = payload
        first["dictations"] = [[
            "id": "D-1", "text": "Pick up oat milk", "rawText": "pick up oat milk",
            "createdAt": t0.timeIntervalSince1970 - 60, "source": "keyboard", "wordCount": 4,
        ]]
        let synced = try await http("POST", "/v1/sync", port: port, token: token, json: first)
        XCTAssertEqual(synced.status, 200)
        XCTAssertEqual(
            Set(synced.json.keys),
            ["dictations", "vocabulary", "snippets", "ambientTurns", "serverTime", "macName", "tailscaleHost", "compute", "macId"])
        XCTAssertEqual(synced.json["tailscaleHost"] as? String, "100.101.102.103")
        XCTAssertEqual(synced.json["serverTime"] as? Double, t0.timeIntervalSince1970)
        XCTAssertEqual(synced.json["macName"] as? String, "Raj’s MacBook Pro")
        let vocabulary = try XCTUnwrap(synced.json["vocabulary"] as? [[String: Any]])
        XCTAssertEqual(vocabulary.count, 1)
        XCTAssertEqual(Set(vocabulary[0].keys), ["id", "spoken", "replacement", "updatedAt", "deleted"])
        XCTAssertEqual(vocabulary[0]["spoken"] as? String, "gonna")
        XCTAssertEqual(vocabulary[0]["replacement"] as? String, "going to")
        XCTAssertEqual(History.entries(from: rig.historyURL).map(\.text), ["Pick up oat milk"])

        // A reply of well over a megabyte arrives whole before the connection closes.
        let long = String(repeating: "lorem ipsum dolor sit amet ", count: 600)
        try writeHistory(
            (0..<100).map { macEntry("\($0) \(long)", secondsAfterT0: TimeInterval(-200 + $0)) }, to: rig.historyURL)
        let big = try await http("POST", "/v1/sync", port: port, token: token, json: payload)
        XCTAssertEqual(big.status, 200)
        let sent = try XCTUnwrap(big.json["dictations"] as? [[String: Any]])
        XCTAssertEqual(sent.count, 100)
        XCTAssertEqual((sent.last?["text"] as? String)?.count, "99 \(long)".count)
        XCTAssertGreaterThan(Int(big.headers["content-length"] ?? "0") ?? 0, 1_500_000)

        // Unpair: the same token stops working.
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        let revoked = try await http("POST", "/v1/sync", port: port, token: token, json: payload)
        XCTAssertEqual(revoked.status, 401)
    }

    func testServerRefusesOversizedBodiesAndTimesOutSlowRequests() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine, requestTimeout: 0.4)
        defer { server.stop() }

        let huge = "POST /v1/sync HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(PhoneSyncProtocol.maxBodyBytes + 1)\r\n\r\n"
        let tooBig = await raw(Data(huge.utf8), port: port)
        XCTAssertTrue(tooBig.hasPrefix("HTTP/1.1 413 "), tooBig)
        XCTAssertTrue(tooBig.contains("Connection: close"))

        let started = Date()
        let stalled = await raw(Data("GET /v1/ping HTTP/1.1\r\nHost: x\r\n".utf8), port: port)
        XCTAssertTrue(stalled.hasPrefix("HTTP/1.1 408 "), stalled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)

        let silent = await raw(Data(), port: port)
        XCTAssertTrue(silent.hasPrefix("HTTP/1.1 408 "), "a caller that says nothing is dropped too")

        let malformed = await raw(Data("NOT HTTP AT ALL\r\n\r\n".utf8), port: port)
        XCTAssertTrue(malformed.hasPrefix("HTTP/1.1 400 "), malformed)

        // The server still answers afterwards.
        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(ping.status, 200)
    }

    func testServerFallsBackToAnotherPortWhenThePreferredOneIsBusy() async throws {
        let first = makeRig(name: "first")
        let second = makeRig(name: "second")
        let (serverA, portA) = try await startServer(first.engine)
        defer { serverA.stop() }
        let (serverB, portB) = try await startServer(second.engine, preferredPort: portA)
        defer { serverB.stop() }
        XCTAssertNotEqual(portA, portB)
        XCTAssertNotEqual(portB, 0)
        let ping = try await http("GET", "/v1/ping", port: portB)
        XCTAssertEqual(ping.status, 200)
    }

    func testStoppedServerReleasesItsPort() async throws {
        let rig = makeRig()
        let (server, port) = try await startServer(rig.engine)
        server.stop()
        for _ in 0..<200 where server.status.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(server.status, YapPhoneSyncServer.Status())
        let reply = await raw(Data("GET /v1/ping HTTP/1.1\r\n\r\n".utf8), port: port, timeout: 2)
        XCTAssertEqual(reply, "", "nothing answers once iPhone Sync is off")
    }

    func testTurningSyncOffAndOnKeepsThePort() async throws {
        let rig = makeRig()
        let (probe, port) = try await startServer(rig.engine)
        probe.stop()
        for _ in 0..<200 where probe.status.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }

        let (server, bound) = try await startServer(rig.engine, preferredPort: port)
        defer { server.stop() }
        XCTAssertEqual(bound, port)
        // `stop` and `start` only queue their work, so the status can still read "running" from
        // before the first stop. Wait for the server to be seen going down and coming back.
        let statuses = StatusLog()
        server.onStatus = { statuses.append($0) }
        for _ in 0..<5 {
            server.stop()
            server.start()
        }
        for _ in 0..<400 where !statuses.restarted { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(statuses.restarted)
        XCTAssertEqual(server.status.port, port, "no drift to another port after a quick off and on")
        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(ping.status, 200)
    }

    // MARK: - 5. Bidirectional merge

    func testWirePayloadFromTheSpecDecodes() throws {
        let json = """
        {
          "deviceId": "string", "deviceName": "string", "since": 1734600000.0,
          "dictations": [
            { "id": "uuid", "text": "...", "rawText": "...", "createdAt": 1734600000.0, "source": "actionButton", "wordCount": 12 }
          ],
          "vocabulary": [
            { "id": "uuid", "spoken": "...", "replacement": "...", "updatedAt": 1734600000.0, "deleted": false }
          ],
          "snippets": [
            { "id": "uuid", "trigger": "...", "expansion": "...", "updatedAt": 1734600000.0, "deleted": false }
          ],
          "ambientTurns": [
            { "id": "uuid", "speaker": "...", "text": "...", "timestamp": 1734600000.0, "source": "ambient" }
          ]
        }
        """
        let payload = try JSONDecoder().decode(YapSyncPayload.self, from: Data(json.utf8))
        XCTAssertEqual(payload.since, 1_734_600_000)
        XCTAssertEqual(payload.dictations, [YapSyncDictation(
            id: "uuid", text: "...", rawText: "...", createdAt: 1_734_600_000, source: "actionButton", wordCount: 12)])
        XCTAssertEqual(payload.vocabulary.first?.deleted, false)
        XCTAssertEqual(payload.snippets.first?.trigger, "...")
        XCTAssertEqual(payload.ambientTurns.first?.source, "ambient")

        // One broken entry is dropped by itself; missing lists and odd `since` values are tolerated.
        let messy = """
        { "since": -5, "dictations": [ {"id": 7}, {"id": "ok", "text": "hi", "createdAt": 10} ], "vocabulary": "nope" }
        """
        let lenient = try JSONDecoder().decode(YapSyncPayload.self, from: Data(messy.utf8))
        XCTAssertEqual(lenient.since, 0)
        XCTAssertEqual(lenient.dictations.map(\.id), ["ok"])
        XCTAssertEqual(lenient.dictations.first?.rawText, "hi")
        XCTAssertEqual(lenient.dictations.first?.wordCount, 1)
        XCTAssertTrue(lenient.vocabulary.isEmpty)
        XCTAssertTrue(lenient.snippets.isEmpty)
    }

    func testSyncMergesBothWaysAndIsIdempotent() async throws {
        let rig = makeRig()
        rig.app.config.vocabulary = ["Kubernetes"]
        rig.app.config.replacements = ["gonna": "going to"]
        rig.app.config.snippets = ["my email": "raj@example.com"]
        try writeHistory(
            [macEntry("Mac note one", secondsAfterT0: -600), macEntry("Mac note two", secondsAfterT0: -30)],
            to: rig.historyURL)
        let token = try await pair(rig)

        let stamp = t0.timeIntervalSince1970
        let payload: [String: Any] = [
            "since": 0,
            "dictations": [
                ["id": "D-1", "text": "Call the dentist", "rawText": "call the dentist", "createdAt": stamp - 300, "source": "keyboard", "wordCount": 3],
                ["id": "D-2", "text": "Buy stamps", "rawText": "Buy stamps", "createdAt": stamp - 900, "source": "actionButton", "wordCount": 2],
            ],
            "vocabulary": [
                ["id": "V-1", "spoken": "yap", "replacement": "Yap", "updatedAt": stamp - 50, "deleted": false],
                ["id": "V-2", "spoken": "Anthropic", "replacement": "Anthropic", "updatedAt": stamp - 50, "deleted": false],
            ],
            "snippets": [
                ["id": "S-1", "trigger": "my address", "expansion": "12 Lake Road\nPune", "updatedAt": stamp - 50, "deleted": false]
            ],
        ]
        let first = try await sync(rig, token: token, payload)

        // iPhone → Mac.
        XCTAssertEqual(rig.app.config.replacements, ["gonna": "going to", "yap": "Yap"])
        XCTAssertEqual(rig.app.config.vocabulary, ["Kubernetes", "Anthropic"])
        XCTAssertEqual(rig.app.config.snippets, ["my email": "raj@example.com", "my address": "12 Lake Road\nPune"])
        XCTAssertEqual(rig.app.applyCount, 1)
        XCTAssertEqual(rig.app.historyReloads, 1)
        let history = History.entries(from: rig.historyURL)
        XCTAssertEqual(
            history.map(\.text), ["Mac note two", "Call the dentist", "Mac note one", "Buy stamps"],
            "newest first: iPhone dictations sit where they belong in time")
        let dentist = try XCTUnwrap(history.first { $0.syncId == "D-1" })
        XCTAssertEqual(dentist.raw, "call the dentist")
        XCTAssertEqual(dentist.delivery, "iPhone")
        XCTAssertEqual(dentist.syncDevice, "IPHONE-1")
        XCTAssertEqual(dentist.syncSource, "keyboard")
        XCTAssertEqual(dentist.date, t0.addingTimeInterval(-300))
        XCTAssertNil(history.first { $0.syncId == "D-2" }?.raw, "raw is kept only when it differs")
        XCTAssertEqual(try permissions(rig.historyURL) & 0o077, 0)

        // Mac → iPhone.
        XCTAssertEqual(first.dictations.map(\.text), ["Mac note one", "Mac note two"])
        XCTAssertTrue(first.dictations.allSatisfy { $0.source == "mac" && UUID(uuidString: $0.id) != nil })
        XCTAssertEqual(first.dictations.map(\.wordCount), [3, 3])
        XCTAssertEqual(first.dictations.last?.createdAt, stamp - 30)
        XCTAssertEqual(first.serverTime, stamp)
        XCTAssertEqual(first.macName, "Raj’s MacBook Pro")
        let vocabulary = Dictionary(uniqueKeysWithValues: first.vocabulary.map { ($0.spoken, $0) })
        XCTAssertEqual(Set(vocabulary.keys), ["Kubernetes", "gonna", "yap", "Anthropic"])
        XCTAssertEqual(vocabulary["Kubernetes"]?.replacement, "Kubernetes", "a word to listen for replaces itself")
        XCTAssertEqual(vocabulary["gonna"]?.replacement, "going to")
        XCTAssertEqual(vocabulary["gonna"]?.updatedAt, stamp)
        XCTAssertEqual(vocabulary["yap"]?.id, "V-1", "the iPhone's identifier is kept")
        XCTAssertTrue(first.vocabulary.allSatisfy { !$0.deleted })
        XCTAssertEqual(Set(first.snippets.map(\.trigger)), ["my email", "my address"])
        XCTAssertEqual(first.snippets.first { $0.id == "S-1" }?.expansion, "12 Lake Road\nPune")

        // The same request again changes nothing anywhere.
        rig.clock.now = t0.addingTimeInterval(90)
        let historyBefore = try Data(contentsOf: rig.historyURL)
        let second = try await sync(rig, token: token, payload)
        XCTAssertEqual(try Data(contentsOf: rig.historyURL), historyBefore)
        XCTAssertEqual(rig.app.applyCount, 1)
        XCTAssertEqual(rig.app.historyReloads, 1)
        XCTAssertEqual(second.vocabulary, first.vocabulary)
        XCTAssertEqual(second.snippets, first.snippets)
        XCTAssertEqual(second.dictations, first.dictations, "the iPhone's own dictations are not sent back to it")
        XCTAssertEqual(rig.engine.devices.devices.first?.lastSyncedAt, stamp + 90)

        // `since` narrows what the Mac sends.
        let later = try await sync(rig, token: token, ["since": stamp - 100])
        XCTAssertEqual(later.dictations.map(\.text), ["Mac note two"])
        let nothingNew = try await sync(rig, token: token, ["since": stamp + 60])
        XCTAssertTrue(nothingNew.dictations.isEmpty)

        // A second iPhone gets the first one's dictations too, under their original identifiers.
        let other = try await pair(rig, deviceId: "IPAD-9", name: "Raj’s iPad")
        let fanOut = try await sync(rig, token: other, ["deviceId": "IPAD-9", "deviceName": "Raj’s iPad"])
        XCTAssertEqual(fanOut.dictations.map(\.id).filter { $0.hasPrefix("D-") }.sorted(), ["D-1", "D-2"])
        XCTAssertEqual(fanOut.dictations.first { $0.id == "D-2" }?.source, "actionButton")
    }

    func testTombstonesAndLastWriterWins() async throws {
        let rig = makeRig()
        rig.app.config.replacements = ["gonna": "going to", "wanna": "want to"]
        rig.app.config.snippets = ["sig": "— Raj"]
        let token = try await pair(rig)
        let stamp = t0.timeIntervalSince1970

        let first = try await sync(rig, token: token, [
            "vocabulary": [["id": "V-1", "spoken": "yap", "replacement": "Yap", "updatedAt": stamp - 50, "deleted": false]],
            "snippets": [["id": "S-1", "trigger": "addr", "expansion": "12 Lake Road", "updatedAt": stamp - 50, "deleted": false]],
        ])
        let gonnaID = try XCTUnwrap(first.vocabulary.first { $0.spoken == "gonna" }?.id)
        let wannaID = try XCTUnwrap(first.vocabulary.first { $0.spoken == "wanna" }?.id)
        XCTAssertEqual(rig.app.config.replacements["yap"], "Yap")

        // 1. The iPhone deletes its own entry: gone on the Mac, Mac entries untouched.
        rig.clock.now = t0.addingTimeInterval(100)
        let afterDelete = try await sync(rig, token: token, [
            "vocabulary": [["id": "V-1", "spoken": "yap", "replacement": "Yap", "updatedAt": stamp + 60, "deleted": true]],
            "snippets": [["id": "S-1", "trigger": "addr", "expansion": "", "updatedAt": stamp + 60, "deleted": true]],
        ])
        XCTAssertEqual(rig.app.config.replacements, ["gonna": "going to", "wanna": "want to"])
        XCTAssertEqual(rig.app.config.snippets, ["sig": "— Raj"])
        XCTAssertEqual(afterDelete.vocabulary.first { $0.id == "V-1" }?.deleted, true)
        XCTAssertEqual(afterDelete.snippets.first { $0.id == "S-1" }?.deleted, true)

        // 2. An out-of-date copy of that entry does not bring it back.
        _ = try await sync(rig, token: token, [
            "vocabulary": [["id": "V-1", "spoken": "yap", "replacement": "Yap", "updatedAt": stamp - 50, "deleted": false]]
        ])
        XCTAssertNil(rig.app.config.replacements["yap"])

        // 3. A stale delete for something the Mac changed more recently is ignored…
        _ = try await sync(rig, token: token, [
            "vocabulary": [["id": gonnaID, "spoken": "gonna", "replacement": "going to", "updatedAt": stamp - 500, "deleted": true]]
        ])
        XCTAssertEqual(rig.app.config.replacements["gonna"], "going to")
        // …and a newer edit from the iPhone wins.
        rig.clock.now = t0.addingTimeInterval(200)
        _ = try await sync(rig, token: token, [
            "vocabulary": [["id": gonnaID, "spoken": "gonna", "replacement": "going to be", "updatedAt": stamp + 150, "deleted": false]]
        ])
        XCTAssertEqual(rig.app.config.replacements["gonna"], "going to be")

        // 4. Removing something on the Mac travels to the iPhone as a tombstone.
        rig.app.config.replacements.removeValue(forKey: "wanna")
        rig.clock.now = t0.addingTimeInterval(300)
        let macDelete = try await sync(rig, token: token, [:])
        let wanna = try XCTUnwrap(macDelete.vocabulary.first { $0.id == wannaID })
        XCTAssertTrue(wanna.deleted)
        XCTAssertEqual(wanna.updatedAt, stamp + 300)
        // The iPhone still holding the old live copy does not undo the Mac's removal.
        _ = try await sync(rig, token: token, [
            "vocabulary": [["id": wannaID, "spoken": "wanna", "replacement": "want to", "updatedAt": stamp, "deleted": false]]
        ])
        XCTAssertNil(rig.app.config.replacements["wanna"])

        // 5. Editing on the Mac bumps the entry so the edit wins over the iPhone's older copy.
        rig.app.config.snippets["sig"] = "— Raj G."
        rig.clock.now = t0.addingTimeInterval(400)
        let macEdit = try await sync(rig, token: token, [:])
        let sig = try XCTUnwrap(macEdit.snippets.first { $0.trigger == "sig" })
        XCTAssertEqual(sig.expansion, "— Raj G.")
        XCTAssertEqual(sig.updatedAt, stamp + 400)

        // 6. Both devices made the same phrase on their own: the Mac's newer one stays, and the
        //    iPhone is told to drop its duplicate. An older Mac one gives way instead.
        rig.clock.now = t0.addingTimeInterval(500)
        let clash = try await sync(rig, token: token, [
            "snippets": [
                ["id": "S-OLD", "trigger": "sig", "expansion": "Cheers, R", "updatedAt": stamp + 10, "deleted": false]
            ],
            "vocabulary": [
                ["id": "V-NEW", "spoken": "gonna", "replacement": "gonna!", "updatedAt": stamp + 450, "deleted": false]
            ],
        ])
        XCTAssertEqual(rig.app.config.snippets["sig"], "— Raj G.", "a Mac entry is never clobbered by an older one")
        XCTAssertEqual(clash.snippets.first { $0.id == "S-OLD" }?.deleted, true)
        XCTAssertEqual(clash.snippets.filter { $0.trigger == "sig" && !$0.deleted }.map(\.id), [sig.id])
        XCTAssertEqual(rig.app.config.replacements["gonna"], "gonna!")
        XCTAssertEqual(clash.vocabulary.filter { $0.spoken == "gonna" && !$0.deleted }.map(\.id), ["V-NEW"])
        XCTAssertEqual(clash.vocabulary.first { $0.id == gonnaID }?.deleted, true)

        // 7. The tables survive a relaunch: a new engine on the same files knows the same history.
        rig.engine.flush()
        XCTAssertEqual(try permissions(rig.stateURL), 0o600)
        let app = rig.app
        let relaunched = PhoneSyncEngine(
            host: PhoneSyncEngine.Host(
                readConfig: { app.config }, applyConfig: { app.config = $0 }, historyURL: rig.historyURL,
                now: { self.t0.addingTimeInterval(600) }),
            devices: PhoneSyncDeviceStore(url: rig.devicesURL), stateURL: rig.stateURL)
        let response = await relaunched.respond(
            to: try request("POST", "/v1/sync", token: token, json: ["deviceId": "IPHONE-1", "since": 0]),
            connection: connection)
        let again = try JSONDecoder().decode(YapSyncResponse.self, from: response.body)
        XCTAssertEqual(again.vocabulary, clash.vocabulary)
        XCTAssertEqual(again.snippets, clash.snippets)
    }

    func testTableReconcileAndPruneRules() {
        var table = PhoneSyncTable()
        XCTAssertTrue(table.reconcile(with: [("a", "1"), ("b", "2")], now: 100))
        XCTAssertFalse(table.reconcile(with: [("b", "2"), ("a", "1")], now: 200), "nothing changed, nothing restamped")
        XCTAssertEqual(table.records.map(\.updatedAt), [100, 100])

        // Removed and added back: the same entry returns, newer than its tombstone.
        let id = table.records[0].id
        table.reconcile(with: [("b", "2")], now: 300)
        XCTAssertEqual(table.records.first { $0.id == id }?.deleted, true)
        table.reconcile(with: [("a", "9"), ("b", "2")], now: 300)
        let revived = table.records.first { $0.id == id }
        XCTAssertEqual(revived?.deleted, false)
        XCTAssertEqual(revived?.value, "9")
        XCTAssertGreaterThan(revived?.updatedAt ?? 0, 300, "a clock that stands still cannot make an edit lose")
        XCTAssertEqual(table.records.count, 2)

        // Duplicate identifiers in one request: the newest is used, whatever the order.
        let edits = table.merge([
            PhoneSyncRecord(id: "X", key: "c", value: "new", updatedAt: 50, deleted: false),
            PhoneSyncRecord(id: "x", key: "c", value: "old", updatedAt: 40, deleted: false),
        ], now: 400)
        XCTAssertEqual(edits, [.set(key: "c", value: "new")])

        // Renaming on the iPhone moves the entry on the Mac.
        let renamed = table.merge([PhoneSyncRecord(id: "X", key: "d", value: "new", updatedAt: 60, deleted: false)], now: 400)
        XCTAssertEqual(renamed, [.remove(key: "c"), .set(key: "d", value: "new")])

        // Old tombstones are forgotten; live entries never are.
        table.reconcile(with: [("b", "2")], now: 500)
        XCTAssertEqual(table.records.filter(\.deleted).count, 2)
        table.prune(now: 500 + PhoneSyncTable.tombstoneLifetime + 1)
        XCTAssertEqual(table.records.map(\.key), ["b"])
    }

    func testInboundDictationsAreSanitizedAndNeverDuplicated() async throws {
        let rig = makeRig()
        try writeHistory([macEntry("From the Mac", secondsAfterT0: -40)], to: rig.historyURL)
        let token = try await pair(rig)
        let stamp = t0.timeIntervalSince1970
        let macID = PhoneSyncDictations.localID(for: macEntry("From the Mac", secondsAfterT0: -40))

        let response = try await sync(rig, token: token, [
            "dictations": [
                ["id": "D-1", "text": "  Real one  ", "rawText": "real one", "createdAt": stamp - 10, "source": "app", "wordCount": 2],
                ["id": "d-1", "text": "Same id, different case", "rawText": "", "createdAt": stamp - 9, "source": "app", "wordCount": 4],
                ["id": macID, "text": "From the Mac", "rawText": "From the Mac", "createdAt": stamp - 40, "source": "mac", "wordCount": 3],
                ["id": macID.lowercased(), "text": "From the Mac", "rawText": "From the Mac", "createdAt": stamp - 40, "source": "app", "wordCount": 3],
                ["id": "D-EMPTY", "text": "   ", "rawText": "", "createdAt": stamp - 5, "source": "app", "wordCount": 0],
                ["id": "", "text": "No id", "rawText": "", "createdAt": stamp - 5, "source": "app", "wordCount": 2],
                ["id": "D-ZERO", "text": "No time", "rawText": "", "createdAt": 0, "source": "app", "wordCount": 2],
                ["id": "D-FUTURE", "text": "From tomorrow", "rawText": "", "createdAt": stamp + 86_400, "source": "siri", "wordCount": 2],
            ]
        ])
        let history = History.entries(from: rig.historyURL)
        XCTAssertEqual(history.map(\.text), ["From tomorrow", "Real one", "From the Mac"])
        XCTAssertEqual(history.first?.date, t0, "a phone whose clock runs ahead cannot write into the future")
        XCTAssertEqual(history.first?.syncSource, "app", "an unknown source falls back to app")
        XCTAssertEqual(response.dictations.map(\.text), ["From the Mac"])
        XCTAssertEqual(response.dictations.first?.id, macID)

        // Sent again, together with one new dictation: only the new one is added.
        _ = try await sync(rig, token: token, [
            "dictations": [
                ["id": "D-1", "text": "Real one", "rawText": "real one", "createdAt": stamp - 10, "source": "app", "wordCount": 2],
                ["id": "D-2", "text": "Second", "rawText": "Second", "createdAt": stamp - 20, "source": "app", "wordCount": 1],
            ]
        ])
        XCTAssertEqual(
            History.entries(from: rig.historyURL).map(\.text), ["From tomorrow", "Real one", "Second", "From the Mac"])
        XCTAssertEqual(rig.app.historyReloads, 2)
    }

    func testOutboundDictationsAreCappedAtTheNewestHundred() throws {
        let entries = (0..<140).map { macEntry("Note \($0)", secondsAfterT0: TimeInterval($0)) }
        let newestFirst = Array(entries.reversed())
        let out = PhoneSyncDictations.outbound(from: newestFirst, since: 0, excludingDevice: "IPHONE-1")
        XCTAssertEqual(out.count, 100)
        XCTAssertEqual(out.first?.text, "Note 40")
        XCTAssertEqual(out.last?.text, "Note 139")
        XCTAssertEqual(Set(out.map(\.id)).count, 100)
        XCTAssertEqual(out.first?.id, PhoneSyncDictations.localID(for: entries[40]), "identifiers are stable across syncs")
    }

    func testHistoryOffSyncsNoDictationsEitherWay() async throws {
        let rig = makeRig()
        rig.app.config.history = false
        try writeHistory([macEntry("Older Mac note", secondsAfterT0: -40)], to: rig.historyURL)
        let before = try Data(contentsOf: rig.historyURL)
        let token = try await pair(rig)
        let response = try await sync(rig, token: token, [
            "dictations": [["id": "D-1", "text": "Private", "rawText": "", "createdAt": t0.timeIntervalSince1970 - 5, "source": "app", "wordCount": 1]]
        ])
        XCTAssertTrue(response.dictations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: rig.historyURL), before)
        XCTAssertEqual(rig.app.historyReloads, 0)
    }

    func testImportSyncedCreatesAPrivateFileAndIgnoresEntriesWithoutAnID() throws {
        let url = tmp.appendingPathComponent("fresh/history.jsonl")
        let entry = HistoryEntry(
            at: PhoneSyncDictations.timestamp(t0), text: "Hello", raw: nil, audioSeconds: nil, transcribeMs: nil,
            delivery: "iPhone", syncId: "D-1", syncDevice: "IPHONE-1", syncSource: "app")
        XCTAssertEqual(History.importSynced([macEntry("no id", secondsAfterT0: 0)], to: url), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(History.importSynced([entry, entry], to: url), 1)
        XCTAssertEqual(History.importSynced([entry], to: url), 0)
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertEqual(History.entries(from: url), [entry])
    }

    // MARK: - 6. Ambient Vault

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    @discardableResult
    private func writeSession(
        id: String, startedSecondsAgo: TimeInterval, isAmbient: Bool, lines: [(speaker: String, text: String)],
        in root: URL
    ) throws -> URL {
        let start = t0.addingTimeInterval(-startedSecondsAgo)
        let doc = MeetingTranscriptDocument(
            id: id, title: isAmbient ? "Ambient" : "Standup", createdAt: iso(start),
            endedAt: iso(start.addingTimeInterval(Double(lines.count) * 10)), status: .completed,
            captureMode: .singleMic, languageMode: .auto,
            speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja", isYou: false), MeetingSpeaker(id: "S1", displayName: "Raj", isYou: true)],
            segments: lines.enumerated().map { index, line in
                MeetingSegment(
                    speakerId: line.speaker == "Pooja" ? "S0" : "S1", speakerLabel: line.speaker,
                    start: Double(index) * 10, end: Double(index) * 10 + 8, text: line.text, channel: .mixed)
            },
            metrics: MeetingQualityMetadata(durationSeconds: Double(lines.count) * 10),
            isPinned: false, isAmbient: isAmbient)
        let dir = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        try MeetingStore.saveSummary(MeetingStore.summaryRecord(for: doc, directoryPath: dir.path), in: dir)
        return dir
    }

    func testRecentTurnsCoverThirtyMinutesOfAmbientAndMeetings() throws {
        let root = tmp.appendingPathComponent("meetings", isDirectory: true)
        try writeSession(
            id: "amb-recent", startedSecondsAgo: 300, isAmbient: true,
            lines: [("Pooja", "The launch moved to Thursday"), ("Raj", "I will tell the team")], in: root)
        try writeSession(
            id: "mtg-recent", startedSecondsAgo: 1200, isAmbient: false,
            lines: [("Raj", "Standup: shipping iPhone sync today")], in: root)
        try writeSession(
            id: "amb-old", startedSecondsAgo: 45 * 60, isAmbient: true,
            lines: [("Pooja", "This was said forty five minutes ago")], in: root)

        let turns = PhoneSyncTurns.recent(now: t0, meetingsRoot: root, ambientVaultEnabled: false)
        XCTAssertEqual(turns.map(\.text), [
            "Standup: shipping iPhone sync today", "The launch moved to Thursday", "I will tell the team",
        ])
        XCTAssertEqual(turns.map(\.source), ["meeting", "ambient", "ambient"])
        XCTAssertEqual(turns.map(\.speaker), ["Raj", "Pooja", "Raj"])
        XCTAssertEqual(turns[1].timestamp, t0.timeIntervalSince1970 - 300)
        XCTAssertTrue(turns.allSatisfy { UUID(uuidString: $0.id) != nil })
        XCTAssertEqual(
            turns.map(\.id), PhoneSyncTurns.recent(now: t0, meetingsRoot: root, ambientVaultEnabled: false).map(\.id),
            "a turn keeps its identifier from one sync to the next")

        // More than a hundred turns: the newest hundred.
        try writeSession(
            id: "amb-long", startedSecondsAgo: 1500, isAmbient: true,
            lines: (0..<130).map { ("Raj", "Long conversation line number \($0) about something distinct \($0 * 7)") },
            in: root)
        let capped = PhoneSyncTurns.recent(now: t0, meetingsRoot: root, ambientVaultEnabled: false)
        XCTAssertEqual(capped.count, PhoneSyncProtocol.maxAmbientTurns)
        XCTAssertEqual(capped.map(\.timestamp), capped.map(\.timestamp).sorted())
    }

    func testAmbientVaultLockReturnsNoTurnsAndNeverPromptsOrDecrypts() async throws {
        let root = tmp.appendingPathComponent("meetings", isDirectory: true)
        let ambientDir = try writeSession(
            id: "amb-secret", startedSecondsAgo: 300, isAmbient: true,
            lines: [("Pooja", "Confidential roadmap item"), ("Raj", "Keep this locked with Touch ID")], in: root)
        try writeSession(
            id: "mtg-open", startedSecondsAgo: 600, isAmbient: false,
            lines: [("Raj", "Meeting turn from a normal meeting")], in: root)
        XCTAssertEqual(PhoneSyncTurns.recent(now: t0, meetingsRoot: root, ambientVaultEnabled: false).count, 3)

        // Vault switched on in Settings: nothing at all leaves the Mac, even from plaintext sessions.
        XCTAssertEqual(PhoneSyncTurns.recent(now: t0, meetingsRoot: root, ambientVaultEnabled: true), [])

        // The live Ambient controller reports a locked vault: same.
        let locked = LiveAmbientRecapInput(
            isEnabled: true, isVaultLocked: true, hasActiveLockedEpisode: true, activeDocument: nil)
        XCTAssertEqual(
            PhoneSyncTurns.recent(now: t0, liveAmbient: locked, meetingsRoot: root, ambientVaultEnabled: false), [])

        // A session sealed on disk stays sealed even with the setting now off: it is skipped
        // without ever asking the key backend (no Touch ID prompt), and the rest still syncs.
        var unlockAttempts = 0
        let backend = SoftwareVaultBackend(onAuthorize: { _, _ in unlockAttempts += 1 })
        _ = try AmbientVault.sealSession(in: ambientDir, backend: backend)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: ambientDir))
        let afterSeal = PhoneSyncTurns.recent(now: t0, meetingsRoot: root, ambientVaultEnabled: false)
        XCTAssertEqual(afterSeal.map(\.text), ["Meeting turn from a normal meeting"])
        XCTAssertEqual(unlockAttempts, 0)

        // End to end through `/v1/sync`: with the vault on, `ambientTurns` is an empty array.
        let vaultOn = FakeApp()
        vaultOn.config.ambientEncryptWithSecureEnclave = true
        let rig = makeRig(recentTurns: { now in
            PhoneSyncTurns.recent(
                now: now, meetingsRoot: root,
                ambientVaultEnabled: await MainActor.run { vaultOn.config.ambientEncryptWithSecureEnclave })
        })
        let token = try await pair(rig)
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: ["deviceId": "IPHONE-1", "since": 0]),
            connection: connection)
        XCTAssertEqual(response.status, 200)
        let json = try object(response)
        XCTAssertEqual((json["ambientTurns"] as? [Any])?.count, 0)
        let text = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(text.contains("\"ambientTurns\":[]"))
        XCTAssertFalse(text.contains("Confidential"))
        XCTAssertFalse(text.contains("Meeting turn"))

        // Vault off again: the sealed session is still withheld, the open meeting comes through.
        await MainActor.run { vaultOn.config.ambientEncryptWithSecureEnclave = false }
        let open = try await sync(rig, token: token, [:])
        XCTAssertEqual(open.ambientTurns.map(\.text), ["Meeting turn from a normal meeting"])
        XCTAssertEqual(open.ambientTurns.first?.source, "meeting")
        XCTAssertEqual(unlockAttempts, 0)
    }

    func testTurnsSentByTheIPhoneAreNotStoredOnTheMac() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let response = try await sync(rig, token: token, [
            "ambientTurns": [["id": "T-1", "speaker": "Raj", "text": "Said to the phone", "timestamp": t0.timeIntervalSince1970, "source": "ambient"]]
        ])
        XCTAssertTrue(response.ambientTurns.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.historyURL.path))
    }

    // MARK: - 7. Config, network helpers

    func testConfigDefaultsAndSnippetsApplyToDictation() throws {
        let legacy = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.phoneSyncEnabled, "iPhone Sync is off until the user turns it on")
        XCTAssertTrue(legacy.phoneSyncAutoPasteEnabled, "auto-paste is allowed unless the user turns it off")
        XCTAssertTrue(legacy.phoneSyncComputeEnabled, "compute offload is allowed unless the user turns it off")
        XCTAssertTrue(legacy.snippets.isEmpty)

        var config = Config()
        config.phoneSyncEnabled = true
        config.phoneSyncAutoPasteEnabled = false
        config.phoneSyncComputeEnabled = false
        config.snippets = ["my address": "12 Lake Road", "sig": "from snippets"]
        config.replacements = ["sig": "from replacements"]
        let url = tmp.appendingPathComponent("config.json")
        config.save(to: url)
        let loaded = Config.load(from: url)
        XCTAssertTrue(loaded.phoneSyncEnabled)
        XCTAssertFalse(loaded.phoneSyncAutoPasteEnabled)
        XCTAssertFalse(loaded.phoneSyncComputeEnabled)
        XCTAssertEqual(loaded.snippets, config.snippets)

        XCTAssertEqual(loaded.effectiveReplacements, ["my address": "12 Lake Road", "sig": "from replacements"])
        let rewritten = DictationReplacements(loaded.effectiveReplacements).apply(to: "Send it to my address please")
        XCTAssertEqual(rewritten, "Send it to 12 Lake Road please")
    }

    func testOnlyLocalAndTailnetCallersAreServed() {
        func local(_ text: String) -> Bool {
            if let v4 = IPv4Address(text) { return PhoneSyncNetwork.isLocalPeer(.ipv4(v4)) }
            return PhoneSyncNetwork.isLocalPeer(.ipv6(IPv6Address(text)!))
        }
        for address in ["127.0.0.1", "10.0.0.7", "172.16.4.2", "172.31.255.1", "192.168.1.44", "169.254.10.1",
                        "100.64.0.1", "100.101.102.103", "100.127.255.254", "::1", "fe80::1c2a:3bff:fe4d:5e6f",
                        "fd7a:115c:a1e0::1", "::ffff:192.168.1.5"] {
            XCTAssertTrue(local(address), address)
        }
        for address in ["8.8.8.8", "172.32.0.1", "172.15.0.1", "100.63.255.255", "100.128.0.1", "192.169.1.1",
                        "2001:4860:4860::8888", "::ffff:8.8.8.8"] {
            XCTAssertFalse(local(address), address)
        }
        XCTAssertFalse(PhoneSyncNetwork.isLocalPeer(.name("example.com", nil)))
    }

    func testPairingHostPrefersAnAddressTheIPhoneCanReuse() {
        let both = PhoneSyncNetwork.Addresses(lan: ["192.168.1.20", "10.0.0.3"], tailscale: "100.101.102.103")
        func host(_ text: String, _ addresses: PhoneSyncNetwork.Addresses) -> String? {
            if let v4 = IPv4Address(text) { return PhoneSyncNetwork.pairingHost(dialed: .ipv4(v4), addresses: addresses) }
            return PhoneSyncNetwork.pairingHost(dialed: .ipv6(IPv6Address(text)!), addresses: addresses)
        }
        XCTAssertEqual(host("10.0.0.3", both), "10.0.0.3", "the IPv4 address it dialed is returned as is")
        XCTAssertEqual(host("100.101.102.103", both), "100.101.102.103", "over Tailscale it keeps the Tailscale address")
        XCTAssertEqual(host("fe80::1c2a:3bff:fe4d:5e6f%en0", both), "192.168.1.20", "Bonjour's link-local address is swapped")
        XCTAssertEqual(host("fd7a:115c:a1e0::1", both), "100.101.102.103")
        XCTAssertEqual(host("127.0.0.1", both), "192.168.1.20")
        XCTAssertEqual(host("::ffff:10.0.0.3", both), "10.0.0.3")
        XCTAssertEqual(PhoneSyncNetwork.pairingHost(dialed: nil, addresses: both), "192.168.1.20")
        let tailnetOnly = PhoneSyncNetwork.Addresses(lan: [], tailscale: "100.101.102.103")
        XCTAssertEqual(host("fe80::1", tailnetOnly), "100.101.102.103")
        XCTAssertEqual(host("127.0.0.1", PhoneSyncNetwork.Addresses()), "127.0.0.1")
        XCTAssertEqual(both.preferred, "192.168.1.20")
        XCTAssertNil(PhoneSyncNetwork.Addresses().preferred)
    }

    func testStableIdentifiersAndLastSyncedLabel() {
        let a = PhoneSyncText.stableID("yap.dictation.v1", "2026-12-19T10:00:00Z", "hello")
        XCTAssertEqual(a, PhoneSyncText.stableID("yap.dictation.v1", "2026-12-19T10:00:00Z", "hello"))
        XCTAssertNotEqual(a, PhoneSyncText.stableID("yap.dictation.v1", "2026-12-19T10:00:00Z", "hello!"))
        XCTAssertNotEqual(
            PhoneSyncText.stableID("n", "ab", "c"), PhoneSyncText.stableID("n", "a", "bc"),
            "parts are kept apart, so different splits never collide")
        XCTAssertNotNil(UUID(uuidString: a))

        XCTAssertEqual(PhoneSyncText.truncated("Raj’s MacBook Pro", utf8Bytes: 63), "Raj’s MacBook Pro")
        let long = PhoneSyncText.truncated(String(repeating: "é", count: 40), utf8Bytes: 63)
        XCTAssertEqual(long.utf8.count, 62, "cut on a character boundary, within Bonjour's 63 bytes")

        var device = PhoneSyncDevice(deviceId: "x", deviceName: "iPhone", tokenHash: "", pairedAt: 0, lastSyncedAt: nil)
        XCTAssertEqual(PhoneSyncSettingsSection.lastSynced(device, now: t0), "Paired · hasn’t synced yet")
        device.lastSyncedAt = t0.timeIntervalSince1970 - 20
        XCTAssertEqual(PhoneSyncSettingsSection.lastSynced(device, now: t0), "Synced just now")
        device.lastSyncedAt = t0.timeIntervalSince1970 - 3600
        XCTAssertTrue(PhoneSyncSettingsSection.lastSynced(device, now: t0).hasPrefix("Synced "))
    }

    // MARK: - 8. Settings

    /// Renders the iPhone Sync group off, mid-pairing and paired. The PNGs land in
    /// $TMPDIR/yap-window-previews, from made-up state.
    @MainActor
    func testSettingsSectionRendersOffPairingAndPaired() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let addresses = PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: "100.101.102.103")
        let iPhone = PhoneSyncDevice(
            deviceId: "IPHONE-1", deviceName: "Raj’s iPhone", tokenHash: "", pairedAt: 0,
            lastSyncedAt: Date().timeIntervalSince1970 - 240)
        let states: [(String, Bool, PhoneSyncSnapshot, NSAppearance.Name)] = [
            ("off", false, PhoneSyncSnapshot(macName: "Raj’s MacBook Pro", addresses: addresses), .aqua),
            ("pairing", true, PhoneSyncSnapshot(
                isRunning: true, port: 48391, advertising: true, macName: "Raj’s MacBook Pro", addresses: addresses,
                pairing: PhoneSyncPairingCode(pin: "048215", expiresAt: Date().addingTimeInterval(287))), .aqua),
            ("pairing-dark", true, PhoneSyncSnapshot(
                isRunning: true, port: 48391, advertising: true, macName: "Raj’s MacBook Pro", addresses: addresses,
                pairing: PhoneSyncPairingCode(pin: "048215", expiresAt: Date().addingTimeInterval(25)),
                devices: [iPhone]), .darkAqua),
            ("paired", true, PhoneSyncSnapshot(
                isRunning: true, port: 51234, advertising: false, macName: "Raj’s MacBook Pro", addresses: addresses,
                devices: [iPhone, PhoneSyncDevice(
                    deviceId: "IPAD", deviceName: "Raj’s iPad", tokenHash: "", pairedAt: 0, lastSyncedAt: nil)]), .darkAqua),
        ]
        for (name, enabled, snapshot, appearance) in states {
            var config = Config()
            config.phoneSyncEnabled = enabled
            let store = AppStore(config: config, state: DaemonState())
            store.phoneSync.snapshot = snapshot
            let size = CGSize(width: 580, height: 520)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: Form { PhoneSyncSettingsSection(store: store) }.formStyle(.grouped))
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: size)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5_000, "\(name) rendered something")
            try png.write(to: directory.appendingPathComponent("iphone-sync-\(name).png"))
        }
    }

    // MARK: - 9. Action Button paste

    private let pasteBody: [String: Any] = [
        "id": "A-1", "text": "Ship it on Thursday", "rawText": "ship it on thursday", "source": "actionButton",
        "deviceName": "Raj’s iPhone",
    ]

    private func paste(_ rig: Rig, token: String?, _ changes: [String: Any] = [:]) async throws -> PhoneSyncHTTPResponse {
        var body = pasteBody
        body.merge(changes) { _, new in new }
        return await rig.engine.respond(
            to: try request("POST", "/v1/paste", token: token, json: body), connection: connection)
    }

    func testPasteNeedsAPairedIPhoneAndAWellFormedRequest() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        let missing = try await paste(rig, token: nil)
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(missing.headers["WWW-Authenticate"], "Bearer")
        XCTAssertEqual(try object(missing) as? [String: String], ["error": "Unauthorized"])
        for bad in [PhoneSyncCrypto.makeToken(), String(token.dropLast()), token.uppercased(), ""] {
            let response = try await paste(rig, token: bad)
            XCTAssertEqual(response.status, 401, bad)
        }

        // A web page cannot make this Mac type, even with a token it somehow got hold of.
        var fromBrowser = try request("POST", "/v1/paste", token: token, json: pasteBody)
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)

        let wrongMethod = await rig.engine.respond(
            to: try request("GET", "/v1/paste", token: token), connection: connection)
        XCTAssertEqual(wrongMethod.status, 405)
        XCTAssertEqual(wrongMethod.headers["Allow"], "POST")

        for (name, changes) in [
            ("empty", ["text": ""]), ("spaces", ["text": "  \n\t "]), ("only control characters", ["text": "\u{1B}\u{07}"]),
            ("no id", ["id": ""]), ("id with a newline", ["id": "A\n1"]),
            ("id too long", ["id": String(repeating: "a", count: 129)]),
            ("too long", ["text": String(repeating: "a", count: PhoneSyncLimits.dictationText + 1)]),
            ("text is not a string", ["text": 7]),
        ] as [(String, [String: Any])] {
            let response = try await paste(rig, token: token, changes)
            XCTAssertEqual(response.status, 400, name)
            XCTAssertNotNil(try object(response)["error"] as? String, name)
        }
        let garbage = await rig.engine.respond(
            to: PhoneSyncHTTPRequest(
                method: "POST", path: "/v1/paste", headers: ["authorization": "Bearer \(token)"],
                body: Data("{nope".utf8)),
            connection: connection)
        XCTAssertEqual(garbage.status, 400)
        var missingText = pasteBody
        missingText.removeValue(forKey: "text")
        let noText = await rig.engine.respond(
            to: try request("POST", "/v1/paste", token: token, json: missingText), connection: connection)
        XCTAssertEqual(noText.status, 400)

        // None of the above so much as looked at the Mac, let alone typed.
        XCTAssertEqual(rig.mac.asked, [])
        XCTAssertEqual(rig.mac.typed, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.historyURL.path))

        // An unpaired iPhone can no longer paste.
        let ok = try await paste(rig, token: token)
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(rig.mac.typed.count, 1)
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        let revoked = try await paste(rig, token: token, ["id": "A-2"])
        XCTAssertEqual(revoked.status, 401)
        XCTAssertEqual(rig.mac.typed.count, 1)
    }

    func testPasteDeclinesInOrderAndNeverTypes() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let onePassword = PhoneSyncPasteApp(name: "1Password", bundleID: "com.1password.1password", pid: 77)
        let field = PhoneSyncPasteElement(role: "AXTextField")

        // (name, expected reason, the questions put to the Mac, how the Mac is set up)
        let cases: [(String, PhoneSyncPasteDecline, [String], (Rig) -> Void)] = [
            ("switched off in Settings", .disabled, [], { $0.app.config.phoneSyncAutoPasteEnabled = false }),
            ("locked", .screenLocked, ["session"], { $0.mac.unlocked = false }),
            ("no Accessibility access", .noAccessibility, ["session", "trust"], { $0.mac.trusted = false }),
            ("1Password in front", .passwordManager, ["session", "trust", "front"], { $0.mac.front = onePassword }),
            ("Passwords in front", .passwordManager, ["session", "trust", "front"], {
                $0.mac.front = PhoneSyncPasteApp(name: "Passwords", bundleID: "com.apple.Passwords", pid: 78)
            }),
            ("a password prompt from the system", .passwordManager, ["session", "trust", "front"], {
                $0.mac.front = PhoneSyncPasteApp(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", pid: 79)
            }),
            ("1Password's quick-access panel over Cursor", .passwordManager, ["session", "trust", "front", "element"], {
                var floating = field
                floating.owner = onePassword
                $0.mac.element = floating
            }),
            ("a native password field", .secureField, ["session", "trust", "front", "element"], {
                $0.mac.element = PhoneSyncPasteElement(role: "AXSecureTextField")
            }),
            ("a web password field", .secureField, ["session", "trust", "front", "element"], {
                $0.mac.element = PhoneSyncPasteElement(role: "AXTextField", subrole: "AXSecureTextField")
            }),
            ("secure keyboard entry", .secureField, ["session", "trust", "front", "element"], {
                var secure = field
                secure.secureInput = true
                $0.mac.element = secure
            }),
            ("nothing has focus", .noFocusedInput, ["session", "trust", "front", "element"], { $0.mac.element = nil }),
            ("no app in front", .noFocusedInput, ["session", "trust", "front"], { $0.mac.front = nil }),
            ("an element that cannot be read", .noFocusedInput, ["session", "trust", "front", "element"], {
                $0.mac.element = PhoneSyncPasteElement(selectedTextSettable: true)
            }),
            ("a button", .noFocusedInput, ["session", "trust", "front", "element"], {
                $0.mac.element = PhoneSyncPasteElement(role: "AXButton")
            }),
            ("the desktop", .noFocusedInput, ["session", "trust", "front", "element"], {
                $0.mac.front = PhoneSyncPasteApp(name: "Finder", bundleID: "com.apple.finder", pid: 80)
                $0.mac.element = PhoneSyncPasteElement(role: "AXScrollArea")
            }),
            ("the paste did not go in", .insertFailed, ["session", "trust", "front", "element"], {
                $0.mac.insertSucceeds = false
            }),
        ]

        var seen = Set<PhoneSyncPasteDecline>()
        for (index, (name, reason, questions, arrange)) in cases.enumerated() {
            rig.app.config = Config()
            let mac = rig.mac
            (mac.unlocked, mac.trusted, mac.insertSucceeds, mac.asked) = (true, true, true, [])
            mac.front = PhoneSyncPasteApp(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", pid: 4242)
            mac.element = PhoneSyncPasteElement(role: "AXTextArea", inWebEngine: true)
            arrange(rig)

            let response = try await paste(rig, token: token, ["id": "DECLINED-\(index)"])
            XCTAssertEqual(response.status, 200, "\(name): declining is still 200, so the iPhone falls back quietly")
            let json = try object(response)
            XCTAssertEqual(Set(json.keys), ["pasted", "reason", "appName", "macName"], name)
            XCTAssertEqual(json["pasted"] as? Bool, false, name)
            XCTAssertEqual(json["reason"] as? String, reason.rawValue, name)
            XCTAssertTrue(json["appName"] is NSNull, name)
            XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro", name)
            XCTAssertEqual(mac.asked, questions, "\(name): later checks are not made once one fails")
            XCTAssertEqual(mac.typed, [], name)
            seen.insert(reason)
        }
        XCTAssertEqual(seen, Set(PhoneSyncPasteDecline.allCases), "every reason on the wire is covered")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.historyURL.path), "a declined paste leaves no history")
        XCTAssertEqual(rig.app.historyReloads, 0)

        // A paste that failed is not remembered as done: the same dictation can go in next time.
        rig.app.config = Config()
        rig.mac.insertSucceeds = true
        let retried = try await paste(rig, token: token, ["id": "DECLINED-\(cases.count - 1)"])
        XCTAssertEqual(try object(retried)["pasted"] as? Bool, true)
        XCTAssertEqual(rig.mac.typed, ["Ship it on Thursday"])
    }

    func testPasteTypesOnceAndKeepsOneHistoryEntry() async throws {
        let rig = makeRig()
        try writeHistory([macEntry("Mac note", secondsAfterT0: -600)], to: rig.historyURL)
        let token = try await pair(rig)

        let response = try await paste(rig, token: token, ["text": "  Ship it on Thursday\r\n"])
        XCTAssertEqual(response.status, 200)
        let json = try object(response)
        XCTAssertEqual(Set(json.keys), ["pasted", "reason", "appName", "macName"])
        XCTAssertEqual(json["pasted"] as? Bool, true)
        XCTAssertTrue(json["reason"] is NSNull)
        XCTAssertEqual(json["appName"] as? String, "Cursor")
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertTrue(String(decoding: response.body, as: UTF8.self).contains("\"reason\":null"))
        XCTAssertEqual(rig.mac.typed, ["Ship it on Thursday"])
        XCTAssertEqual(rig.mac.asked, ["session", "trust", "front", "element"])

        // It is in history at once, marked as coming from the iPhone's Action Button.
        var history = History.entries(from: rig.historyURL)
        XCTAssertEqual(history.map(\.text), ["Ship it on Thursday", "Mac note"])
        let entry = try XCTUnwrap(history.first)
        XCTAssertEqual(entry.syncId, "A-1")
        XCTAssertEqual(entry.syncDevice, "IPHONE-1")
        XCTAssertEqual(entry.syncSource, "actionButton")
        XCTAssertEqual(entry.raw, "ship it on thursday")
        XCTAssertEqual(entry.delivery, "Pasted from Raj’s iPhone")
        XCTAssertEqual(entry.appBundleID, "com.todesktop.230313mzl4w4u92")
        XCTAssertEqual(entry.date, t0)
        XCTAssertEqual(rig.app.historyReloads, 1)
        XCTAssertEqual(try permissions(rig.historyURL) & 0o077, 0)
        XCTAssertNil(rig.engine.devices.devices.first?.lastSyncedAt, "a paste is not a sync")

        // The iPhone never heard the answer and asks again: nothing is typed a second time,
        // whatever now has focus.
        rig.mac.front = PhoneSyncPasteApp(name: "Notes", bundleID: "com.apple.Notes", pid: 9)
        rig.mac.asked = []
        for id in ["A-1", "a-1"] {
            let again = try await paste(rig, token: token, ["id": id])
            XCTAssertEqual(try object(again)["pasted"] as? Bool, true)
            XCTAssertEqual(try object(again)["appName"] as? String, "Cursor")
        }
        XCTAssertEqual(rig.mac.typed, ["Ship it on Thursday"])
        XCTAssertEqual(rig.mac.asked, [])
        XCTAssertEqual(History.entries(from: rig.historyURL).count, 2)
        XCTAssertEqual(rig.app.historyReloads, 1)

        // The next sync carries the same dictation: still one entry, and it is not sent back.
        rig.clock.now = t0.addingTimeInterval(30)
        let synced = try await sync(rig, token: token, [
            "dictations": [[
                "id": "A-1", "text": "Ship it on Thursday", "rawText": "ship it on thursday",
                "createdAt": t0.timeIntervalSince1970 - 2, "source": "actionButton", "wordCount": 4,
            ]]
        ])
        history = History.entries(from: rig.historyURL)
        XCTAssertEqual(history.map(\.text), ["Ship it on Thursday", "Mac note"])
        XCTAssertEqual(history.filter { $0.syncId?.lowercased() == "a-1" }.count, 1)
        XCTAssertEqual(rig.app.historyReloads, 1)
        XCTAssertEqual(synced.dictations.map(\.text), ["Mac note"])

        // Another paired device does get it, under the iPhone's identifier.
        let other = try await pair(rig, deviceId: "IPAD-9", name: "Raj’s iPad")
        let fanOut = try await sync(rig, token: other, ["deviceId": "IPAD-9", "deviceName": "Raj’s iPad"])
        XCTAssertEqual(fanOut.dictations.first { $0.id == "A-1" }?.source, "actionButton")

        // A second dictation is typed into whatever has focus now. The same identifier from a
        // different device is a different dictation.
        let second = try await paste(rig, token: token, ["id": "A-2", "text": "And one more", "rawText": "And one more", "deviceName": ""])
        XCTAssertEqual(try object(second)["appName"] as? String, "Notes")
        let fromPad = try await paste(rig, token: other, ["id": "A-1", "text": "From the iPad", "source": "siri"])
        XCTAssertEqual(try object(fromPad)["pasted"] as? Bool, true)
        XCTAssertEqual(rig.mac.typed, ["Ship it on Thursday", "And one more", "From the iPad"])
        let newest = History.entries(from: rig.historyURL).first { $0.syncId == "A-2" }
        XCTAssertEqual(newest?.delivery, "Pasted from Raj’s iPhone", "without a name in the request, the paired one is used")
        XCTAssertNil(newest?.raw, "raw is kept only when it differs")
    }

    func testPasteWithHistoryOffTypesButKeepsNothing() async throws {
        let rig = makeRig()
        rig.app.config.history = false
        let token = try await pair(rig)
        let response = try await paste(rig, token: token)
        XCTAssertEqual(try object(response)["pasted"] as? Bool, true)
        XCTAssertEqual(rig.mac.typed, ["Ship it on Thursday"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.historyURL.path))
        XCTAssertEqual(rig.app.historyReloads, 0)
    }

    func testPasteWaitsBrieflyForAnAppThatIsStillDescribingItself() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let blank = PhoneSyncPasteElement(role: "AXWindow", inWebEngine: true, settling: true)

        // The composer shows up on the third look.
        rig.mac.upcoming = [blank, blank]
        let found = try await paste(rig, token: token)
        XCTAssertEqual(try object(found)["pasted"] as? Bool, true)
        XCTAssertEqual(rig.mac.asked.filter { $0 == "element" }.count, 3)
        XCTAssertEqual(rig.mac.typed.count, 1)

        // It never does: a bounded number of looks, then a clean decline.
        rig.mac.asked = []
        rig.mac.element = blank
        let never = try await paste(rig, token: token, ["id": "A-2"])
        XCTAssertEqual(never.status, 200)
        XCTAssertEqual(try object(never)["reason"] as? String, "noFocusedInput")
        XCTAssertEqual(rig.mac.asked.filter { $0 == "element" }.count, PhoneSyncProtocol.pasteSettleAttempts)

        // An app that has settled is asked once. So is one whose focus is a password field,
        // settling or not.
        rig.mac.asked = []
        rig.mac.element = PhoneSyncPasteElement(role: "AXWindow", inWebEngine: true)
        _ = try await paste(rig, token: token, ["id": "A-3"])
        XCTAssertEqual(rig.mac.asked.filter { $0 == "element" }.count, 1)
        rig.mac.asked = []
        rig.mac.element = PhoneSyncPasteElement(role: "AXTextField", subrole: "AXSecureTextField", settling: true)
        let secure = try await paste(rig, token: token, ["id": "A-4"])
        XCTAssertEqual(try object(secure)["reason"] as? String, "secureField")
        XCTAssertEqual(rig.mac.asked.filter { $0 == "element" }.count, 1)
        XCTAssertEqual(rig.mac.typed.count, 1)
    }

    func testOnlyEditableTextInputsCountAsAPasteTarget() {
        func editable(_ element: PhoneSyncPasteElement) -> Bool { PhoneSyncPasteTarget.isEditableInput(element) }

        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
            XCTAssertTrue(editable(PhoneSyncPasteElement(role: role)), role)
            XCTAssertFalse(editable(PhoneSyncPasteElement(role: role, enabled: false)), "\(role), disabled")
        }
        // A terminal or custom view that takes typed text says so through `AXSelectedText`.
        XCTAssertTrue(editable(PhoneSyncPasteElement(role: "AXGroup", selectedTextSettable: true)))
        XCTAssertFalse(editable(PhoneSyncPasteElement(role: "AXGroup", enabled: false, selectedTextSettable: true)))

        // Web content: a settable selection and either `AXEditable` or a character count.
        XCTAssertTrue(editable(PhoneSyncPasteElement(role: "AXWebArea", selectedTextRangeSettable: true, editable: true)))
        XCTAssertTrue(editable(PhoneSyncPasteElement(
            role: "AXWebArea", selectedTextRangeSettable: true, hasCharacterCount: true)))
        XCTAssertFalse(editable(PhoneSyncPasteElement(role: "AXWebArea")), "a page that is only being read")
        XCTAssertFalse(editable(PhoneSyncPasteElement(role: "AXWebArea", selectedTextRangeSettable: true)))
        XCTAssertFalse(editable(PhoneSyncPasteElement(role: "AXWebArea", editable: true, hasCharacterCount: true)))
        // A bare container only counts inside a Chromium or Electron app.
        let container = PhoneSyncPasteElement(role: "AXGroup", selectedTextRangeSettable: true, editable: true)
        XCTAssertFalse(editable(container))
        var inElectron = container
        inElectron.inWebEngine = true
        XCTAssertTrue(editable(inElectron))
        XCTAssertFalse(editable(PhoneSyncPasteElement(role: "AXGroup", inWebEngine: true)))
        XCTAssertFalse(editable(PhoneSyncPasteElement(
            role: "AXWindow", selectedTextRangeSettable: true, editable: true, inWebEngine: true)))

        // Buttons, menus, scroll bars and the like never match, whatever they claim.
        for role in ["AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXMenu",
                     "AXMenuItem", "AXMenuBar", "AXMenuBarItem", "AXScrollBar", "AXSlider", "AXImage",
                     "AXStaticText", "AXLink", "AXList", "AXOutline", "AXTable", "AXRow", "AXToolbar"] {
            XCTAssertFalse(editable(PhoneSyncPasteElement(role: role)), role)
            XCTAssertFalse(editable(PhoneSyncPasteElement(
                role: role, selectedTextSettable: true, selectedTextRangeSettable: true, editable: true,
                hasCharacterCount: true, inWebEngine: true)), "\(role), claiming to be editable")
        }
        for role in ["AXScrollArea", "AXWindow", "AXApplication", "AXUnknown", "AXLayoutArea", "AXSplitGroup", ""] {
            XCTAssertFalse(editable(PhoneSyncPasteElement(role: role)), role)
        }
        XCTAssertFalse(editable(PhoneSyncPasteElement()), "no role at all")
        // An element that could not be read might be a password field, so it never counts.
        XCTAssertFalse(editable(PhoneSyncPasteElement(selectedTextSettable: true)))
        XCTAssertFalse(editable(PhoneSyncPasteElement(
            role: "", selectedTextSettable: true, selectedTextRangeSettable: true, editable: true, inWebEngine: true)))

        XCTAssertTrue(PhoneSyncPasteTarget.isSecure(PhoneSyncPasteElement(role: "AXSecureTextField")))
        XCTAssertTrue(PhoneSyncPasteTarget.isSecure(PhoneSyncPasteElement(role: "AXTextField", subrole: "AXSecureTextField")))
        XCTAssertFalse(PhoneSyncPasteTarget.isSecure(PhoneSyncPasteElement(role: "AXTextField", subrole: "AXSearchField")))

        for bundle in ["com.1password.1password", "com.1password.1password.helper", "com.agilebits.onepassword7",
                       "com.bitwarden.desktop", "com.apple.Passwords", "com.apple.keychainaccess",
                       "com.dashlane.Dashlane", "org.keepassxc.keepassxc", "COM.BITWARDEN.DESKTOP"] {
            XCTAssertTrue(MakimaControlPrivacy.isPasswordManager(bundleID: bundle), bundle)
        }
        for bundle in ["com.todesktop.230313mzl4w4u92", "com.apple.Notes", "com.1password.1passwordx", ""] {
            XCTAssertFalse(MakimaControlPrivacy.isPasswordManager(bundleID: bundle), bundle)
        }
        XCTAssertFalse(MakimaControlPrivacy.isPasswordManager(bundleID: nil))
    }

    @MainActor
    func testPasteGoesToTheAppThatOwnsTheFocusedField() {
        let cursor = PhoneSyncPasteApp(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", pid: 4242)
        func verdict(_ element: PhoneSyncPasteElement?) -> PhoneSyncPasteTarget.Verdict {
            PhoneSyncPasteTarget.verdict(enabled: true, environment: PhoneSyncPasteEnvironment(
                sessionUnlocked: { true }, accessibilityTrusted: { true }, frontmostApp: { cursor },
                focusedElement: { _ in element }))
        }
        XCTAssertEqual(verdict(PhoneSyncPasteElement(role: "AXTextArea")), .paste(cursor))

        // Spotlight floating over Cursor: the text goes to Spotlight, and the reply says so.
        let spotlight = PhoneSyncPasteApp(name: "Spotlight", bundleID: "com.apple.Spotlight", pid: 600)
        XCTAssertEqual(verdict(PhoneSyncPasteElement(owner: spotlight, role: "AXTextField")), .paste(spotlight))

        // A renderer process working for the frontmost app is not named.
        let helper = PhoneSyncPasteApp(name: nil, bundleID: "com.apple.WebKit.WebContent", pid: 601)
        XCTAssertEqual(verdict(PhoneSyncPasteElement(owner: helper, role: "AXTextArea")), .paste(cursor))

        // A password manager's helper owning the field is still a password manager.
        let vault = PhoneSyncPasteApp(name: nil, bundleID: "com.1password.1password.helper", pid: 602)
        XCTAssertEqual(verdict(PhoneSyncPasteElement(owner: vault, role: "AXTextField")), .decline(.passwordManager))

        // An engine nobody wired to a Mac declines everything and never types.
        XCTAssertEqual(PhoneSyncPasteTarget.verdict(enabled: true, environment: .nowhere), .decline(.screenLocked))
        XCTAssertEqual(PhoneSyncPasteTarget.verdict(enabled: false, environment: .nowhere), .decline(.disabled))
    }

    func testSessionLockAndSecureInputChecks() {
        XCTAssertTrue(PhoneSyncPasteTarget.sessionUnlocked(["kCGSSessionOnConsoleKey": true]))
        XCTAssertTrue(PhoneSyncPasteTarget.sessionUnlocked([
            "kCGSSessionOnConsoleKey": NSNumber(value: true), "CGSSessionScreenIsLocked": NSNumber(value: false),
        ]))
        XCTAssertFalse(PhoneSyncPasteTarget.sessionUnlocked([
            "kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": true,
        ]))
        XCTAssertFalse(PhoneSyncPasteTarget.sessionUnlocked([
            "kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": NSNumber(value: 1),
        ]))
        XCTAssertFalse(PhoneSyncPasteTarget.sessionUnlocked(["kCGSSessionOnConsoleKey": false]), "switched to another user")
        XCTAssertFalse(PhoneSyncPasteTarget.sessionUnlocked([:]))
        XCTAssertFalse(PhoneSyncPasteTarget.sessionUnlocked(nil), "no session at all, as over SSH")

        let held: [String: Any] = ["kCGSSessionSecureInputPID": NSNumber(value: 4242)]
        XCTAssertTrue(PhoneSyncPasteTarget.holdsSecureInput([4242], session: held, secureInputEnabled: true))
        XCTAssertTrue(PhoneSyncPasteTarget.holdsSecureInput([9, 4242], session: held, secureInputEnabled: true))
        XCTAssertFalse(
            PhoneSyncPasteTarget.holdsSecureInput([9], session: held, secureInputEnabled: true),
            "another app that left secure entry on does not block the field in front")
        XCTAssertFalse(PhoneSyncPasteTarget.holdsSecureInput([4242], session: held, secureInputEnabled: false))
        XCTAssertFalse(PhoneSyncPasteTarget.holdsSecureInput([4242], session: [:], secureInputEnabled: true))
        XCTAssertFalse(PhoneSyncPasteTarget.holdsSecureInput([4242], session: nil, secureInputEnabled: true))
    }

    func testPasteTextIsCleanedAndTheWireFormatMatchesTheSpec() throws {
        XCTAssertEqual(PhoneSyncText.pasteable("  Hello there \n"), "Hello there")
        XCTAssertEqual(PhoneSyncText.pasteable("one\r\ntwo\rthree\nfour"), "one\ntwo\nthree\nfour")
        XCTAssertEqual(PhoneSyncText.pasteable("a\tb"), "a\tb")
        XCTAssertEqual(PhoneSyncText.pasteable("\u{B}a\u{B}b\u{C}c\u{85}d\u{C}"), "a b c d", "words are not joined")
        XCTAssertEqual(
            PhoneSyncText.pasteable("rm -rf\u{1B}[2J \u{07}now\u{00}\u{7F}"), "rm -rf[2J now",
            "escape and other control characters never reach a terminal")
        XCTAssertEqual(PhoneSyncText.pasteable("Family 👨‍👩‍👧 café"), "Family 👨‍👩‍👧 café", "joined emoji and accents survive")
        XCTAssertEqual(PhoneSyncText.pasteable(" \r\n\t "), "")

        let request = try JSONDecoder().decode(PhoneSyncPasteRequest.self, from: Data("""
        { "id": "uuid", "text": "formatted text to paste", "rawText": "optional raw text", "source": "actionButton", "deviceName": "Raj's iPhone" }
        """.utf8))
        XCTAssertEqual(request, PhoneSyncPasteRequest(
            id: "uuid", text: "formatted text to paste", rawText: "optional raw text", source: "actionButton",
            deviceName: "Raj's iPhone"))
        let minimal = try JSONDecoder().decode(PhoneSyncPasteRequest.self, from: Data(#"{"id":"x","text":"hi"}"#.utf8))
        XCTAssertEqual(minimal, PhoneSyncPasteRequest(id: "x", text: "hi"))
        XCTAssertEqual(minimal.source, "actionButton")
        XCTAssertNil(minimal.rawText)
        XCTAssertThrowsError(try JSONDecoder().decode(PhoneSyncPasteRequest.self, from: Data(#"{"id":"x"}"#.utf8)))

        let pasted = PhoneSyncHTTPResponse.json(200, PhoneSyncPasteResponse(
            pasted: true, reason: nil, appName: "Cursor", macName: "Raj's MacBook Pro"))
        XCTAssertEqual(
            String(decoding: pasted.body, as: UTF8.self),
            #"{"appName":"Cursor","macName":"Raj's MacBook Pro","pasted":true,"reason":null}"#)
        let declined = PhoneSyncHTTPResponse.json(200, PhoneSyncPasteResponse(
            pasted: false, reason: .secureField, appName: nil, macName: "Raj's MacBook Pro"))
        XCTAssertEqual(
            String(decoding: declined.body, as: UTF8.self),
            #"{"appName":null,"macName":"Raj's MacBook Pro","pasted":false,"reason":"secureField"}"#)
        XCTAssertEqual(
            try JSONDecoder().decode(PhoneSyncPasteResponse.self, from: declined.body),
            PhoneSyncPasteResponse(pasted: false, reason: .secureField, appName: nil, macName: "Raj's MacBook Pro"))
        XCTAssertEqual(
            Set(PhoneSyncPasteDecline.allCases.map(\.rawValue)),
            ["disabled", "screenLocked", "noAccessibility", "passwordManager", "secureField", "noFocusedInput", "insertFailed"])
    }

    func testLoopbackPasteRoundTrip() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }

        let unauthenticated = try await http("POST", "/v1/paste", port: port, json: pasteBody)
        XCTAssertEqual(unauthenticated.status, 401)
        let forged = try await http("POST", "/v1/paste", port: port, token: PhoneSyncCrypto.makeToken(), json: pasteBody)
        XCTAssertEqual(forged.status, 401)
        var empty = pasteBody
        empty["text"] = "   "
        let blank = try await http("POST", "/v1/paste", port: port, token: token, json: empty)
        XCTAssertEqual(blank.status, 400)
        let withOrigin = await raw(Data((
            "POST /v1/paste HTTP/1.1\r\nHost: x\r\nOrigin: https://evil.example\r\nAuthorization: Bearer \(token)\r\n"
                + "Content-Length: 2\r\n\r\n{}").utf8), port: port)
        XCTAssertTrue(withOrigin.hasPrefix("HTTP/1.1 403 "), withOrigin)
        XCTAssertEqual(rig.mac.typed, [])

        let pasted = try await http("POST", "/v1/paste", port: port, token: token, json: pasteBody)
        XCTAssertEqual(pasted.status, 200)
        XCTAssertEqual(pasted.json["pasted"] as? Bool, true)
        XCTAssertTrue(pasted.json["reason"] is NSNull)
        XCTAssertEqual(pasted.json["appName"] as? String, "Cursor")
        XCTAssertEqual(pasted.json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(pasted.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(rig.mac.typed, ["Ship it on Thursday"])

        rig.mac.unlocked = false
        var next = pasteBody
        next["id"] = "A-2"
        let locked = try await http("POST", "/v1/paste", port: port, token: token, json: next)
        XCTAssertEqual(locked.status, 200)
        XCTAssertEqual(locked.json["pasted"] as? Bool, false)
        XCTAssertEqual(locked.json["reason"] as? String, "screenLocked")
        XCTAssertEqual(rig.mac.typed.count, 1)
    }

    // MARK: - 10. Tailscale address

    private func interface(
        _ name: String, _ address: String, flags: Int32 = IFF_UP | IFF_RUNNING
    ) -> PhoneSyncNetwork.Interface {
        PhoneSyncNetwork.Interface(name: name, octets: address.split(separator: ".").map { UInt8($0)! }, flags: flags)
    }

    func testTailscaleIPv4RangeIsExactlyOneHundredSixtyFourSlashTen() {
        for address in ["100.64.0.1", "100.64.0.0", "100.100.100.100", "100.101.102.103", "100.127.255.254",
                        "100.127.255.255"] {
            XCTAssertTrue(PhoneSyncNetwork.isTailscaleIPv4(address), address)
            XCTAssertTrue(PhoneSyncNetwork.isTailscaleIPv4(address.split(separator: ".").map { UInt8($0)! }), address)
        }
        for address in ["100.63.255.255", "100.63.0.1", "100.128.0.1", "100.128.255.255", "100.0.0.1", "100.255.0.1",
                        "192.168.1.20", "192.168.100.64", "10.100.64.1", "101.64.0.1", "99.64.0.1", "172.16.0.1",
                        "127.0.0.1", "8.8.8.8"] {
            XCTAssertFalse(PhoneSyncNetwork.isTailscaleIPv4(address), address)
            XCTAssertFalse(PhoneSyncNetwork.isTailscaleIPv4(address.split(separator: ".").map { UInt8($0)! }), address)
        }
        // Only a bare dotted address counts: never one with a port, a name, or a stray character.
        for text in ["", "100.64.0.1:48391", "100.64.0", "100.64.0.1.2", "100.64.0.256", "100.64.0.-1", "100.64..1",
                     " 100.64.0.1", "100.64.0.1\n", "100.64.0.+1", "100.64.0.0001", "mac.tailnet.ts.net",
                     "fd7a:115c:a1e0::1", "１００.64.0.1"] {
            XCTAssertFalse(PhoneSyncNetwork.isTailscaleIPv4(text), text)
        }
        XCTAssertFalse(PhoneSyncNetwork.isTailscaleIPv4([100, 64, 0]))
        XCTAssertFalse(PhoneSyncNetwork.isTailscaleIPv4([UInt8]()))
    }

    func testTailscaleAddressComesFromAnActiveInterfacePreferringUtun() {
        let wifi = interface("en0", "192.168.1.20")
        let loopback = interface("lo0", "127.0.0.1", flags: IFF_UP | IFF_RUNNING | IFF_LOOPBACK)

        // Tailscale connected: its `utun` address, and the LAN address is unchanged.
        let connected = [loopback, wifi, interface("utun4", "100.101.102.103")]
        XCTAssertEqual(PhoneSyncNetwork.tailscaleIPv4(among: connected), "100.101.102.103")
        XCTAssertEqual(
            PhoneSyncNetwork.addresses(from: connected),
            PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: "100.101.102.103"))

        // `utun` wins over the same range on another interface, whichever is listed first.
        let carrier = interface("en5", "100.64.0.1")
        XCTAssertEqual(
            PhoneSyncNetwork.tailscaleIPv4(among: [carrier, wifi, interface("utun9", "100.127.255.254")]),
            "100.127.255.254")
        XCTAssertEqual(
            PhoneSyncNetwork.tailscaleIPv4(among: [interface("utun9", "100.127.255.254"), carrier]), "100.127.255.254")
        XCTAssertEqual(
            PhoneSyncNetwork.tailscaleIPv4(among: [carrier, wifi]), "100.64.0.1",
            "without a utun interface the range alone is enough")
        XCTAssertEqual(
            PhoneSyncNetwork.tailscaleIPv4(among: [interface("utun2", "100.64.0.7"), interface("utun5", "100.64.0.9")]),
            "100.64.0.7", "between two, the first one listed")

        // Not connected: an interface that is down, not running, or loopback is ignored.
        XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(among: [loopback, wifi]))
        XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(among: []))
        XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(among: [interface("utun4", "100.101.102.103", flags: 0)]))
        XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(among: [interface("utun4", "100.101.102.103", flags: IFF_UP)]))
        XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(among: [interface("utun4", "100.101.102.103", flags: IFF_RUNNING)]))
        XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(
            among: [interface("lo0", "100.64.0.1", flags: IFF_UP | IFF_RUNNING | IFF_LOOPBACK)]))
        XCTAssertEqual(
            PhoneSyncNetwork.tailscaleIPv4(
                among: [interface("utun4", "100.101.102.103", flags: IFF_UP), interface("utun6", "100.64.0.9")]),
            "100.64.0.9", "a utun that is down does not hide one that is up")

        // Other tunnels and other ranges are not Tailscale.
        for address in ["100.63.255.255", "100.128.0.1", "192.168.1.20", "10.8.0.2", "172.16.0.9"] {
            XCTAssertNil(PhoneSyncNetwork.tailscaleIPv4(among: [interface("utun3", address)]), address)
        }
        XCTAssertEqual(
            PhoneSyncNetwork.addresses(from: [interface("utun3", "10.8.0.2"), interface("en1", "10.0.0.3"), wifi]),
            PhoneSyncNetwork.Addresses(lan: ["192.168.1.20", "10.0.0.3"], tailscale: nil),
            "a VPN's private address is not offered as this Mac's Wi-Fi address")

        // Settings says what the Tailscale address is for only when there is one.
        let onTailnet = PhoneSyncNetwork.addresses(from: connected)
        let offTailnet = PhoneSyncNetwork.addresses(from: [loopback, wifi])
        XCTAssertTrue(PhoneSyncSettingsSection.addressCaption(onTailnet).contains("saves the Tailscale address"))
        XCTAssertTrue(PhoneSyncSettingsSection.addressCaption(offTailnet).hasPrefix("Turn on Tailscale"))
        XCTAssertTrue(PhoneSyncSettingsSection.pairingHint(onTailnet).contains("Tailscale"))
        XCTAssertFalse(PhoneSyncSettingsSection.pairingHint(offTailnet).contains("Tailscale"))

        // The real interfaces of whatever Mac runs the tests: an address in range, or nothing.
        if let live = PhoneSyncNetwork.tailscaleHost() {
            XCTAssertTrue(PhoneSyncNetwork.isTailscaleIPv4(live), live)
        }
        XCTAssertEqual(PhoneSyncNetwork.addresses().tailscale, PhoneSyncNetwork.tailscaleIPv4(among: PhoneSyncNetwork.interfaces()))
    }

    func testPairAndSyncReportTheTailscaleHostOnlyWhenThereIsOne() async throws {
        let rig = makeRig(pin: "480215")
        let pairBody: [String: Any] = ["pin": "480215", "deviceName": "Raj’s iPhone", "deviceId": "IPHONE-1"]
        let syncBody: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]
        let onTailnet = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391, tailscaleHost: "100.101.102.103")

        // POST /v1/pair, Tailscale connected: the bare address, exactly as the iPhone decodes it.
        rig.engine.pairing.begin()
        let paired = await rig.engine.respond(to: try request("POST", "/v1/pair", json: pairBody), connection: onTailnet)
        XCTAssertEqual(paired.status, 200)
        let pairJSON = try object(paired)
        XCTAssertEqual(Set(pairJSON.keys), ["token", "macName", "host", "port", "tailscaleHost", "macId"])
        XCTAssertEqual(pairJSON["tailscaleHost"] as? String, "100.101.102.103")
        XCTAssertEqual(pairJSON["host"] as? String, "192.168.1.20", "the address it paired on is still its own field")
        XCTAssertEqual(pairJSON["port"] as? Int, 48391)
        let token = try XCTUnwrap(pairJSON["token"] as? String)
        XCTAssertEqual(
            String(decoding: paired.body, as: UTF8.self),
            #"{"host":"192.168.1.20","macId":"\#(Self.macId)","macName":"Raj’s MacBook Pro","port":48391,"tailscaleHost":"100.101.102.103","token":"\#(token)"}"#)

        // POST /v1/sync, Tailscale connected.
        let synced = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: syncBody), connection: onTailnet)
        XCTAssertEqual(synced.status, 200)
        XCTAssertEqual(
            Set(try object(synced).keys),
            ["dictations", "vocabulary", "snippets", "ambientTurns", "serverTime", "macName", "tailscaleHost", "compute", "macId"])
        XCTAssertEqual(try object(synced)["tailscaleHost"] as? String, "100.101.102.103")
        XCTAssertTrue(String(decoding: synced.body, as: UTF8.self).hasSuffix(#","tailscaleHost":"100.101.102.103","vocabulary":[]}"#))
        XCTAssertEqual(
            try JSONDecoder().decode(YapSyncResponse.self, from: synced.body).tailscaleHost, "100.101.102.103")

        // Tailscale off: the key is left out of both replies, never sent as null or "".
        let offTailnet = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391, tailscaleHost: nil)
        let plainSync = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: syncBody), connection: offTailnet)
        XCTAssertEqual(
            Set(try object(plainSync).keys),
            ["dictations", "vocabulary", "snippets", "ambientTurns", "serverTime", "macName", "compute", "macId"])
        XCTAssertFalse(String(decoding: plainSync.body, as: UTF8.self).contains("tailscaleHost"))
        XCTAssertNil(try JSONDecoder().decode(YapSyncResponse.self, from: plainSync.body).tailscaleHost)
        rig.engine.pairing.begin()
        let plainPair = await rig.engine.respond(to: try request("POST", "/v1/pair", json: pairBody), connection: offTailnet)
        XCTAssertEqual(Set(try object(plainPair).keys), ["token", "macName", "host", "port", "macId"])
        XCTAssertFalse(String(decoding: plainPair.body, as: UTF8.self).contains("tailscaleHost"))
        let again = try XCTUnwrap(try object(plainPair)["token"] as? String)

        // Anything that is not a bare 100.64.0.0/10 address is never passed on.
        for wrong in ["100.101.102.103:48391", "192.168.1.20", "100.128.0.1", "100.63.255.255", "mac.tailnet.ts.net", ""] {
            let odd = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391, tailscaleHost: wrong)
            let response = await rig.engine.respond(
                to: try request("POST", "/v1/sync", token: again, json: syncBody), connection: odd)
            XCTAssertEqual(response.status, 200)
            XCTAssertFalse(String(decoding: response.body, as: UTF8.self).contains("tailscaleHost"), wrong)
        }

        // Nobody learns the address without the code or a token, and ping never carries it.
        rig.engine.pairing.begin()
        var miss = pairBody
        miss["pin"] = "000000"
        for refused in [
            await rig.engine.respond(to: try request("POST", "/v1/pair", json: miss), connection: onTailnet),
            await rig.engine.respond(to: try request("POST", "/v1/sync", json: syncBody), connection: onTailnet),
            await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: onTailnet),
        ] {
            XCTAssertFalse(String(decoding: refused.body, as: UTF8.self).contains("100.101.102.103"))
        }
    }

    func testTheServerLooksUpTheTailscaleAddressForPairAndSync() async throws {
        let rig = makeRig(pin: "731904")
        let pairBody: [String: Any] = ["pin": "731904", "deviceName": "Raj’s iPhone", "deviceId": "IPHONE-1"]
        let syncBody: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]

        // A Mac that is not on Tailscale: neither reply names an address.
        let offline = YapPhoneSyncServer(
            engine: rig.engine, preferredPort: 0, advertise: false,
            addresses: { PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: nil) })
        offline.start()
        var offlinePort: UInt16?
        for _ in 0..<400 where offlinePort == nil {
            offlinePort = offline.status.isRunning ? offline.status.port : nil
            if offlinePort == nil { try await Task.sleep(nanoseconds: 15_000_000) }
        }
        let plainPort = try XCTUnwrap(offlinePort)
        rig.engine.pairing.begin()
        let plainPair = try await http("POST", "/v1/pair", port: plainPort, json: pairBody)
        XCTAssertEqual(plainPair.status, 200)
        XCTAssertEqual(Set(plainPair.json.keys), ["token", "macName", "host", "port", "macId"])
        let token = try XCTUnwrap(plainPair.json["token"] as? String)
        let plainSync = try await http("POST", "/v1/sync", port: plainPort, token: token, json: syncBody)
        XCTAssertEqual(plainSync.status, 200)
        XCTAssertNil(plainSync.json["tailscaleHost"])
        offline.stop()

        // Tailscale comes up: the next sync says so, with no need to pair again.
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        let synced = try await http("POST", "/v1/sync", port: port, token: token, json: syncBody)
        XCTAssertEqual(synced.status, 200)
        XCTAssertEqual(synced.json["tailscaleHost"] as? String, "100.101.102.103")
        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertNil(ping.json["tailscaleHost"])
        let unauthenticated = try await http("POST", "/v1/sync", port: port, json: syncBody)
        XCTAssertEqual(unauthenticated.status, 401)
        XCTAssertNil(unauthenticated.json["tailscaleHost"])
    }

    // MARK: - 11. iPhone diagnostic log

    private func logLines(_ url: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    private func logs(
        _ rig: Rig, token: String?, _ lines: Any, deviceName: String = "Raj’s iPhone"
    ) async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(
            to: try request(
                "POST", "/v1/logs", token: token, json: ["deviceId": "IPHONE-1", "deviceName": deviceName, "lines": lines]),
            connection: connection)
    }

    func testLogLinesAreSanitizedBeforeTheyAreKept() {
        func clean(_ raw: String) -> String? { PhoneSyncDiagnosticLog.sanitized(raw) }
        XCTAssertEqual(clean("sync finished in 212 ms"), "sync finished in 212 ms")
        XCTAssertEqual(clean("  padded  "), "padded")
        XCTAssertEqual(clean("col1\tcol2"), "col1\tcol2", "a tab is kept")

        // A line break inside a line can never start a line of its own in the file.
        XCTAssertEqual(clean("first\nsecond"), "first second")
        XCTAssertEqual(clean("first\r\nsecond\rthird"), "first second third")
        XCTAssertEqual(clean("a\n\n\r\n\nb"), "a b", "a run of breaks is one space")
        XCTAssertEqual(clean("a\u{2028}b\u{2029}c\u{85}d\u{0B}e\u{0C}f"), "a b c d e f")
        XCTAssertEqual(clean("ends with a break\r\n"), "ends with a break")
        XCTAssertEqual(clean("\n[2026-12-19T10:00:00Z] forged"), "[2026-12-19T10:00:00Z] forged")

        // No other ASCII control character survives: an escape sequence must not reach a terminal.
        XCTAssertEqual(clean("red\u{1B}[31malert\u{07}\u{00}\u{08}\u{7F}"), "red[31malert")
        var everyControl = ""
        for value in (0..<0x20).map(UInt8.init) + [0x7F] { everyControl.unicodeScalars.append(Unicode.Scalar(value)) }
        XCTAssertEqual(clean("a" + everyControl + "b"), "a\t b", "only the tab stays; the breaks become one space")
        XCTAssertEqual(clean("c1\u{9B}31m"), "c131m", "the 8-bit control characters go too")

        XCTAssertNil(clean(""))
        XCTAssertNil(clean("   \t "))
        XCTAssertNil(clean("\r\n\u{1B}\u{00}"))

        // 1,024 characters at most, cut on a character boundary.
        XCTAssertEqual(clean(String(repeating: "x", count: 1024))?.count, 1024)
        XCTAssertEqual(clean(String(repeating: "x", count: 5000))?.count, 1024)
        XCTAssertEqual(clean(String(repeating: "é", count: 3000)), String(repeating: "é", count: 1024))
        XCTAssertEqual(clean(String(repeating: "👩‍👩‍👧‍👦", count: 1200)), String(repeating: "👩‍👩‍👧‍👦", count: 1024))
        let stacked = clean("z" + String(repeating: "\u{0301}", count: 100_000))
        XCTAssertEqual(stacked?.count, 1)
        XCTAssertEqual(stacked?.unicodeScalars.count, 1024 * 8, "one character cannot carry an unbounded line")
    }

    func testLogLinesGetOneTimestampAndTheDeviceName() {
        func line(_ raw: String, tag: String = "Raj’s iPhone") -> String {
            PhoneSyncDiagnosticLog.prefixed(raw, timestamp: "2026-12-19T21:20:38Z", tag: tag)
        }
        XCTAssertEqual(line("bridge: warm session ended"), "[2026-12-19T21:20:38Z][Raj’s iPhone] bridge: warm session ended")

        // Already timestamped by the iPhone: its own time is kept, and is not there twice.
        XCTAssertEqual(line("[2026-12-19T21:19:02Z] mic opened"), "[2026-12-19T21:19:02Z][Raj’s iPhone] mic opened")
        XCTAssertEqual(line("2026-12-19T21:19:02.418Z mic opened"), "[2026-12-19T21:19:02.418Z][Raj’s iPhone] mic opened")
        XCTAssertEqual(line("2026-12-19 13:19:02.418 mic opened"), "[2026-12-19 13:19:02.418][Raj’s iPhone] mic opened")
        XCTAssertEqual(line("[2026-12-19T13:19:02-08:00]\tmic opened"), "[2026-12-19T13:19:02-08:00][Raj’s iPhone] mic opened")
        XCTAssertEqual(line("2026-12-19T21:19:02+0000 x"), "[2026-12-19T21:19:02+0000][Raj’s iPhone] x")
        XCTAssertEqual(
            line("[2026-12-19T21:19:02Z][Raj’s iPhone] already whole"), "[2026-12-19T21:19:02Z][Raj’s iPhone] already whole",
            "a line in the file's own format is written unchanged")
        XCTAssertEqual(line("[2026-12-19T21:19:02Z][keyboard] tap"), "[2026-12-19T21:19:02Z][Raj’s iPhone] [keyboard] tap")
        XCTAssertEqual(line("[2026-12-19T21:19:02Z]"), "[2026-12-19T21:19:02Z][Raj’s iPhone]")

        // Not a timestamp at the start: stamped like any other line.
        for raw in ["[keyboard] tap", "took 2026-12-19T21:19:02Z to land", "2026-12-19 was a Saturday",
                    "2026-12-19T21:19:02Zebra", "20261219T211902Z x", "[2026-12-19T21:19:02Z mic opened"] {
            XCTAssertEqual(line(raw), "[2026-12-19T21:20:38Z][Raj’s iPhone] \(raw)", raw)
        }

        // The name is one bracketed word group, whatever the iPhone calls itself.
        XCTAssertEqual(PhoneSyncDiagnosticLog.deviceTag("Raj’s iPhone"), "Raj’s iPhone")
        XCTAssertEqual(PhoneSyncDiagnosticLog.deviceTag("  "), "iPhone")
        XCTAssertEqual(PhoneSyncDiagnosticLog.deviceTag("evil]\n[2026-01-01T00:00:00Z][Mac"), "evil)(2026-01-01T00:00:00Z)(Mac")
        XCTAssertEqual(PhoneSyncDiagnosticLog.deviceTag(String(repeating: "n", count: 300)).count, 64)
    }

    func testSyncWritesDiagnosticLogsToAPrivateFileAndNothingElse() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(rig.logURL.lastPathComponent, "iphone.log")
        XCTAssertEqual(Paths.phoneLog.lastPathComponent, "iphone.log")
        XCTAssertEqual(
            Paths.phoneLog.deletingLastPathComponent(), Paths.log.deletingLastPathComponent(),
            "the real file sits next to yap.log")

        // A sync with no logs makes no file at all.
        _ = try await sync(rig, token: token, [:])
        _ = try await sync(rig, token: token, ["diagnosticLogs": [String]()])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.logURL.path))

        let secret = "the quarterly numbers are down eleven percent"
        let response = try await sync(rig, token: token, [
            "dictations": [[
                "id": "D-1", "text": secret, "rawText": secret, "createdAt": t0.timeIntervalSince1970 - 60,
                "source": "keyboard", "wordCount": 7,
            ]],
            "ambientTurns": [["id": "T-1", "speaker": "Raj", "text": "ambient \(secret)", "timestamp": 1.0, "source": "ambient"]],
            "diagnosticLogs": [
                "bridge: warm session ended",
                "[2026-12-19T21:19:02Z] mic opened",
                "line one\r\nline two",
                "esc\u{1B}[2Jape\u{07}",
                "",
                "   ",
                String(repeating: "y", count: 3000),
            ],
        ])
        XCTAssertEqual(response.serverTime, t0.timeIntervalSince1970)
        XCTAssertFalse(
            String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains("bridge: warm"),
            "the lines are kept, not sent back")

        let stamp = PhoneSyncDictations.timestamp(t0)
        XCTAssertEqual(try logLines(rig.logURL), [
            "[\(stamp)][Raj’s iPhone] bridge: warm session ended",
            "[2026-12-19T21:19:02Z][Raj’s iPhone] mic opened",
            "[\(stamp)][Raj’s iPhone] line one line two",
            "[\(stamp)][Raj’s iPhone] esc[2Jape",
            "[\(stamp)][Raj’s iPhone] " + String(repeating: "y", count: 1024),
        ])
        XCTAssertEqual(try permissions(rig.logURL), 0o600)
        let bytes = try Data(contentsOf: rig.logURL)
        XCTAssertEqual(bytes.last, 0x0A, "every line ends in a newline")
        XCTAssertFalse(bytes.contains { ($0 < 0x20 && $0 != 0x0A && $0 != 0x09) || $0 == 0x7F })

        // Nothing that was said is in the log, and nothing logged is in history.
        let written = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(written.contains("quarterly"))
        XCTAssertEqual(History.entries(from: rig.historyURL).map(\.text), [secret])
        XCTAssertFalse(
            String(decoding: try Data(contentsOf: rig.historyURL), as: UTF8.self).contains("bridge: warm"))

        // A second sync appends, under the name this sync gave; a broken entry is dropped alone.
        rig.clock.now = t0.addingTimeInterval(90)
        _ = try await sync(rig, token: token, [
            "deviceName": "Raj’s [new] iPhone", "diagnosticLogs": ["sync ok", 7, ["nested"], "second"],
        ])
        let later = PhoneSyncDictations.timestamp(t0.addingTimeInterval(90))
        XCTAssertEqual(try logLines(rig.logURL).suffix(2), [
            "[\(later)][Raj’s (new) iPhone] sync ok", "[\(later)][Raj’s (new) iPhone] second",
        ])
        XCTAssertEqual(try logLines(rig.logURL).count, 7)
        XCTAssertEqual(try permissions(rig.logURL), 0o600)

        // `diagnosticLogs` that is not a list is ignored, and the sync still succeeds.
        _ = try await sync(rig, token: token, ["diagnosticLogs": "one big string"])
        XCTAssertEqual(try logLines(rig.logURL).count, 7)

        // The same gates as every sync: no token, a revoked token and a web page write nothing.
        let body: [String: Any] = ["deviceId": "IPHONE-1", "since": 0, "diagnosticLogs": ["should never land"]]
        let missing = await rig.engine.respond(to: try request("POST", "/v1/sync", json: body), connection: connection)
        XCTAssertEqual(missing.status, 401)
        var fromBrowser = try request("POST", "/v1/sync", token: token, json: body)
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        let revoked = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: body), connection: connection)
        XCTAssertEqual(revoked.status, 401)
        XCTAssertFalse(try logLines(rig.logURL).contains { $0.contains("should never land") })
        XCTAssertEqual(try logLines(rig.logURL).count, 7)
    }

    func testLogsEndpointNeedsAPairedIPhoneAndWritesSanitizedLines() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        // Unauthorized: 401, and no file.
        let missing = try await logs(rig, token: nil, ["nope"])
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(missing.headers["WWW-Authenticate"], "Bearer")
        XCTAssertEqual(try object(missing) as? [String: String], ["error": "Unauthorized"])
        for bad in [PhoneSyncCrypto.makeToken(), String(token.dropLast()), token.uppercased(), token + "00", ""] {
            let response = try await logs(rig, token: bad, ["nope"])
            XCTAssertEqual(response.status, 401, bad)
        }
        var basic = try request("POST", "/v1/logs", json: ["lines": ["nope"]])
        basic.headers["authorization"] = "Basic \(token)"
        let wrongScheme = await rig.engine.respond(to: basic, connection: connection)
        XCTAssertEqual(wrongScheme.status, 401)

        // A web page (`Origin`) is refused even with a good token; other methods are not routes.
        var fromBrowser = try request("POST", "/v1/logs", token: token, json: ["lines": ["nope"]])
        fromBrowser.headers["origin"] = "http://192.168.1.20:48391"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        let get = await rig.engine.respond(to: try request("GET", "/v1/logs", token: token), connection: connection)
        XCTAssertEqual(get.status, 405)
        XCTAssertEqual(get.headers["Allow"], "POST")

        // Malformed bodies: 400.
        for body in ["{nope", "{}", #"{"lines":"one string"}"#, #"{"lines":{"0":"x"}}"#, #"["a","b"]"#, ""] {
            var malformed = try request("POST", "/v1/logs", token: token)
            malformed.body = Data(body.utf8)
            let response = await rig.engine.respond(to: malformed, connection: connection)
            XCTAssertEqual(response.status, 400, body)
            XCTAssertEqual(try object(response) as? [String: String], ["error": "Invalid JSON body"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.logURL.path), "nothing above reached the file")

        // An empty batch is fine and writes nothing.
        let empty = try await logs(rig, token: token, [String]())
        XCTAssertEqual(empty.status, 200)
        XCTAssertEqual(String(decoding: empty.body, as: UTF8.self), #"{"written":0}"#)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.logURL.path))

        let good = try await logs(rig, token: token, [
            "keyboard: voice bridge ready",
            "2026-12-19T21:19:02.418Z live activity started",
            "multi\nline\r\nentry",
            "\u{1B}]0;title\u{07}hidden",
            "\t",
            42,
            "tab\tseparated",
        ])
        XCTAssertEqual(good.status, 200)
        XCTAssertEqual(String(decoding: good.body, as: UTF8.self), #"{"written":5}"#)
        let stamp = PhoneSyncDictations.timestamp(t0)
        XCTAssertEqual(try logLines(rig.logURL), [
            "[\(stamp)][Raj’s iPhone] keyboard: voice bridge ready",
            "[2026-12-19T21:19:02.418Z][Raj’s iPhone] live activity started",
            "[\(stamp)][Raj’s iPhone] multi line entry",
            "[\(stamp)][Raj’s iPhone] ]0;titlehidden",
            "[\(stamp)][Raj’s iPhone] tab\tseparated",
        ])
        XCTAssertEqual(try permissions(rig.logURL), 0o600)

        // No name in the request: the name it paired with. A hostile name cannot forge a line.
        let unnamed = await rig.engine.respond(
            to: try request("POST", "/v1/logs", token: token, json: ["lines": ["no name given"]]), connection: connection)
        XCTAssertEqual(String(decoding: unnamed.body, as: UTF8.self), #"{"written":1}"#)
        _ = try await logs(rig, token: token, ["spoofed"], deviceName: "x]\n[2026-01-01T00:00:00Z][Mac] forged")
        XCTAssertEqual(try logLines(rig.logURL).suffix(2), [
            "[\(stamp)][Raj’s iPhone] no name given",
            "[\(stamp)][x)(2026-01-01T00:00:00Z)(Mac) forged] spoofed",
        ])
        XCTAssertEqual(try logLines(rig.logURL).count, 7)

        // Logs do not count as a sync, and are not history.
        XCTAssertNil(rig.engine.devices.devices.first?.lastSyncedAt)
        XCTAssertTrue(History.entries(from: rig.historyURL).isEmpty)

        // Unpaired: turned away at once.
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        let revoked = try await logs(rig, token: token, ["after unpair"])
        XCTAssertEqual(revoked.status, 401)
        XCTAssertEqual(try logLines(rig.logURL).count, 7)
    }

    func testALogBatchStopsAtFiveHundredLinesAndOneHundredTwentyEightKilobytes() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncProtocol.maxLogLines, 500)
        XCTAssertEqual(PhoneSyncProtocol.maxLogBatchBytes, 128 * 1024)
        XCTAssertEqual(PhoneSyncProtocol.maxLogLineLength, 1024)

        // 700 short lines: the first 500 are kept.
        let many = try await logs(rig, token: token, (0..<700).map { "line \($0)" })
        XCTAssertEqual(String(decoding: many.body, as: UTF8.self), #"{"written":500}"#)
        let kept = try logLines(rig.logURL)
        XCTAssertEqual(kept.count, 500)
        XCTAssertTrue(kept.first?.hasSuffix("] line 0") == true)
        XCTAssertTrue(kept.last?.hasSuffix("] line 499") == true)

        // 400 full-length lines are over 128 KB: whole lines up to the limit, never a cut one.
        try FileManager.default.removeItem(at: rig.logURL)
        let long = String(repeating: "w", count: 2000)
        let heavy = try await logs(rig, token: token, Array(repeating: long, count: 400))
        let written = try XCTUnwrap(try object(heavy)["written"] as? Int)
        let size = try Data(contentsOf: rig.logURL).count
        XCTAssertLessThanOrEqual(size, 128 * 1024)
        let each = "[\(PhoneSyncDictations.timestamp(t0))][Raj’s iPhone] ".utf8.count + 1024 + 1
        XCTAssertEqual(written, (128 * 1024) / each)
        XCTAssertEqual(size, written * each)
        XCTAssertLessThan(written, 400)
        XCTAssertTrue(try logLines(rig.logURL).allSatisfy { $0.hasSuffix(String(repeating: "w", count: 1024)) && $0.utf8.count == each - 1 })

        // The same limits hold for `diagnosticLogs` in a sync.
        try FileManager.default.removeItem(at: rig.logURL)
        _ = try await sync(rig, token: token, ["diagnosticLogs": (0..<700).map { "s \($0)" }])
        XCTAssertEqual(try logLines(rig.logURL).count, 500)
        let rendered = PhoneSyncDiagnosticLog.render(Array(repeating: long, count: 400), deviceName: "Raj’s iPhone", now: t0)
        XCTAssertEqual(rendered.count, written)
        XCTAssertEqual(rendered.data.count, size)
    }

    func testTheLogRotatesToOneOlderFileAtItsSizeLimit() async throws {
        XCTAssertEqual(PhoneSyncProtocol.maxLogFileBytes, 5 * 1024 * 1024)
        let rig = makeRig(maxLogBytes: 400)
        let token = try await pair(rig)
        let rotated = rig.logURL.deletingLastPathComponent().appendingPathComponent("iphone.log.1")
        XCTAssertEqual(PhoneSyncDiagnosticLog(url: rig.logURL).rotatedURL, rotated)
        let prefix = "[\(PhoneSyncDictations.timestamp(t0))][Raj’s iPhone] "
        func batch(_ name: String) -> [String] { (0..<3).map { "\(name) \($0) " + String(repeating: "-", count: 60) } }
        let batchBytes = batch("a").reduce(0) { $0 + prefix.utf8.count + $1.utf8.count + 1 }
        XCTAssertTrue((201...399).contains(batchBytes), "one batch fits, two do not: \(batchBytes)")

        // Under the limit: one file, no rotation.
        _ = try await logs(rig, token: token, batch("a"))
        XCTAssertEqual(try Data(contentsOf: rig.logURL).count, batchBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rotated.path))

        // The write that would cross the limit rotates first: the old lines move whole.
        _ = try await logs(rig, token: token, batch("b"))
        XCTAssertEqual(try logLines(rotated).map { String($0.dropFirst(prefix.count).prefix(3)) }, ["a 0", "a 1", "a 2"])
        XCTAssertEqual(try logLines(rig.logURL).map { String($0.dropFirst(prefix.count).prefix(3)) }, ["b 0", "b 1", "b 2"])
        XCTAssertEqual(try permissions(rig.logURL), 0o600)
        XCTAssertEqual(try permissions(rotated), 0o600)
        XCTAssertLessThanOrEqual(try Data(contentsOf: rig.logURL).count, 400)

        // Rotating again replaces `iphone.log.1`: there are only ever two files.
        _ = try await sync(rig, token: token, ["diagnosticLogs": batch("c")])
        XCTAssertEqual(try logLines(rotated).map { String($0.dropFirst(prefix.count).prefix(3)) }, ["b 0", "b 1", "b 2"])
        XCTAssertEqual(try logLines(rig.logURL).map { String($0.dropFirst(prefix.count).prefix(3)) }, ["c 0", "c 1", "c 2"])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: rig.logURL.deletingLastPathComponent().path).sorted(),
            ["iphone.log", "iphone.log.1"])

        // Exactly at the limit is still inside it.
        let exact = PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("exact/iphone.log"), maxBytes: 80)
        let forty = String(repeating: "e", count: 40 - "[\(PhoneSyncDictations.timestamp(t0))][i] ".utf8.count - 1)
        XCTAssertEqual(exact.append([forty], deviceName: "i", now: t0), 1)
        XCTAssertEqual(exact.append([forty], deviceName: "i", now: t0), 1)
        XCTAssertEqual(try Data(contentsOf: exact.url).count, 80)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exact.rotatedURL.path))
        XCTAssertEqual(exact.append(["one more"], deviceName: "i", now: t0), 1)
        XCTAssertEqual(try Data(contentsOf: exact.rotatedURL).count, 80)
        XCTAssertEqual(try logLines(exact.url).count, 1)

        // A file that was left readable by others is made private again; a symlink is not followed.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: exact.url.path)
        XCTAssertEqual(exact.append(["tighten"], deviceName: "i", now: t0), 1)
        XCTAssertEqual(try permissions(exact.url), 0o600)
        let target = tmp.appendingPathComponent("elsewhere.txt")
        try Data("untouched\n".utf8).write(to: target)
        let linked = PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("linked/iphone.log"))
        try FileManager.default.createDirectory(at: linked.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.url, withDestinationURL: target)
        XCTAssertEqual(linked.append(["through a link"], deviceName: "i", now: t0), 0)
        XCTAssertEqual(String(decoding: try Data(contentsOf: target), as: UTF8.self), "untouched\n")
    }

    func testLoopbackLogsRoundTrip() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        let body: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "lines": ["over the wire\r\nfor real"]]

        let unauthenticated = try await http("POST", "/v1/logs", port: port, json: body)
        XCTAssertEqual(unauthenticated.status, 401)
        XCTAssertEqual(unauthenticated.headers["www-authenticate"], "Bearer")
        let forged = try await http("POST", "/v1/logs", port: port, token: PhoneSyncCrypto.makeToken(), json: body)
        XCTAssertEqual(forged.status, 401)
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let withOrigin = await raw(Data((
            "POST /v1/logs HTTP/1.1\r\nHost: x\r\nOrigin: https://evil.example\r\nAuthorization: Bearer \(token)\r\n"
                + "Content-Length: \(payload.utf8.count)\r\n\r\n" + payload).utf8), port: port)
        XCTAssertTrue(withOrigin.hasPrefix("HTTP/1.1 403 "), withOrigin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.logURL.path))

        let kept = try await http("POST", "/v1/logs", port: port, token: token, json: body)
        XCTAssertEqual(kept.status, 200)
        XCTAssertEqual(kept.json["written"] as? Int, 1)
        XCTAssertEqual(Set(kept.json.keys), ["written"])
        XCTAssertEqual(kept.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(try logLines(rig.logURL), ["[\(PhoneSyncDictations.timestamp(t0))][Raj’s iPhone] over the wire for real"])

        var synced = body
        synced["lines"] = nil
        synced["since"] = 0
        synced["diagnosticLogs"] = ["from a sync"]
        let sync = try await http("POST", "/v1/sync", port: port, token: token, json: synced)
        XCTAssertEqual(sync.status, 200)
        XCTAssertNil(sync.json["written"])
        XCTAssertEqual(try logLines(rig.logURL).last, "[\(PhoneSyncDictations.timestamp(t0))][Raj’s iPhone] from a sync")
        XCTAssertEqual(try permissions(rig.logURL), 0o600)
    }

    // MARK: - 12. Learned corrections

    private func learnedRig(_ name: String = "learned") -> Rig {
        makeRig(name: name, syncsLearned: true)
    }

    /// The `learnedCorrections` of a sync reply, as the JSON the iPhone decodes.
    private func corrections(_ rig: Rig, token: String, _ payload: [String: Any] = [:]) async throws -> [[String: Any]] {
        var body: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]
        body.merge(payload) { _, new in new }
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: body), connection: connection)
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        return try XCTUnwrap(try object(response)["learnedCorrections"] as? [[String: Any]])
    }

    func testLearnedCorrectionsGoToTheIPhoneWithKindAndConfidence() async throws {
        let rig = learnedRig()
        rig.app.learned = LearnedStore(entries: [
            LearnedEntry(heard: "Ania", intended: "Anya", kind: .term, status: .active, count: 3),
            LearnedEntry(
                heard: "cloud", intended: "Claude", kind: .termFromWord, status: .active, count: 2, kept: 4,
                contexts: [LearnedEntry.Context(left: ["ask"], right: ["code"], bundleID: "com.apple.Notes", date: t0)]),
            // Not trusted yet, and forgotten: neither leaves this Mac.
            LearnedEntry(heard: "Tanya", intended: "Tania", kind: .term, status: .pending, count: 0),
            LearnedEntry(heard: "broad", intended: "prod", kind: .confusion, status: .muted, count: 5),
        ])
        let token = try await pair(rig)

        let sent = try await corrections(rig, token: token)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(
            Set(sent[0].keys), ["id", "heard", "intended", "kind", "confidence", "count", "updatedAt", "deleted"])
        XCTAssertEqual(sent[0]["id"] as? String, PhoneSyncCorrections.stableID(forKey: "ania→Anya"))
        XCTAssertEqual(sent[0]["heard"] as? String, "Ania")
        XCTAssertEqual(sent[0]["intended"] as? String, "Anya")
        XCTAssertEqual(sent[0]["kind"] as? String, "term")
        XCTAssertEqual(sent[0]["confidence"] as? Double, 0.75)
        XCTAssertEqual(sent[0]["count"] as? Int, 3)
        XCTAssertEqual(sent[0]["updatedAt"] as? Double, t0.timeIntervalSince1970)
        XCTAssertEqual(sent[0]["deleted"] as? Bool, false)

        // A correction that involves an everyday word says which words it was seen next to, and
        // is less sure of itself the more often the word was left alone.
        XCTAssertEqual(
            Set(sent[1].keys),
            [
                "id", "heard", "intended", "kind", "confidence", "count", "contextBefore", "contextAfter", "updatedAt",
                "deleted",
            ])
        XCTAssertEqual(sent[1]["kind"] as? String, "termFromWord")
        XCTAssertEqual(sent[1]["confidence"] as? Double, 0.5)
        XCTAssertEqual(sent[1]["contextBefore"] as? [String], ["ask"])
        XCTAssertEqual(sent[1]["contextAfter"] as? [String], ["code"])
        let body = String(describing: sent)
        XCTAssertFalse(body.contains("com.apple.Notes"), "which app a correction was made in stays on this Mac")
        XCTAssertFalse(body.contains("Tania"))
        XCTAssertFalse(body.contains("prod"))

        // Sending is all that happened: `learned.json` was not touched, and the table is kept.
        XCTAssertEqual(rig.app.learnedApplies, 0)
        rig.engine.flush()
        XCTAssertEqual(PhoneSyncState.load(from: rig.stateURL).learned.records.map(\.key), ["ania→Anya", "cloud→Claude"])
        XCTAssertEqual(try permissions(rig.stateURL), 0o600)

        // The same sync again says the same thing, with the same identifiers and times.
        rig.clock.now = t0.addingTimeInterval(600)
        let again = try await corrections(rig, token: token)
        XCTAssertEqual(again.map { $0["id"] as? String }, sent.map { $0["id"] as? String })
        XCTAssertEqual(again.map { $0["updatedAt"] as? Double }, sent.map { $0["updatedAt"] as? Double })
    }

    func testAnOlderIPhoneThatOmitsLearnedCorrectionsStillSyncs() async throws {
        // A state file from before learned corrections were synced has no `learned` table.
        let rig = learnedRig()
        try FileManager.default.createDirectory(
            at: rig.stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old: [String: Any] = [
            "version": 1,
            "vocabulary": ["records": [[
                "id": "V-KEEP", "key": "t:Kubernetes", "value": "Kubernetes",
                "updatedAt": t0.timeIntervalSince1970 - 900, "deleted": false,
            ]]],
            "snippets": ["records": []],
        ]
        try JSONSerialization.data(withJSONObject: old).write(to: rig.stateURL)
        XCTAssertEqual(PhoneSyncState.load(from: rig.stateURL).vocabulary.records.map(\.id), ["V-KEEP"])

        rig.app.config.vocabulary = ["Kubernetes"]
        rig.app.config.snippets = ["sig": "Best, Raj"]
        rig.app.learned = LearnedStore(entries: [
            LearnedEntry(heard: "Ania", intended: "Anya", kind: .term, status: .active, count: 1),
        ])
        let token = try await pair(rig)

        // The body an older build sends: no `learnedCorrections` key at all.
        let response = await rig.engine.respond(
            to: try request(
                "POST", "/v1/sync", token: token,
                json: [
                    "deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0,
                    "vocabulary": [[
                        "id": "V-PHONE", "spoken": "gonna", "replacement": "going to",
                        "updatedAt": t0.timeIntervalSince1970 - 60, "deleted": false,
                    ]],
                    "snippets": [[
                        "id": "S-PHONE", "trigger": "addr", "expansion": "12 MG Road",
                        "updatedAt": t0.timeIntervalSince1970 - 60, "deleted": false,
                    ]],
                ]),
            connection: connection)
        XCTAssertEqual(response.status, 200)
        let reply = try JSONDecoder().decode(YapSyncResponse.self, from: response.body)
        XCTAssertEqual(Set(reply.vocabulary.map(\.id)), ["V-KEEP", "V-PHONE"], "the old table was read, not reset")
        XCTAssertEqual(Set(reply.snippets.map(\.trigger)), ["sig", "addr"])
        XCTAssertEqual(rig.app.config.replacements, ["gonna": "going to"])
        XCTAssertEqual(rig.app.config.snippets, ["sig": "Best, Raj", "addr": "12 MG Road"])
        // It gets this Mac's corrections anyway (a decoder that does not know the key skips it),
        // and nothing it left out is taken as a removal.
        XCTAssertEqual(reply.learnedCorrections?.map(\.intended), ["Anya"])
        XCTAssertEqual(reply.learnedCorrections?.first?.deleted, false)
        XCTAssertEqual(rig.app.learnedApplies, 0)
        XCTAssertEqual(rig.app.learned.entries.map(\.status), [.active])

        // What an older iPhone decodes the reply into: every key it knows is still there.
        struct OldReply: Decodable {
            var dictations: [YapSyncDictation]
            var vocabulary: [YapSyncVocabularyEntry]
            var snippets: [YapSyncSnippet]
            var ambientTurns: [YapSyncAmbientTurn]
            var serverTime: Double
            var macName: String
        }
        XCTAssertEqual(try JSONDecoder().decode(OldReply.self, from: response.body).vocabulary.count, 2)

        // A Mac whose app does not hand over `learned.json` leaves the key out altogether.
        let plain = makeRig(name: "plain")
        let plainToken = try await pair(plain)
        let bare = await plain.engine.respond(
            to: try request("POST", "/v1/sync", token: plainToken, json: [
                "deviceId": "IPHONE-1", "since": 0,
                "learnedCorrections": [["id": "L-1", "heard": "Ania", "intended": "Anya", "updatedAt": 5]],
            ]),
            connection: connection)
        XCTAssertEqual(bare.status, 200)
        XCTAssertNil(try object(bare)["learnedCorrections"])
        XCTAssertEqual(plain.app.learnedApplies, 0)

        // The payload decodes with the key missing, null, or holding things that are not hints.
        for body in [
            #"{"deviceId":"IPHONE-1","since":0}"#,
            #"{"deviceId":"IPHONE-1","since":0,"learnedCorrections":null}"#,
        ] {
            XCTAssertNil(try JSONDecoder().decode(YapSyncPayload.self, from: Data(body.utf8)).learnedCorrections, body)
        }
        let mixed = #"{"learnedCorrections":["nope",7,{"heard":"Ania","intended":"Anya"},{"id":"L-2","heard":"clawd","intended":"Claude","confidence":0.9,"updatedAt":12.5,"deleted":true}]}"#
        let hints = try XCTUnwrap(try JSONDecoder().decode(YapSyncPayload.self, from: Data(mixed.utf8)).learnedCorrections)
        XCTAssertEqual(hints.map(\.heard), ["Ania", "clawd"])
        XCTAssertEqual(hints[0], PhoneSyncCorrectionHint(id: "", heard: "Ania", intended: "Anya", updatedAt: 0))
        XCTAssertEqual(hints[1].confidence, 0.9)
        XCTAssertTrue(hints[1].deleted)
    }

    func testLearnedCorrectionsFromTheIPhoneBecomeCorrectionsOnThisMac() async throws {
        let rig = learnedRig()
        rig.app.config.replacements = ["gonna": "going to"]
        let token = try await pair(rig)
        let stamp = t0.timeIntervalSince1970

        let payload: [String: Any] = [
            "learnedCorrections": [
                ["id": "L-1", "heard": "super base", "intended": "Supabase", "count": 2, "updatedAt": stamp - 30, "deleted": false],
                // No identifier: this Mac names it after the pair, as the iPhone can too.
                ["heard": "Ania", "intended": "Anya", "updatedAt": stamp - 20],
            ],
            "vocabulary": [[
                "id": "V-1", "spoken": "Yap", "replacement": "Yap", "updatedAt": stamp - 10, "deleted": false,
            ]],
            "snippets": [[
                "id": "S-1", "trigger": "addr", "expansion": "12 MG Road", "updatedAt": stamp - 10, "deleted": false,
            ]],
        ]
        let sent = try await corrections(rig, token: token, payload)

        // Both are in `learned.json`, classified by this Mac's own rules and switched on.
        XCTAssertEqual(rig.app.learnedApplies, 1)
        XCTAssertEqual(rig.app.learned.entries.map(\.id), ["super base→Supabase", "ania→Anya"])
        let supabase = try XCTUnwrap(rig.app.learned.entry(id: "super base→Supabase"))
        XCTAssertEqual(supabase.kind, .spelling)
        XCTAssertEqual(supabase.status, .active)
        XCTAssertEqual(supabase.count, 2)
        XCTAssertEqual(supabase.firstSeen, t0)
        XCTAssertEqual(rig.app.learned.entry(id: "ania→Anya")?.heard, "Ania", "the casing the iPhone heard is kept")
        XCTAssertEqual(rig.app.learned.entry(id: "ania→Anya")?.kind, .term)
        // And they work: the next dictation on this Mac is corrected.
        XCTAssertEqual(
            LearnedRules(entries: rig.app.learned.entries).apply(to: "ask Ania about super base").text,
            "ask Anya about Supabase")

        // The iPhone hears them back under the identifiers and times it gave.
        XCTAssertEqual(sent.map { $0["id"] as? String }, ["L-1", PhoneSyncCorrections.stableID(forKey: "ania→Anya")])
        XCTAssertEqual(sent.map { $0["updatedAt"] as? Double }, [stamp - 30, stamp - 20])
        XCTAssertEqual(sent.map { $0["kind"] as? String }, ["spelling", "term"])
        XCTAssertEqual(sent.map { $0["deleted"] as? Bool }, [false, false])

        // Vocabulary and snippets went through in the same request.
        XCTAssertEqual(rig.app.config.vocabulary, ["Yap"])
        XCTAssertEqual(rig.app.config.snippets, ["addr": "12 MG Road"])
        XCTAssertEqual(rig.app.config.replacements, ["gonna": "going to"])
        XCTAssertEqual(rig.app.applyCount, 1)

        // The same request again changes nothing anywhere.
        rig.clock.now = t0.addingTimeInterval(120)
        let again = try await corrections(rig, token: token, payload)
        XCTAssertEqual(rig.app.learnedApplies, 1)
        XCTAssertEqual(rig.app.applyCount, 1)
        XCTAssertEqual(again.map { $0["id"] as? String }, sent.map { $0["id"] as? String })
        XCTAssertEqual(again.map { $0["updatedAt"] as? Double }, sent.map { $0["updatedAt"] as? Double })
        XCTAssertEqual(rig.app.learned.entry(id: "super base→Supabase")?.count, 2)

        // A second iPhone is told about them without having sent anything.
        let other = try await pair(rig, deviceId: "IPHONE-2", name: "Pooja’s iPhone")
        let told = try await corrections(rig, token: other, ["deviceId": "IPHONE-2"])
        XCTAssertEqual(told.map { $0["intended"] as? String }, ["Supabase", "Anya"])

        // A sound-alike of two everyday words needs two sightings here, so one from the iPhone is
        // kept, watched, and reported as not yet sure.
        let confusion = try await corrections(rig, token: token, [
            "learnedCorrections": [["id": "L-3", "heard": "broad", "intended": "prod", "updatedAt": stamp + 200]],
        ])
        let prod = try XCTUnwrap(rig.app.learned.entry(id: "broad→prod"))
        XCTAssertEqual(prod.kind, .confusion)
        XCTAssertEqual(prod.status, .pending)
        let reported = try XCTUnwrap(confusion.first { $0["id"] as? String == "L-3" })
        XCTAssertEqual(reported["deleted"] as? Bool, false)
        XCTAssertEqual(reported["confidence"] as? Double, 0.25)
        let later = try await corrections(rig, token: token)
        XCTAssertEqual(later.first { $0["id"] as? String == "L-3" }?["deleted"] as? Bool, false, "and it is not dropped next time")

        // One that depends on the words around it brings those words with it, tidied up.
        let contextual = try await corrections(rig, token: token, [
            "learnedCorrections": [[
                "id": "L-4", "heard": "cloud", "intended": "Claude", "count": 4, "updatedAt": stamp + 300,
                "contextBefore": ["Ask", "use", "ask", "two words", "", "with"], "contextAfter": ["code"],
            ]],
        ])
        let claude = try XCTUnwrap(rig.app.learned.entry(id: "cloud→Claude"))
        XCTAssertEqual(claude.kind, .termFromWord)
        XCTAssertEqual(claude.status, .active)
        XCTAssertEqual(claude.count, 4)
        XCTAssertEqual(claude.contexts.map(\.left), [["ask", "use"], ["with"]])
        XCTAssertEqual(claude.contexts.map(\.right), [["code"], []])
        XCTAssertNil(claude.contexts.first?.bundleID)
        let echoed = try XCTUnwrap(contextual.first { $0["id"] as? String == "L-4" })
        XCTAssertEqual(echoed["contextBefore"] as? [String], ["with", "ask", "use"])
        XCTAssertEqual(echoed["contextAfter"] as? [String], ["code"])
        // The context is there for the Mac to weigh, and a word that sounds alike elsewhere is left alone.
        XCTAssertEqual(
            LearnedRules(entries: rig.app.learned.entries).apply(to: "the cloud looked grey today").text,
            "the cloud looked grey today")
    }

    func testForgettingALearnedCorrectionTravelsBothWays() async throws {
        let rig = learnedRig()
        rig.app.learned = LearnedStore(entries: [
            LearnedEntry(heard: "Ania", intended: "Anya", kind: .term, status: .active, count: 3),
            LearnedEntry(heard: "clawd", intended: "Claude", kind: .term, status: .active, count: 2),
        ])
        let token = try await pair(rig)
        let first = try await corrections(rig, token: token)
        let anya = try XCTUnwrap(first[0]["id"] as? String)
        let claude = try XCTUnwrap(first[1]["id"] as? String)

        // Forgotten on this Mac: the iPhone is told to remove it, and nothing else about it.
        rig.app.learned.forget(id: "clawd→Claude")
        rig.clock.now = t0.addingTimeInterval(60)
        let afterForget = try await corrections(rig, token: token)
        let gone = try XCTUnwrap(afterForget.first { $0["id"] as? String == claude })
        XCTAssertEqual(Set(gone.keys), ["id", "heard", "intended", "updatedAt", "deleted"])
        XCTAssertEqual(gone["deleted"] as? Bool, true)
        XCTAssertEqual(gone["heard"] as? String, "clawd")
        XCTAssertEqual(gone["intended"] as? String, "Claude")
        XCTAssertEqual(gone["updatedAt"] as? Double, t0.timeIntervalSince1970 + 60)
        XCTAssertEqual(afterForget.first { $0["id"] as? String == anya }?["deleted"] as? Bool, false)

        // Removed on the iPhone: forgotten here, for good.
        rig.clock.now = t0.addingTimeInterval(300)
        let removal: [String: Any] = [
            "id": anya, "heard": "Ania", "intended": "Anya", "updatedAt": t0.timeIntervalSince1970 + 200, "deleted": true,
        ]
        let afterRemoval = try await corrections(rig, token: token, ["learnedCorrections": [removal]])
        XCTAssertEqual(rig.app.learnedApplies, 1)
        XCTAssertEqual(rig.app.learned.entry(id: "ania→Anya")?.status, .muted)
        XCTAssertTrue(LearnedRules(entries: rig.app.learned.entries).isEmpty)
        XCTAssertEqual(afterRemoval.map { $0["deleted"] as? Bool }, [true, true])

        // An older removal of something still wanted here does not win.
        rig.app.learned = LearnedStore(entries: [
            LearnedEntry(heard: "gith hub", intended: "GitHub", kind: .spelling, status: .active, count: 1),
        ])
        rig.clock.now = t0.addingTimeInterval(400)
        let listed = try await corrections(rig, token: token)
        let github = try XCTUnwrap(listed.first { $0["intended"] as? String == "GitHub" }?["id"] as? String)
        _ = try await corrections(rig, token: token, [
            "learnedCorrections": [[
                "id": github, "heard": "gith hub", "intended": "GitHub",
                "updatedAt": t0.timeIntervalSince1970 + 100, "deleted": true,
            ]],
        ])
        XCTAssertEqual(rig.app.learned.entry(id: "gith hub→GitHub")?.status, .active)

        // A removal known only by the pair it names still finds the entry.
        rig.clock.now = t0.addingTimeInterval(500)
        _ = try await corrections(rig, token: token, [
            "learnedCorrections": [[
                "heard": "gith hub", "intended": "GitHub", "updatedAt": t0.timeIntervalSince1970 + 450, "deleted": true,
            ]],
        ])
        XCTAssertEqual(rig.app.learned.entry(id: "gith hub→GitHub")?.status, .muted)

        // So does one that names the pair under an identifier this Mac never heard of, even when
        // the entry here goes by a name another iPhone gave it.
        rig.clock.now = t0.addingTimeInterval(600)
        _ = try await corrections(rig, token: token, [
            "learnedCorrections": [["id": "FIRST-NAME", "heard": "super base", "intended": "Supabase", "updatedAt": t0.timeIntervalSince1970 + 550]],
        ])
        XCTAssertEqual(rig.app.learned.entry(id: "super base→Supabase")?.status, .active)
        rig.clock.now = t0.addingTimeInterval(700)
        let renamed = try await corrections(rig, token: token, [
            "learnedCorrections": [[
                "id": "OTHER-NAME", "heard": "Super Base", "intended": "Supabase",
                "updatedAt": t0.timeIntervalSince1970 + 650, "deleted": true,
            ]],
        ])
        XCTAssertEqual(rig.app.learned.entry(id: "super base→Supabase")?.status, .muted)
        XCTAssertEqual(renamed.first { $0["id"] as? String == "FIRST-NAME" }?["deleted"] as? Bool, true)
        XCTAssertNil(renamed.first { $0["id"] as? String == "OTHER-NAME" })
    }

    func testThisMacTurnsDownCorrectionsItWouldNeverLearn() async throws {
        let rig = learnedRig()
        // Forgotten here earlier: never learned again, whoever asks.
        rig.app.learned = LearnedStore(entries: [
            LearnedEntry(heard: "cloud", intended: "Claude", kind: .termFromWord, status: .muted, count: 4),
        ])
        let token = try await pair(rig)
        let stamp = t0.timeIntervalSince1970

        let sent = try await corrections(rig, token: token, [
            "learnedCorrections": [
                ["id": "BAD-1", "heard": "enable", "intended": "disable", "updatedAt": stamp],  // changes the meaning
                ["id": "BAD-2", "heard": "15", "intended": "16", "updatedAt": stamp],  // numbers
                ["id": "BAD-3", "heard": "then", "intended": "the", "updatedAt": stamp],  // a stop-word
                ["id": "BAD-4", "heard": "files", "intended": "file", "updatedAt": stamp],  // grammar
                ["id": "BAD-5", "heard": "Anya", "intended": "Anya", "updatedAt": stamp],  // nothing to correct
                ["id": "BAD-6", "heard": "banana", "intended": "Kubernetes", "updatedAt": stamp],  // not a sound-alike
                ["id": "BAD-7", "heard": "a→b", "intended": "Claude", "updatedAt": stamp],
                ["id": "BAD-8", "heard": String(repeating: "ania ", count: 20), "intended": "Anya", "updatedAt": stamp],
                ["id": "BAD-11", "heard": "Ania", "intended": String(repeating: "Anya", count: 40), "updatedAt": stamp],
                ["id": "BAD-9", "heard": "Ania", "intended": "Anya", "updatedAt": -1],
                ["id": "BAD-10", "heard": "", "intended": "", "updatedAt": stamp],
                ["id": "MUTED", "heard": "cloud", "intended": "Claude", "updatedAt": stamp + 50],
                ["id": "GOOD", "heard": "clawd", "intended": "Claude", "updatedAt": stamp],
            ],
        ])
        XCTAssertEqual(rig.app.learned.entries.map(\.id), ["cloud→Claude", "clawd→Claude"])
        XCTAssertEqual(rig.app.learned.entry(id: "cloud→Claude")?.status, .muted)
        XCTAssertEqual(rig.app.learned.entry(id: "clawd→Claude")?.status, .active)
        // The one it will not take back is answered with a removal, so the iPhone stops offering it.
        XCTAssertEqual(Set(sent.compactMap { $0["id"] as? String }), ["MUTED", "GOOD"])
        XCTAssertEqual(sent.first { $0["id"] as? String == "MUTED" }?["deleted"] as? Bool, true)
        XCTAssertEqual(sent.first { $0["id"] as? String == "GOOD" }?["deleted"] as? Bool, false)

        // With "Learn from my edits" off this Mac takes no new corrections, only removals.
        rig.app.config.learnFromEdits = false
        rig.clock.now = t0.addingTimeInterval(100)
        _ = try await corrections(rig, token: token, [
            "learnedCorrections": [
                ["id": "NEW", "heard": "Ania", "intended": "Anya", "updatedAt": stamp + 90],
                ["id": "GOOD", "heard": "clawd", "intended": "Claude", "updatedAt": stamp + 90, "deleted": true],
            ],
        ])
        XCTAssertNil(rig.app.learned.entry(id: "ania→Anya"))
        XCTAssertEqual(rig.app.learned.entry(id: "clawd→Claude")?.status, .muted)

        // The pairs this Mac's own learner accepts and refuses, straight from its rules.
        XCTAssertEqual(PhoneSyncCorrections.kind(heard: "Ania", intended: "Anya"), .term)
        XCTAssertEqual(PhoneSyncCorrections.kind(heard: "super base", intended: "Supabase"), .spelling)
        XCTAssertEqual(PhoneSyncCorrections.kind(heard: "cloud", intended: "Claude"), .termFromWord)
        XCTAssertEqual(PhoneSyncCorrections.kind(heard: "broad", intended: "prod"), .confusion)
        XCTAssertNil(PhoneSyncCorrections.kind(heard: "start", intended: "stop"))
        XCTAssertNil(PhoneSyncCorrections.kind(heard: "deploy", intended: "Deploy"))
        XCTAssertNil(PhoneSyncCorrections.kind(heard: "one two three four", intended: "Claude"))
    }

    func testBothDevicesLearningTheSamePairKeepOneEntry() async throws {
        let rig = learnedRig()
        rig.app.learned = LearnedStore(entries: [
            LearnedEntry(heard: "Ania", intended: "Anya", kind: .term, status: .active, count: 3),
        ])
        let token = try await pair(rig)
        let mine = PhoneSyncCorrections.stableID(forKey: "ania→Anya")
        XCTAssertEqual(mine, PhoneSyncText.stableID("yap.learned.v1", "ania→Anya"))
        XCTAssertEqual(PhoneSyncCorrections.key(heard: "ANIA", intended: "Anya"), "ania→Anya")
        let first = try await corrections(rig, token: token)
        XCTAssertEqual(first.map { $0["id"] as? String }, [mine])

        // The iPhone learned it too and named it after the pair: one entry, nothing to do.
        rig.clock.now = t0.addingTimeInterval(60)
        let same = try await corrections(rig, token: token, [
            "learnedCorrections": [["id": mine, "heard": "ania", "intended": "Anya", "updatedAt": t0.timeIntervalSince1970 - 5]],
        ])
        XCTAssertEqual(same.count, 1)
        XCTAssertEqual(same[0]["heard"] as? String, "Ania")

        // Or it made up a name of its own: this Mac's entry stands and the iPhone's copy is retired.
        let twin = try await corrections(rig, token: token, [
            "learnedCorrections": [["id": "PHONE-7", "heard": "Ania", "intended": "Anya", "updatedAt": t0.timeIntervalSince1970 - 500]],
        ])
        XCTAssertEqual(twin.count, 2)
        XCTAssertEqual(twin.first { $0["id"] as? String == mine }?["deleted"] as? Bool, false)
        XCTAssertEqual(twin.first { $0["id"] as? String == "PHONE-7" }?["deleted"] as? Bool, true)
        XCTAssertEqual(rig.app.learned.entries.count, 1)
        XCTAssertEqual(rig.app.learned.entries.first?.count, 3)
        XCTAssertEqual(rig.app.learnedApplies, 0)
    }

    // MARK: - 13. Vibes

    /// A PNG of one colour, or of noise that no encoder can make small.
    private func png(width: Int = 96, height: Int = 48, rgb: (UInt8, UInt8, UInt8) = (40, 90, 200), noisy: Bool = false) throws -> Data {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        pixels.withUnsafeMutableBufferPointer { buffer in
            for index in 0..<(width * height) {
                var color = rgb
                if noisy {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    color = (UInt8(truncatingIfNeeded: state >> 24), UInt8(truncatingIfNeeded: state >> 32), UInt8(truncatingIfNeeded: state >> 40))
                }
                buffer[index * 4] = color.0
                buffer[index * 4 + 1] = color.1
                buffer[index * 4 + 2] = color.2
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func pixelSize(_ data: Data) throws -> (width: Int, height: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (
            try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int),
            try XCTUnwrap(properties[kCGImagePropertyPixelHeight] as? Int)
        )
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// A finished session whose turns carry moods, ten seconds apart and eight seconds long.
    @discardableResult
    private func writeVibeSession(
        id: String, title: String, startedSecondsAgo: TimeInterval, isAmbient: Bool = false,
        turns: [(you: Bool, text: String, mood: String?)], sounds: [String] = [], in root: URL
    ) throws -> URL {
        let start = t0.addingTimeInterval(-startedSecondsAgo)
        let doc = MeetingTranscriptDocument(
            id: id, title: title, createdAt: iso(start),
            endedAt: iso(start.addingTimeInterval(Double(turns.count) * 10)), status: .completed,
            captureMode: .singleMic, languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Pooja", isYou: false),
                MeetingSpeaker(id: "S1", displayName: "Raj", isYou: true),
            ],
            segments: turns.enumerated().map { index, turn in
                MeetingSegment(
                    speakerId: turn.you ? "S1" : "S0", speakerLabel: turn.you ? "Raj" : "Pooja",
                    start: Double(index) * 10, end: Double(index) * 10 + 8, text: turn.text, channel: .mixed,
                    emotion: turn.mood, emotionScore: turn.mood == nil ? nil : 0.9)
            },
            soundEvents: sounds.enumerated().map { index, label in
                MeetingSoundEvent(label: label, category: "reaction", start: Double(index), end: Double(index) + 1, confidence: 0.9)
            },
            metrics: MeetingQualityMetadata(durationSeconds: Double(turns.count) * 10),
            isPinned: false, isAmbient: isAmbient)
        let dir = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        return dir
    }

    private struct VibesFixture {
        var environment: PhoneSyncVibesEnvironment
        var standup: URL
        var ambient: URL
        var standupCover: Data
        var homeCover: URL
        var ambientDayCover: URL
        var vibeCover: URL
    }

    /// Two days of a Mac's life: a meeting and four dictations today, an Ambient moment
    /// yesterday, a meeting from last month, and every kind of cover there is.
    private func makeVibesFixture(_ environment: PhoneSyncVibesEnvironment) throws -> VibesFixture {
        let root = environment.meetingsRoot
        let standup = try writeVibeSession(
            id: "mtg-standup", title: "Sprint planning", startedSecondsAgo: 3600,
            turns: [
                (true, "Let's ship the sync endpoint this week", "happy"),
                (false, "I can take the artwork cache", "neutral"),
                (true, "Great, that unblocks the iPhone build", "happy"),
                (false, "The deadline worries me though", "angry"),
                (false, "We'll manage", nil),
            ],
            sounds: ["Laughter", "Applause", "laughter"], in: root)
        let ambient = try writeVibeSession(
            id: "amb-walk", title: "Coffee with Pooja", startedSecondsAgo: 34 * 3600, isAmbient: true,
            turns: [(false, "The old house felt so quiet", "sad"), (true, "It did, I miss it", "neutral")],
            sounds: ["Music"], in: root)
        try writeVibeSession(
            id: "mtg-old", title: "Quarterly review", startedSecondsAgo: 40 * 86400,
            turns: [(true, "Old news from last month entirely", "happy")], in: root)

        // The meeting's cover, with the colours and caption the Mac saved beside it.
        let standupCover = try png(rgb: (51, 102, 204))
        let standupCoverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: standup)
        try write(standupCover, to: standupCoverURL)
        let palette = CoverColorPalette(
            dominant: .init(r: 0.2, g: 0.4, b: 0.8), secondary: .init(r: 0.8, g: 0.2, b: 0.4),
            accent: .init(r: 1, g: 0.8, b: 0))
        try write(try JSONEncoder().encode(palette), to: CoverColorPalette.sidecarURL(for: standupCoverURL))
        CoverImageMetadata.save(
            CoverImageMetadata(line: "Four voices, one plan", motifKey: "m", dominantHue: 0.6, paletteNames: ["blue"], updatedAt: t0),
            forImageAt: standupCoverURL)
        // What the brief and the pinned moments say about it.
        let brief = MeetingBrief(
            summary: "We agreed to ship the sync endpoint this week.", decisions: ["Pooja owns the artwork cache"])
        try write(
            try JSONEncoder().encode(MeetingAgentSurface(panels: [MeetingBriefGenerator.panel(from: brief)])),
            to: MeetingAgentPanelStore.panelsURL(in: standup))
        MeetingStore.saveMoments([MeetingMoment(timestampSeconds: 12, userNote: "Ship by Friday")], in: standup)
        // The Ambient moment has a cover and nothing beside it.
        try write(try png(rgb: (200, 120, 40)), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: ambient))

        try writeHistory(
            [
                HistoryEntry(
                    at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(-600)), text: "Ship the phone sync build today please",
                    raw: nil, audioSeconds: 6, transcribeMs: 40, delivery: "pasted", emotion: "happy", emotionScore: 0.9),
                HistoryEntry(
                    at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(-500)), text: "Remind me to review the artwork cache",
                    raw: nil, audioSeconds: 5, transcribeMs: 40, delivery: "pasted", emotion: "happy", emotionScore: 0.8),
                HistoryEntry(
                    at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(-400)), text: "Add a note about the release",
                    raw: nil, audioSeconds: 4, transcribeMs: 40, delivery: "pasted", emotion: "neutral", emotionScore: 0.9),
                // A "neutral" the tagger was not sure of is a dictation, but not a mood.
                HistoryEntry(
                    at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(-300)), text: "Okay sounds fine",
                    raw: nil, audioSeconds: 3, transcribeMs: 40, delivery: "pasted", emotion: "neutral", emotionScore: 0.2),
                // Someone else at the keyboard is not the user's voice.
                HistoryEntry(
                    at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(-200)), text: "Someone else dictating angrily",
                    raw: nil, audioSeconds: 9, transcribeMs: 40, delivery: "pasted", emotion: "angry", emotionScore: 0.9,
                    speaker: "Pooja", isYou: false),
            ],
            to: environment.historyURL)

        // Today's Home cover, yesterday's Ambient cover.
        var home = HomeDayCoverManifest(dayKey: "2027-01-15")
        let homeCover = HomeDayCoverEvolution.versionImageURL(dayKey: "2027-01-15", version: 1, directory: environment.homeCovers)
        try write(try png(rgb: (240, 180, 60)), to: homeCover)
        HomeDayCoverEvolution.recordVersion(
            version: 1, fileName: homeCover.lastPathComponent, aesthetic: .default, wordsToday: 400, hour: 8,
            reason: "milestone", captionLine: "A bright, busy morning", automatic: true, now: t0, in: &home)
        HomeDayCoverEvolution.saveManifest(home, directory: environment.homeCovers)

        var day = AmbientDayCoverManifest(dayKey: "2027-01-14")
        let ambientDayCover = AmbientDayCoverEvolution.versionImageURL(
            dayKey: "2027-01-14", version: 1, directory: environment.ambientCovers)
        try write(try png(rgb: (60, 70, 90)), to: ambientDayCover)
        day.versions = [CoverVersionEntry(
            version: 1, fileName: ambientDayCover.lastPathComponent, line: "Rain on the window", motifKey: "rain",
            dominantHue: 0.6, momentCount: 1, updatedAt: t0)]
        day.activeVersion = 1
        AmbientDayCoverEvolution.saveManifest(day, directory: environment.ambientCovers)

        // The Voice Vibe persona and the cover painted for it.
        VibePersonaGenerator.save(
            VibePersona(title: "Rapid-Fire Builder", tagline: "You ship in crisp bursts.", fingerprint: "v2|x", generatedAt: iso(t0)),
            to: environment.personaURL)
        let vibeCover = environment.vibeCovers.appendingPathComponent("vibe-self-v3-abc123.png")
        try write(try png(rgb: (120, 40, 160)), to: vibeCover)
        try write(
            try JSONSerialization.data(withJSONObject: [
                "archetypeTitle": "Rapid-Fire Builder", "chillScore": 78, "fileName": vibeCover.lastPathComponent,
                "line": "Sparks over a calm sea",
            ]),
            to: environment.vibeCovers.appendingPathComponent("vibe-self-v3-manifest.json"))
        return VibesFixture(
            environment: environment, standup: standup, ambient: ambient, standupCover: standupCover,
            homeCover: homeCover, ambientDayCover: ambientDayCover, vibeCover: vibeCover)
    }

    private func get(
        _ rig: Rig, _ path: String, token: String?, headers: [String: String] = [:]
    ) async throws -> PhoneSyncHTTPResponse {
        var request = try request("GET", path, token: token)
        for (name, value) in headers { request.headers[name] = value }
        return await rig.engine.respond(to: request, connection: connection)
    }

    private func vibes(_ rig: Rig, token: String) async throws -> PhoneSyncVibesManifest {
        let response = try await get(rig, "/v1/vibes", token: token)
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        return try JSONDecoder().decode(PhoneSyncVibesManifest.self, from: response.body)
    }

    private func isArtworkID(_ id: String?) -> Bool {
        guard let id else { return false }
        return id.count == 32 && id.allSatisfy { "0123456789abcdef".contains($0) }
    }

    func testVibesManifestHasDaysMeetingsMoodsSoundsPalettesAndArtwork() async throws {
        let rig = makeRig()
        let fixture = try makeVibesFixture(rig.vibes.environment)
        let token = try await pair(rig)

        let response = try await get(rig, "/v1/vibes", token: token)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.contentType, "application/json; charset=utf-8")
        XCTAssertEqual(response.cacheControl, "no-store")
        let json = try object(response)
        XCTAssertEqual(
            Set(json.keys),
            ["version", "generatedAt", "macName", "timeZone", "ambientLocked", "isPartial", "persona", "days", "meetings", "trends"])
        let manifest = try JSONDecoder().decode(PhoneSyncVibesManifest.self, from: response.body)
        XCTAssertEqual(manifest.version, 1)
        XCTAssertEqual(manifest.generatedAt, "2027-01-15T08:00:00Z")
        XCTAssertEqual(manifest.macName, "Raj’s MacBook Pro")
        XCTAssertEqual(manifest.timeZone, "Asia/Kolkata")
        XCTAssertFalse(manifest.ambientLocked)
        XCTAssertFalse(manifest.isPartial)

        // Days: newest first, and only the days something happened on.
        XCTAssertEqual(manifest.days.map(\.date), ["2027-01-15", "2027-01-14"])
        let today = manifest.days[0]
        XCTAssertEqual(today.title, "Friday, Jan 15")
        XCTAssertEqual(today.dictationCount, 4, "someone else's dictation is not counted")
        XCTAssertEqual(today.meetingCount, 1)
        XCTAssertEqual(today.ambientCount, 0)
        XCTAssertEqual(today.lockedCount, 0)
        XCTAssertEqual(today.turnCount, 5)
        XCTAssertEqual(today.wordCount, 49)
        XCTAssertEqual(today.speakingMinutes, 0.6, "16 s in the meeting and 18 s of dictation")
        XCTAssertEqual(today.listeningMinutes, 0.4)
        // Your own voice: two upbeat turns in the meeting, two upbeat dictations and a calm one.
        XCTAssertEqual(today.dominantMood, "happy")
        XCTAssertEqual(today.dominantMoodLabel, "Upbeat")
        XCTAssertEqual(today.chillScore, 73)
        XCTAssertEqual(today.moods.map(\.mood), ["happy", "neutral"])
        XCTAssertEqual(today.moods.map(\.count), [4, 1])
        XCTAssertEqual(today.moods.map(\.label), ["Upbeat", "Calm"])
        XCTAssertEqual(today.moods.map(\.fraction), [0.952, 0.048], "a calm dictation counts for a fifth")
        XCTAssertEqual(today.conversationMoods.map(\.mood), ["happy", "neutral", "angry"])
        XCTAssertEqual(today.conversationMoods.map(\.count), [2, 1, 1])
        XCTAssertEqual(
            today.topSounds,
            [
                PhoneSyncVibeSound(label: "Laughter", category: "reaction", count: 2),
                PhoneSyncVibeSound(label: "Applause", category: "reaction", count: 1),
            ])
        XCTAssertEqual(today.archetype?.title, "Upbeat Catalyst")
        XCTAssertFalse(try XCTUnwrap(today.archetype?.summary).isEmpty)
        XCTAssertEqual(today.caption, "A bright, busy morning")
        XCTAssertEqual(today.artworkSource, "home")
        XCTAssertTrue(isArtworkID(today.artworkId))
        XCTAssertTrue(isArtworkID(today.artworkEtag))
        XCTAssertNotNil(today.palette)

        let yesterday = manifest.days[1]
        XCTAssertEqual(yesterday.title, "Thursday, Jan 14")
        XCTAssertEqual(yesterday.ambientCount, 1)
        XCTAssertEqual(yesterday.meetingCount, 0)
        XCTAssertEqual(yesterday.dictationCount, 0)
        XCTAssertEqual(yesterday.dominantMood, "neutral")
        XCTAssertEqual(yesterday.chillScore, 100)
        XCTAssertEqual(yesterday.conversationMoods.map(\.mood), ["neutral", "sad"])
        XCTAssertEqual(yesterday.topSounds.map(\.label), ["Music"])
        XCTAssertNil(yesterday.archetype, "one mood tag is not a pattern")
        XCTAssertEqual(yesterday.caption, "Rain on the window")
        XCTAssertEqual(yesterday.artworkSource, "ambient")
        XCTAssertTrue(isArtworkID(yesterday.artworkId))

        // Meetings: newest first, the old one included.
        XCTAssertEqual(manifest.meetings.map(\.id), ["mtg-standup", "amb-walk", "mtg-old"])
        let standup = manifest.meetings[0]
        XCTAssertEqual(standup.title, "Sprint planning")
        XCTAssertEqual(standup.createdAt, "2027-01-15T07:00:00Z")
        XCTAssertEqual(standup.date, "2027-01-15")
        XCTAssertEqual(standup.durationSeconds, 50)
        XCTAssertFalse(standup.isAmbient)
        XCTAssertFalse(standup.isLocked)
        XCTAssertEqual(standup.dominantMood, "happy")
        XCTAssertEqual(standup.chillScore, 61)
        XCTAssertEqual(standup.moods.map(\.mood), ["happy", "neutral", "angry"])
        XCTAssertEqual(standup.moods.map(\.fraction), [0.5, 0.25, 0.25])
        XCTAssertEqual(
            standup.moodTimeline,
            [
                PhoneSyncVibeMoodSample(t: 0, mood: "happy"), PhoneSyncVibeMoodSample(t: 10, mood: "neutral"),
                PhoneSyncVibeMoodSample(t: 20, mood: "happy"), PhoneSyncVibeMoodSample(t: 30, mood: "angry"),
            ])
        XCTAssertEqual(standup.sounds.map(\.label), ["Laughter", "Applause"])
        XCTAssertEqual(standup.sounds.map(\.count), [2, 1])
        XCTAssertEqual(standup.speakerCount, 2)
        XCTAssertEqual(standup.turnCount, 5)
        XCTAssertEqual(standup.wordCount, 26)
        XCTAssertEqual(standup.speakingSeconds, 16)
        XCTAssertEqual(standup.listeningSeconds, 24)
        XCTAssertEqual(standup.summary, "We agreed to ship the sync endpoint this week.")
        XCTAssertEqual(standup.highlights, ["Pooja owns the artwork cache", "Ship by Friday"])
        XCTAssertEqual(standup.caption, "Four voices, one plan")
        XCTAssertEqual(standup.palette?.dominant.hex, "#3366CC")
        XCTAssertEqual(standup.palette?.secondary.hex, "#CC3366")
        XCTAssertEqual(standup.palette?.accent.hex, "#FFCC00")
        XCTAssertEqual(standup.palette?.dominant.r, 0.2)
        XCTAssertEqual(standup.palette?.dominant.b, 0.8)
        XCTAssertEqual(standup.artworkId, PhoneSyncArtwork.id(kind: "meeting", key: "mtg-standup"))
        XCTAssertTrue(isArtworkID(standup.artworkEtag))

        let walk = manifest.meetings[1]
        XCTAssertTrue(walk.isAmbient)
        XCTAssertFalse(walk.isLocked)
        XCTAssertEqual(walk.createdAt, "2027-01-13T22:00:00Z")
        XCTAssertEqual(walk.date, "2027-01-14", "half past three in the morning on the 14th, where this Mac is")
        XCTAssertEqual(walk.title, "Coffee with Pooja")
        XCTAssertEqual(walk.sounds.map(\.label), ["Music"])
        XCTAssertNil(walk.summary)
        XCTAssertEqual(walk.highlights, [])
        // No colours were saved beside this cover: they are read off the image, and nothing is
        // written back to the Mac's cover folders by an iPhone asking.
        let extracted = try XCTUnwrap(walk.palette?.dominant.hex)
        XCTAssertNotNil(extracted.range(of: "^#[0-9A-F]{6}$", options: .regularExpression), extracted)
        XCTAssertTrue(isArtworkID(walk.artworkId))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: CoverColorPalette.sidecarURL(for: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.ambient)).path))
        XCTAssertEqual(manifest.meetings[2].title, "Quarterly review")
        XCTAssertNil(manifest.meetings[2].artworkId, "no cover was ever painted for it")
        XCTAssertNil(manifest.meetings[2].palette)

        // Every artwork identifier names a different cover.
        let ids = [today.artworkId, yesterday.artworkId, standup.artworkId, walk.artworkId, manifest.persona?.artworkId]
        XCTAssertEqual(Set(ids.compactMap { $0 }).count, 5)

        // The persona this Mac last wrote, with its cover.
        let persona = try XCTUnwrap(manifest.persona)
        XCTAssertEqual(persona.title, "Rapid-Fire Builder")
        XCTAssertFalse(persona.summary.isEmpty)
        XCTAssertEqual(persona.caption, "Sparks over a calm sea")
        XCTAssertEqual(persona.artworkId, PhoneSyncArtwork.id(kind: "vibe", key: "self"))
        XCTAssertNotNil(persona.palette)

        // Trends: the week and the month, and a point for each of the last thirty days.
        let week = manifest.trends.last7Days
        XCTAssertEqual(week.days, 7)
        XCTAssertEqual(week.activeDays, 2)
        XCTAssertEqual(week.dictationCount, 4)
        XCTAssertEqual(week.meetingCount, 1)
        XCTAssertEqual(week.ambientCount, 1)
        XCTAssertEqual(week.turnCount, 7)
        XCTAssertEqual(week.dominantMood, "happy")
        XCTAssertEqual(week.chillScore, 78)
        XCTAssertNil(week.chillChange, "there is no week before to compare with")
        XCTAssertEqual(week.moods.map(\.mood), ["happy", "neutral"])
        XCTAssertEqual(week.moods.map(\.count), [4, 2])
        XCTAssertEqual(week.topSounds.map(\.label), ["Laughter", "Applause", "Music"])
        XCTAssertEqual(week.topSounds.map(\.count), [2, 1, 1])
        XCTAssertEqual(week.archetype?.title, "Upbeat Catalyst")
        XCTAssertEqual(manifest.trends.last30Days.days, 30)
        XCTAssertEqual(manifest.trends.last30Days.meetingCount, 1, "last month's meeting is outside the window")
        XCTAssertEqual(manifest.trends.daily.count, 30)
        XCTAssertEqual(manifest.trends.daily.first?.date, "2026-12-17")
        XCTAssertEqual(manifest.trends.daily.last?.date, "2027-01-15")
        XCTAssertEqual(manifest.trends.daily.last?.chillScore, 73)
        XCTAssertEqual(manifest.trends.daily.last?.sampleCount, 5)
        XCTAssertEqual(manifest.trends.daily.last?.dominantMood, "happy")
        XCTAssertNil(manifest.trends.daily.first?.chillScore)
        XCTAssertEqual(manifest.trends.daily.filter { $0.sampleCount > 0 }.count, 2)

        // The exact shape the iPhone decodes: required keys always, optional ones when known.
        let days = try XCTUnwrap(json["days"] as? [[String: Any]])
        XCTAssertEqual(
            Set(days[0].keys),
            [
                "date", "title", "caption", "dominantMood", "dominantMoodLabel", "chillScore", "moods",
                "conversationMoods", "topSounds", "speakingMinutes", "listeningMinutes", "turnCount", "dictationCount",
                "meetingCount", "ambientCount", "lockedCount", "wordCount", "archetype", "palette", "artworkId",
                "artworkEtag", "artworkSource",
            ])
        let meetings = try XCTUnwrap(json["meetings"] as? [[String: Any]])
        XCTAssertEqual(
            Set(meetings[0].keys),
            [
                "id", "title", "createdAt", "date", "durationSeconds", "isAmbient", "isLocked", "dominantMood",
                "dominantMoodLabel", "chillScore", "moods", "moodTimeline", "sounds", "speakerCount", "turnCount",
                "wordCount", "speakingSeconds", "listeningSeconds", "summary", "highlights", "caption", "palette",
                "artworkId", "artworkEtag",
            ])
        XCTAssertEqual(
            Set(meetings[2].keys),
            [
                "id", "title", "createdAt", "date", "durationSeconds", "isAmbient", "isLocked", "dominantMood",
                "dominantMoodLabel", "chillScore", "moods", "moodTimeline", "sounds", "speakerCount", "turnCount",
                "wordCount", "speakingSeconds", "listeningSeconds", "highlights",
            ])
        let palette = try XCTUnwrap(meetings[0]["palette"] as? [String: [String: Any]])
        XCTAssertEqual(Set(palette.keys), ["dominant", "secondary", "accent"])
        XCTAssertEqual(Set(try XCTUnwrap(palette["dominant"]).keys), ["hex", "r", "g", "b"])
        XCTAssertEqual(Set(try XCTUnwrap((meetings[0]["moods"] as? [[String: Any]])?.first).keys), ["mood", "label", "count", "fraction"])
        XCTAssertEqual(Set(try XCTUnwrap((meetings[0]["sounds"] as? [[String: Any]])?.first).keys), ["label", "category", "count"])
        XCTAssertEqual(Set(try XCTUnwrap((meetings[0]["moodTimeline"] as? [[String: Any]])?.first).keys), ["t", "mood"])
        XCTAssertEqual(
            Set(try XCTUnwrap(json["persona"] as? [String: Any]).keys),
            ["title", "summary", "generatedAt", "caption", "palette", "artworkId", "artworkEtag"])
        let trends = try XCTUnwrap(json["trends"] as? [String: Any])
        XCTAssertEqual(Set(trends.keys), ["last7Days", "last30Days", "daily"])
        XCTAssertEqual(
            Set(try XCTUnwrap(trends["last7Days"] as? [String: Any]).keys),
            [
                "days", "activeDays", "chillScore", "dominantMood", "dominantMoodLabel", "moods", "topSounds",
                "speakingMinutes", "listeningMinutes", "turnCount", "dictationCount", "meetingCount", "ambientCount",
                "wordCount", "archetype",
            ])
        XCTAssertEqual(
            Set(try XCTUnwrap((trends["daily"] as? [[String: Any]])?.last).keys),
            ["date", "chillScore", "dominantMood", "sampleCount", "speakingMinutes"])
        XCTAssertEqual(Set(try XCTUnwrap((trends["daily"] as? [[String: Any]])?.first).keys), ["date", "sampleCount", "speakingMinutes"])

        // Nothing that was said goes with it: Vibes are counts, moods and what the user pinned.
        let text = String(decoding: response.body, as: UTF8.self)
        for said in ["Let's ship the sync", "deadline worries", "old house", "phone sync build", "Someone else"] {
            XCTAssertFalse(text.contains(said), said)
        }
        XCTAssertFalse(text.contains(tmp.path), "and no path on this Mac")

        // With the covers switched off in Settings, or history off, they are left out.
        rig.vibes.environment.meetingArtwork = false
        rig.vibes.environment.ambientArtwork = false
        rig.vibes.environment.vibeArtwork = false
        rig.vibes.environment.includesDictations = false
        let bare = try await vibes(rig, token: token)
        XCTAssertNil(bare.meetings[0].artworkId)
        XCTAssertNil(bare.meetings[1].artworkId)
        XCTAssertNil(bare.days[1].artworkId)
        XCTAssertNil(bare.persona?.artworkId)
        XCTAssertEqual(bare.persona?.title, "Rapid-Fire Builder")
        XCTAssertEqual(bare.days[0].artworkSource, "home")
        XCTAssertEqual(bare.days[0].dictationCount, 0)
        XCTAssertEqual(bare.days[0].moods.map(\.count), [2])
        let hidden = try await get(rig, "/v1/artwork/\(try XCTUnwrap(standup.artworkId))", token: token)
        XCTAssertEqual(hidden.status, 404)
    }

    func testVibesNeverLeakWhatTheAmbientVaultLocks() async throws {
        let rig = makeRig()
        let fixture = try makeVibesFixture(rig.vibes.environment)
        let token = try await pair(rig)
        let before = try await vibes(rig, token: token)
        let momentCover = try XCTUnwrap(before.meetings[1].artworkId)
        let dayCover = try XCTUnwrap(before.days[1].artworkId)
        let momentArt = try await get(rig, "/v1/artwork/\(momentCover)", token: token)
        XCTAssertEqual(momentArt.status, 200)
        let dayArt = try await get(rig, "/v1/artwork/\(dayCover)", token: token)
        XCTAssertEqual(dayArt.status, 200)

        // The moment is sealed on disk. Whatever cover was painted from it stays beside it.
        var unlockAttempts = 0
        let backend = SoftwareVaultBackend(onAuthorize: { _, _ in unlockAttempts += 1 })
        _ = try AmbientVault.sealSession(in: fixture.ambient, backend: backend)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: fixture.ambient))
        try write(try png(rgb: (200, 120, 40)), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.ambient))

        let response = try await get(rig, "/v1/vibes", token: token)
        XCTAssertEqual(response.status, 200)
        let sealed = try JSONDecoder().decode(PhoneSyncVibesManifest.self, from: response.body)
        XCTAssertFalse(sealed.ambientLocked, "the vault setting is off; this one moment is sealed")
        let moment = try XCTUnwrap(sealed.meetings.first { $0.id == "amb-walk" })
        XCTAssertEqual(
            moment,
            PhoneSyncVibeMeeting(
                id: "amb-walk", title: "Locked moment", createdAt: "2027-01-13T22:00:00Z", date: "2027-01-14",
                durationSeconds: 20, isAmbient: true, isLocked: true, moods: [], moodTimeline: [], sounds: [],
                speakerCount: 0, turnCount: 0, wordCount: 0, speakingSeconds: 0, listeningSeconds: 0, highlights: []))
        let raw = try XCTUnwrap((try object(response)["meetings"] as? [[String: Any]])?.first { $0["id"] as? String == "amb-walk" })
        XCTAssertEqual(
            Set(raw.keys),
            [
                "id", "title", "createdAt", "date", "durationSeconds", "isAmbient", "isLocked", "moods", "moodTimeline",
                "sounds", "speakerCount", "turnCount", "wordCount", "speakingSeconds", "listeningSeconds", "highlights",
            ])

        // Its day says one moment is locked and nothing more, and the day's Ambient cover is gone.
        let day = try XCTUnwrap(sealed.days.first { $0.date == "2027-01-14" })
        XCTAssertEqual(day.lockedCount, 1)
        XCTAssertEqual(day.ambientCount, 0)
        XCTAssertEqual(day.turnCount, 0)
        XCTAssertEqual(day.wordCount, 0)
        XCTAssertEqual(day.moods, [])
        XCTAssertEqual(day.conversationMoods, [])
        XCTAssertEqual(day.topSounds, [])
        XCTAssertNil(day.dominantMood)
        XCTAssertNil(day.artworkId)
        XCTAssertNil(day.palette)
        XCTAssertNil(day.caption)
        XCTAssertEqual(sealed.trends.last7Days.ambientCount, 0)
        XCTAssertEqual(sealed.trends.last7Days.topSounds.map(\.label), ["Laughter", "Applause"])
        XCTAssertEqual(sealed.trends.last7Days.turnCount, 5)

        let text = String(decoding: response.body, as: UTF8.self)
        for secret in ["Coffee with Pooja", "old house", "miss it", "Music", "Rain on the window", "sad"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        // Everything else is as it was.
        XCTAssertEqual(sealed.meetings.first { $0.id == "mtg-standup" }, before.meetings[0])
        XCTAssertEqual(sealed.days[0], before.days[0])

        // The covers an iPhone knew about a minute ago are refused now, cached copy or not.
        for id in [momentCover, dayCover] {
            let refused = try await get(rig, "/v1/artwork/\(id)", token: token)
            XCTAssertEqual(refused.status, 404, id)
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "Not found"])
            let revalidated = try await get(
                rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": "\"\(before.meetings[1].artworkEtag ?? "")\""])
            XCTAssertEqual(revalidated.status, 404, "a locked cover is not confirmed as unchanged either")
        }
        XCTAssertEqual(unlockAttempts, 0, "and nothing ever asked for Touch ID")

        // The vault switched on in Settings: every Ambient moment is withheld, sealed yet or not.
        let plain = try writeVibeSession(
            id: "amb-plain", title: "Dinner plans", startedSecondsAgo: 1800, isAmbient: true,
            turns: [(false, "Let's try the new ramen place", "happy")], sounds: ["Clinking"], in: rig.vibes.environment.meetingsRoot)
        try write(try png(), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: plain))
        let open = try await vibes(rig, token: token)
        XCTAssertEqual(open.meetings.first { $0.id == "amb-plain" }?.title, "Dinner plans")
        let plainCover = try XCTUnwrap(open.meetings.first { $0.id == "amb-plain" }?.artworkId)

        rig.vibes.environment.ambientVaultLocked = true
        let lockedResponse = try await get(rig, "/v1/vibes", token: token)
        let locked = try JSONDecoder().decode(PhoneSyncVibesManifest.self, from: lockedResponse.body)
        XCTAssertTrue(locked.ambientLocked)
        let ambient = locked.meetings.filter(\.isAmbient)
        XCTAssertEqual(Set(ambient.map(\.id)), ["amb-walk", "amb-plain"])
        for item in ambient {
            XCTAssertTrue(item.isLocked)
            XCTAssertEqual(item.title, "Locked moment")
            XCTAssertNil(item.artworkId)
            XCTAssertNil(item.dominantMood)
            XCTAssertEqual(item.sounds, [])
            XCTAssertEqual(item.wordCount, 0)
        }
        XCTAssertEqual(locked.days[0].lockedCount, 1)
        XCTAssertEqual(locked.days[0].ambientCount, 0)
        XCTAssertEqual(locked.days[0].topSounds.map(\.label), ["Laughter", "Applause"])
        XCTAssertEqual(locked.days[0].artworkSource, "home", "the Home cover is drawn from dictation counts, not from Ambient")
        let lockedText = String(decoding: lockedResponse.body, as: UTF8.self)
        for secret in ["Dinner plans", "ramen", "Clinking", "Coffee with Pooja"] {
            XCTAssertFalse(lockedText.contains(secret), secret)
        }
        let refused = try await get(rig, "/v1/artwork/\(plainCover)", token: token)
        XCTAssertEqual(refused.status, 404)
        // Meetings are not Ambient: the vault does not touch them.
        XCTAssertEqual(locked.meetings.first { $0.id == "mtg-standup" }?.title, "Sprint planning")
        XCTAssertNotNil(locked.meetings.first { $0.id == "mtg-standup" }?.artworkId)
        XCTAssertEqual(unlockAttempts, 0)

        // A sealed moment whose envelope has gone missing is still sealed: its summary says so,
        // and the cover left beside it stays where it is.
        rig.vibes.environment.ambientVaultLocked = false
        try FileManager.default.removeItem(at: AmbientVault.envelopeURL(in: fixture.ambient))
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: fixture.ambient))
        let orphaned = try await vibes(rig, token: token)
        let orphan = try XCTUnwrap(orphaned.meetings.first { $0.id == "amb-walk" })
        XCTAssertTrue(orphan.isLocked)
        XCTAssertEqual(orphan.title, "Locked moment")
        XCTAssertNil(orphan.artworkId)
        XCTAssertEqual(orphaned.days.first { $0.date == "2027-01-14" }?.lockedCount, 1)
        XCTAssertNil(orphaned.days.first { $0.date == "2027-01-14" }?.artworkId)
        for id in [momentCover, dayCover] {
            let refused = try await get(rig, "/v1/artwork/\(id)", token: token)
            XCTAssertEqual(refused.status, 404, id)
        }
        XCTAssertEqual(orphaned.meetings.first { $0.id == "amb-plain" }?.title, "Dinner plans", "the vault is off again")

        // An engine the app has not told about the vault assumes it is locked.
        XCTAssertTrue(PhoneSyncVibesEnvironment().ambientVaultLocked)
    }

    func testPhoneSyncVibesListsMeetingsAndAmbientMomentsEachOnTheirOwnCount() async throws {
        let environment = vibesEnvironment("busy")
        let root = environment.meetingsRoot
        // A morning of Ambient Listening after a month of meetings: 40 newer moments, 35 meetings.
        for index in 0..<40 {
            let moment = try writeVibeSession(
                id: String(format: "amb-%02d", index), title: "Moment \(index)", startedSecondsAgo: 60 + Double(index) * 60,
                isAmbient: true, turns: [(false, "Something overheard", "happy")], in: root)
            if index == 0 || index == 35 {
                try write(try png(), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: moment))
            }
        }
        let meetingCap = PhoneSyncVibesLimits.meetings
        for index in 0..<(meetingCap + 5) {
            let meeting = try writeVibeSession(
                id: String(format: "mtg-%03d", index), title: "Meeting \(index)", startedSecondsAgo: 86400 + Double(index) * 3600,
                turns: [(true, "Let's begin", "neutral")], in: root)
            if index == meetingCap - 1 || index == meetingCap {
                try write(try png(), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: meeting))
            }
        }
        let store = PhoneSyncVibesStore()
        let manifest = await store.manifest(environment: environment, macName: "Mac", now: t0)
        XCTAssertEqual(manifest.meetings.filter(\.isAmbient).map(\.id), (0..<PhoneSyncVibesLimits.moments).map { String(format: "amb-%02d", $0) })
        XCTAssertEqual(manifest.meetings.filter { !$0.isAmbient }.map(\.id), (0..<meetingCap).map { String(format: "mtg-%03d", $0) })
        XCTAssertEqual(manifest.meetings.map(\.createdAt), manifest.meetings.map(\.createdAt).sorted(by: >), "one list, newest first")
        // A cover is served for what is listed and for nothing further back.
        let lastListed = String(format: "mtg-%03d", meetingCap - 1)
        let firstDropped = String(format: "mtg-%03d", meetingCap)
        for (id, status) in [(lastListed, 200), (firstDropped, 404), ("amb-00", 200), ("amb-35", 404)] {
            let response = await store.artwork(
                id: PhoneSyncArtwork.id(kind: "meeting", key: id), ifNoneMatch: nil, environment: environment, now: t0)
            XCTAssertEqual(response.status, status, id)
        }
        XCTAssertNotNil(manifest.meetings.first { $0.id == "amb-00" }?.artworkId)

        // With the vault on they are counted the same way, and none of them has a cover.
        var vault = environment
        vault.ambientVaultLocked = true
        let locked = await store.manifest(environment: vault, macName: "Mac", now: t0)
        XCTAssertEqual(locked.meetings.map(\.id), manifest.meetings.map(\.id))
        for item in locked.meetings where item.isLocked {
            XCTAssertNil(item.artworkId, item.id)
            XCTAssertNil(item.artworkEtag, item.id)
            XCTAssertNil(item.palette, item.id)
            XCTAssertNil(item.caption, item.id)
        }
        XCTAssertEqual(locked.meetings.filter(\.isLocked).count, PhoneSyncVibesLimits.moments)
        XCTAssertNotNil(locked.meetings.first { $0.id == lastListed }?.artworkId)
        let refused = await store.artwork(
            id: PhoneSyncArtwork.id(kind: "meeting", key: "amb-00"), ifNoneMatch: nil, environment: vault, now: t0)
        XCTAssertEqual(refused.status, 404)
    }

    func testVibesAndArtworkNeedAPairedIPhoneAndRefuseBrowsers() async throws {
        let rig = makeRig()
        _ = try makeVibesFixture(rig.vibes.environment)
        let token = try await pair(rig)
        let cover = PhoneSyncArtwork.id(kind: "meeting", key: "mtg-standup")
        let good = try await get(rig, "/v1/artwork/\(cover)", token: token)
        XCTAssertEqual(good.status, 200)

        for path in ["/v1/vibes", "/v1/artwork/\(cover)", "/v1/artwork/../../etc/passwd", "/v1/artwork/"] {
            // No token, a token nobody was given, and one that is not a token at all.
            for candidate in [nil, PhoneSyncCrypto.makeToken(), "abc"] {
                let response = try await get(rig, path, token: candidate)
                XCTAssertEqual(response.status, 401, path)
                XCTAssertEqual(response.headers["WWW-Authenticate"], "Bearer")
                XCTAssertEqual(try object(response) as? [String: String], ["error": "Unauthorized"])
                XCTAssertEqual(response.contentType, "application/json; charset=utf-8")
                XCTAssertEqual(response.cacheControl, "no-store")
            }
            // A page in a browser on this network sends `Origin`, and gets nothing even with a token.
            let browser = try await get(rig, path, token: token, headers: ["origin": "http://192.168.1.20:48391"])
            XCTAssertEqual(browser.status, 403, path)
            XCTAssertEqual(try object(browser) as? [String: String], ["error": "Forbidden"])
            XCTAssertNil(browser.headers["ETag"])
        }
        for (method, path) in [("POST", "/v1/vibes"), ("PUT", "/v1/vibes"), ("POST", "/v1/artwork/\(cover)"), ("DELETE", "/v1/artwork/\(cover)")] {
            var request = try request(method, path, token: token)
            request.body = Data()
            let response = await rig.engine.respond(to: request, connection: connection)
            XCTAssertEqual(response.status, 405, "\(method) \(path)")
            XCTAssertEqual(response.headers["Allow"], "GET")
        }

        // Unpairing the iPhone ends its access to both.
        XCTAssertTrue(rig.engine.devices.unpair(deviceId: "IPHONE-1"))
        let vibesAfter = try await get(rig, "/v1/vibes", token: token)
        XCTAssertEqual(vibesAfter.status, 401)
        let artAfter = try await get(rig, "/v1/artwork/\(cover)", token: token)
        XCTAssertEqual(artAfter.status, 401)
        XCTAssertFalse(String(decoding: artAfter.body, as: UTF8.self).contains("PNG"))
    }

    func testVibesReadsEachTranscriptOnceUntilItChanges() async throws {
        let environment = vibesEnvironment("cache")
        let fixture = try makeVibesFixture(environment)
        let store = PhoneSyncVibesStore()
        XCTAssertEqual(store.work, PhoneSyncVibesStore.Work(), "a store nobody has asked does nothing")

        let first = await store.manifest(environment: environment, macName: "Mac", now: t0)
        XCTAssertEqual(store.work.transcriptsParsed, 3)
        let second = await store.manifest(environment: environment, macName: "Mac", now: t0)
        XCTAssertEqual(second, first)
        XCTAssertEqual(store.work.transcriptsParsed, 3, "nothing on disk changed, so nothing was read again")

        // One transcript is rewritten: that one is read again, the others are not.
        try writeVibeSession(
            id: "mtg-standup", title: "Sprint planning", startedSecondsAgo: 3600,
            turns: [(true, "A much shorter meeting after all", "sad")], in: environment.meetingsRoot)
        let third = await store.manifest(environment: environment, macName: "Mac", now: t0)
        XCTAssertEqual(store.work.transcriptsParsed, 4)
        XCTAssertEqual(third.meetings[0].dominantMood, "sad")
        XCTAssertEqual(third.meetings[0].turnCount, 1)
        XCTAssertEqual(third.meetings[0].artworkId, first.meetings[0].artworkId, "the cover is still the cover")

        // A cover is prepared once, and covers are served without reading any transcript.
        let id = try XCTUnwrap(first.meetings[0].artworkId)
        for _ in 0..<3 {
            let response = await store.artwork(id: id, ifNoneMatch: nil, environment: environment, now: t0)
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.body, fixture.standupCover)
        }
        XCTAssertEqual(store.work, PhoneSyncVibesStore.Work(transcriptsParsed: 4, imagesPrepared: 1))
        let fresh = PhoneSyncVibesStore()
        let cold = await fresh.artwork(id: id, ifNoneMatch: nil, environment: environment, now: t0)
        XCTAssertEqual(cold.status, 200)
        XCTAssertEqual(fresh.work, PhoneSyncVibesStore.Work(transcriptsParsed: 0, imagesPrepared: 1))

        // A Mac with years of meetings answers within its budget, says the answer is partial,
        // and gets further every time it is asked.
        var hurried = environment
        hurried.readBudget = 0
        let slow = PhoneSyncVibesStore()
        let one = await slow.manifest(environment: hurried, macName: "Mac", now: t0)
        XCTAssertTrue(one.isPartial)
        XCTAssertEqual(slow.work.transcriptsParsed, 1)
        XCTAssertEqual(one.meetings.map(\.id), ["mtg-standup", "amb-walk", "mtg-old"], "every meeting is still listed")
        XCTAssertNotNil(one.meetings[0].dominantMood)
        XCTAssertNil(one.meetings[1].dominantMood)
        XCTAssertEqual(one.meetings[1].title, "Coffee with Pooja")
        let two = await slow.manifest(environment: hurried, macName: "Mac", now: t0)
        XCTAssertTrue(two.isPartial)
        let three = await slow.manifest(environment: hurried, macName: "Mac", now: t0)
        XCTAssertFalse(three.isPartial)
        XCTAssertEqual(three, third)
        XCTAssertEqual(slow.work.transcriptsParsed, 3)

        // An empty Mac has an empty manifest, not an error.
        let empty = await PhoneSyncVibesStore().manifest(environment: vibesEnvironment("empty"), macName: "Mac", now: t0)
        XCTAssertEqual(empty.days, [])
        XCTAssertEqual(empty.meetings, [])
        XCTAssertNil(empty.persona)
        XCTAssertEqual(empty.trends.daily.count, 30)
        XCTAssertEqual(empty.trends.last7Days.activeDays, 0)
        XCTAssertNil(empty.trends.last7Days.chillScore)
    }

    // MARK: - 14. Cover art

    func testArtworkServesTheCoverWithAnETagAndAnswersNotModified() async throws {
        let rig = makeRig()
        let fixture = try makeVibesFixture(rig.vibes.environment)
        let token = try await pair(rig)
        let manifest = try await vibes(rig, token: token)
        let id = try XCTUnwrap(manifest.meetings[0].artworkId)
        let etag = try XCTUnwrap(manifest.meetings[0].artworkEtag)

        let response = try await get(rig, "/v1/artwork/\(id)", token: token)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.body, fixture.standupCover, "a small PNG is sent as it is")
        XCTAssertEqual(response.contentType, "image/png")
        XCTAssertEqual(response.headers, ["ETag": "\"\(etag)\""])
        XCTAssertEqual(response.cacheControl, "private, max-age=3600")

        // The iPhone has it already: 304, the same validator, no body.
        for header in ["\"\(etag)\"", etag, "W/\"\(etag)\"", "\"0000\", \"\(etag)\"", "*"] {
            let cached = try await get(rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": header])
            XCTAssertEqual(cached.status, 304, header)
            XCTAssertEqual(cached.body, Data())
            XCTAssertEqual(cached.headers, ["ETag": "\"\(etag)\""])
            XCTAssertEqual(cached.cacheControl, "private, max-age=3600")
        }
        for header in ["\"0000\"", "", "\"\(etag)x\"", "\"\(manifest.days[0].artworkEtag ?? "")\""] {
            let stale = try await get(rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": header])
            XCTAssertEqual(stale.status, 200, header)
            XCTAssertEqual(stale.body, fixture.standupCover)
        }

        // Every cover in the manifest can be fetched, each under its own validator.
        var fetched: [String: Data] = [:]
        for (artworkId, artworkEtag, file) in [
            (manifest.days[0].artworkId, manifest.days[0].artworkEtag, fixture.homeCover),
            (manifest.days[1].artworkId, manifest.days[1].artworkEtag, fixture.ambientDayCover),
            (manifest.persona?.artworkId, manifest.persona?.artworkEtag, fixture.vibeCover),
        ] {
            let art = try await get(rig, "/v1/artwork/\(try XCTUnwrap(artworkId))", token: token)
            XCTAssertEqual(art.status, 200)
            XCTAssertEqual(art.body, try Data(contentsOf: file))
            XCTAssertEqual(art.headers["ETag"], "\"\(try XCTUnwrap(artworkEtag))\"")
            fetched[try XCTUnwrap(artworkEtag)] = art.body
        }
        XCTAssertEqual(fetched.count, 3)

        // A day of dictation and nothing else has a Home cover too, and it is served like the rest.
        try writeHistory(
            [HistoryEntry(
                at: PhoneSyncDictations.timestamp(t0.addingTimeInterval(-3 * 86400)), text: "A quiet day of notes",
                raw: nil, audioSeconds: 4, transcribeMs: 40, delivery: "pasted")],
            to: rig.vibes.environment.historyURL)
        var quiet = HomeDayCoverManifest(dayKey: "2027-01-12")
        let quietCover = HomeDayCoverEvolution.versionImageURL(
            dayKey: "2027-01-12", version: 2, directory: rig.vibes.environment.homeCovers)
        try write(try png(rgb: (90, 90, 120)), to: quietCover)
        HomeDayCoverEvolution.recordVersion(
            version: 2, fileName: quietCover.lastPathComponent, aesthetic: .default, wordsToday: 200, hour: 14,
            reason: "milestone", captionLine: "Notes in the afternoon", automatic: true, now: t0, in: &quiet)
        HomeDayCoverEvolution.saveManifest(quiet, directory: rig.vibes.environment.homeCovers)
        let withQuiet = try await vibes(rig, token: token)
        let quietDay = try XCTUnwrap(withQuiet.days.first { $0.date == "2027-01-12" })
        XCTAssertEqual(quietDay.dictationCount, 1)
        XCTAssertEqual(quietDay.meetingCount, 0)
        XCTAssertEqual(quietDay.moods, [])
        XCTAssertEqual(quietDay.caption, "Notes in the afternoon")
        let quietArt = try await get(rig, "/v1/artwork/\(try XCTUnwrap(quietDay.artworkId))", token: token)
        XCTAssertEqual(quietArt.status, 200)
        XCTAssertEqual(quietArt.body, try Data(contentsOf: quietCover))

        // The Mac repaints the cover: same identifier, new validator, new bytes.
        let repainted = try png(width: 80, height: 80, rgb: (10, 160, 90))
        try write(repainted, to: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.standup))
        let next = try await vibes(rig, token: token)
        XCTAssertEqual(next.meetings[0].artworkId, id)
        let nextEtag = try XCTUnwrap(next.meetings[0].artworkEtag)
        XCTAssertNotEqual(nextEtag, etag)
        let refreshed = try await get(rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": "\"\(etag)\""])
        XCTAssertEqual(refreshed.status, 200)
        XCTAssertEqual(refreshed.body, repainted)
        XCTAssertEqual(refreshed.headers["ETag"], "\"\(nextEtag)\"")
        let settled = try await get(rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": "\"\(nextEtag)\""])
        XCTAssertEqual(settled.status, 304)

        // The cover is deleted: the identifier stops working.
        try FileManager.default.removeItem(at: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.standup))
        let deleted = try await get(rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": "\"\(nextEtag)\""])
        XCTAssertEqual(deleted.status, 404)

        // Something in a cover's place that is not an image is not served as one.
        try write(Data("<html>not a picture</html>".utf8), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.standup))
        let junk = try await get(rig, "/v1/artwork/\(id)", token: token)
        XCTAssertEqual(junk.status, 404)
    }

    func testArtworkRefusesTraversalUnknownIDsAndSymlinks() async throws {
        let rig = makeRig()
        let fixture = try makeVibesFixture(rig.vibes.environment)
        let environment = rig.vibes.environment
        let token = try await pair(rig)
        let fm = FileManager.default
        // Something private, outside every folder Yap keeps covers in.
        let secret = tmp.appendingPathComponent("secret.png")
        try write(try png(rgb: (255, 0, 0)), to: secret)

        // Only 32 lowercase hex characters name a cover. Nothing else reaches the disk at all.
        let known = PhoneSyncArtwork.id(kind: "meeting", key: "mtg-standup")
        for path in [
            "/v1/artwork/", "/v1/artwork/..", "/v1/artwork/../sync", "/v1/artwork/../../etc/passwd",
            "/v1/artwork/..%2F..%2Fsecret.png", "/v1/artwork/%2e%2e%2fsecret.png", "/v1/artwork/secret.png",
            "/v1/artwork/cover-v2.png", "/v1/artwork/mtg-standup", "/v1/artwork/\(known)/", "/v1/artwork/\(known)/..",
            "/v1/artwork/\(known.uppercased())", "/v1/artwork/\(known)0", "/v1/artwork/\(known.dropLast())",
            "/v1/artwork//\(known)", "/v1/artwork/\(known).png", "/v1/artwork/\(secret.path)",
            "/v1/artwork/" + String(repeating: "g", count: 32),
        ] {
            let response = try await get(rig, path, token: token)
            XCTAssertEqual(response.status, 400, path)
            XCTAssertEqual(try object(response) as? [String: String], ["error": "Invalid artwork id"], path)
        }
        XCTAssertFalse(PhoneSyncArtwork.isWellFormed("../" + String(repeating: "a", count: 29)))
        XCTAssertTrue(PhoneSyncArtwork.isWellFormed(known))
        // Well formed, and no cover has that name.
        for id in [String(repeating: "0", count: 32), PhoneSyncArtwork.id(kind: "meeting", key: "mtg-old"), PhoneSyncArtwork.id(kind: "meeting", key: "../secret")] {
            let response = try await get(rig, "/v1/artwork/\(id)", token: token)
            XCTAssertEqual(response.status, 404, id)
            XCTAssertEqual(try object(response) as? [String: String], ["error": "Not found"])
        }
        let noSlash = try await get(rig, "/v1/artwork", token: token)
        XCTAssertEqual(noSlash.status, 404)

        // A cover that is a link to a file elsewhere is not a cover.
        let linked = try writeVibeSession(
            id: "mtg-link", title: "Linked", startedSecondsAgo: 120, turns: [(true, "Nothing to see here", nil)],
            in: environment.meetingsRoot)
        try fm.createSymbolicLink(at: LocalImageGenerator.meetingCoverURL(meetingDirectory: linked), withDestinationURL: secret)
        // A session folder that is a link is not a session.
        let outside = try writeVibeSession(
            id: "mtg-outside", title: "Outside", startedSecondsAgo: 60, turns: [(true, "Kept somewhere else", nil)],
            in: tmp.appendingPathComponent("elsewhere", isDirectory: true))
        try write(try png(), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: outside))
        try fm.createSymbolicLink(at: environment.meetingsRoot.appendingPathComponent("mtg-outside"), withDestinationURL: outside)
        // A manifest on disk that names a path, a link, or a file of the wrong kind names no cover.
        try fm.createSymbolicLink(
            at: environment.homeCovers.appendingPathComponent("home-2027-01-15-v3-v7.png"), withDestinationURL: secret)
        try write(try png(), to: environment.homeCovers.appendingPathComponent("notes.png"))
        for name in [
            "../../secret.png", secret.path, "home-2027-01-15-v3-v7.png", "notes.png", "home-/../../secret.png",
            "home-..png", ".home-hidden.png", "home-2027-01-15-v3-v1.png/../../../secret.png", "home-cover.jpg", "",
        ] {
            var manifest = HomeDayCoverManifest(dayKey: "2027-01-15")
            HomeDayCoverEvolution.recordVersion(
                version: 1, fileName: name, aesthetic: .default, wordsToday: 400, hour: 8, reason: "milestone",
                captionLine: "Never shown", automatic: true, now: t0, in: &manifest)
            HomeDayCoverEvolution.saveManifest(manifest, directory: environment.homeCovers)
            let listed = try await vibes(rig, token: token)
            XCTAssertNil(listed.days[0].artworkId, name)
            XCTAssertNil(listed.days[0].caption, name)
            let response = try await get(rig, "/v1/artwork/\(PhoneSyncArtwork.id(kind: "day", key: "2027-01-15"))", token: token)
            XCTAssertEqual(response.status, 404, name)
        }

        let listed = try await vibes(rig, token: token)
        XCTAssertEqual(listed.meetings.map(\.id), ["mtg-link", "mtg-standup", "amb-walk", "mtg-old"])
        XCTAssertNil(listed.meetings[0].artworkId)
        XCTAssertNil(listed.meetings[0].palette)
        for id in [PhoneSyncArtwork.id(kind: "meeting", key: "mtg-link"), PhoneSyncArtwork.id(kind: "meeting", key: "mtg-outside")] {
            let response = try await get(rig, "/v1/artwork/\(id)", token: token)
            XCTAssertEqual(response.status, 404)
        }

        // A real cover swapped for a link after the iPhone learned its name: refused from then on.
        let cover = LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.standup)
        let before = try await get(rig, "/v1/artwork/\(known)", token: token)
        XCTAssertEqual(before.status, 200)
        try fm.removeItem(at: cover)
        try fm.createSymbolicLink(at: cover, withDestinationURL: secret)
        let after = try await get(rig, "/v1/artwork/\(known)", token: token)
        XCTAssertEqual(after.status, 404)
        let cached = try await get(
            rig, "/v1/artwork/\(known)", token: token, headers: ["if-none-match": try XCTUnwrap(before.headers["ETag"])])
        XCTAssertEqual(cached.status, 404)

        // A whole cover folder that is a link to somewhere else holds no covers.
        let vibeCover = try XCTUnwrap(listed.persona?.artworkId)
        let moved = tmp.appendingPathComponent("moved-covers", isDirectory: true)
        try fm.moveItem(at: environment.vibeCovers, to: moved)
        try fm.createSymbolicLink(at: environment.vibeCovers, withDestinationURL: moved)
        let relisted = try await vibes(rig, token: token)
        XCTAssertNil(relisted.persona?.artworkId)
        let gone = try await get(rig, "/v1/artwork/\(vibeCover)", token: token)
        XCTAssertEqual(gone.status, 404)

        // The plain file helper agrees: a name is a name in that folder, or it is nothing.
        XCTAssertNotNil(PhoneSyncArtwork.file(named: "home-2027-01-15-v3-v1.png", in: environment.homeCovers, prefix: "home-"))
        XCTAssertNil(PhoneSyncArtwork.file(named: "home-2027-01-15-v3-v7.png", in: environment.homeCovers, prefix: "home-"))
        XCTAssertNil(PhoneSyncArtwork.file(named: "../covers/home-2027-01-15-v3-v1.png", in: environment.homeCovers, prefix: "home-"))
        XCTAssertNil(PhoneSyncArtwork.file(named: "home-2027-01-15-v3-v1.png", in: environment.homeCovers, prefix: "day-"))
        XCTAssertNil(PhoneSyncFileStamp.read(cover, limit: 1 << 20), "and a link is never read through")
    }

    func testALargeCoverIsSentAsASmallJPEG() async throws {
        let rig = makeRig()
        let fixture = try makeVibesFixture(rig.vibes.environment)
        let token = try await pair(rig)
        let id = PhoneSyncArtwork.id(kind: "meeting", key: "mtg-standup")

        // 1,200 pixels of noise: megabytes as a PNG, and more than a phone needs.
        let huge = try png(width: 1200, height: 900, noisy: true)
        XCTAssertGreaterThan(huge.count, 2 * 1024 * 1024)
        try write(huge, to: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.standup))
        let response = try await get(rig, "/v1/artwork/\(id)", token: token)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.contentType, "image/jpeg")
        XCTAssertLessThanOrEqual(response.body.count, 512 * 1024)
        XCTAssertEqual(Array(response.body.prefix(3)), [0xFF, 0xD8, 0xFF])
        let size = try pixelSize(response.body)
        XCTAssertLessThanOrEqual(max(size.width, size.height), 1024)
        XCTAssertEqual(Double(size.width) / Double(size.height), 1200.0 / 900.0, accuracy: 0.02, "the shape is kept")
        // Converted once: asking again sends the same bytes under the same validator.
        let again = try await get(rig, "/v1/artwork/\(id)", token: token)
        XCTAssertEqual(again.body, response.body)
        XCTAssertEqual(again.headers, response.headers)
        XCTAssertEqual(rig.engine.vibes.work.imagesPrepared, 1)
        let cached = try await get(
            rig, "/v1/artwork/\(id)", token: token, headers: ["if-none-match": try XCTUnwrap(response.headers["ETag"])])
        XCTAssertEqual(cached.status, 304)

        // The pieces: small images of either kind go as they are, anything else is refused.
        let small = try png()
        XCTAssertEqual(PhoneSyncArtwork.prepare(small)?.data, small)
        XCTAssertEqual(PhoneSyncArtwork.prepare(small)?.contentType, "image/png")
        let jpeg = try XCTUnwrap(PhoneSyncArtwork.prepare(huge))
        XCTAssertEqual(PhoneSyncArtwork.prepare(jpeg.data)?.data, jpeg.data, "a JPEG that is small enough is not encoded again")
        XCTAssertEqual(PhoneSyncArtwork.prepare(jpeg.data)?.contentType, "image/jpeg")
        XCTAssertNil(PhoneSyncArtwork.prepare(Data("GIF89a not really".utf8)))
        XCTAssertNil(PhoneSyncArtwork.prepare(Data()))
        // A large image that is all one colour is under the limit after one pass.
        let flat = try png(width: 2048, height: 1024)
        let prepared = try XCTUnwrap(PhoneSyncArtwork.prepare(flat))
        XCTAssertLessThanOrEqual(prepared.data.count, 512 * 1024)
    }

    func testBinaryResponsesSerializeCleanly() throws {
        // A cover: its own type, its exact length, its validator, cacheable by the iPhone only.
        var bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        bytes.append(Data([0x00, 0xFF, 0x0D, 0x0A, 0x0D, 0x0A, 0x80]))
        let image = PhoneSyncHTTPResponse.binary(
            bytes, contentType: "image/png", etag: "\"abc123\"", cacheControl: "private, max-age=3600")
        let wire = image.serialized()
        let split = try XCTUnwrap(wire.range(of: Data("\r\n\r\n".utf8)))
        let head = String(decoding: wire[..<split.lowerBound], as: UTF8.self)
        XCTAssertEqual(
            head.components(separatedBy: "\r\n"),
            [
                "HTTP/1.1 200 OK", "Content-Type: image/png", "Content-Length: 15",
                "Cache-Control: private, max-age=3600", "X-Content-Type-Options: nosniff", "ETag: \"abc123\"",
                "Connection: close",
            ])
        XCTAssertEqual(Data(wire[split.upperBound...]), bytes, "the body is the image, byte for byte")

        // 304: no body, and neither a type nor a length to describe one.
        let cached = PhoneSyncHTTPResponse.notModified(etag: "\"abc123\"", cacheControl: "private, max-age=3600")
        XCTAssertEqual(
            String(decoding: cached.serialized(), as: UTF8.self),
            "HTTP/1.1 304 Not Modified\r\nCache-Control: private, max-age=3600\r\nX-Content-Type-Options: nosniff\r\n"
                + "ETag: \"abc123\"\r\nConnection: close\r\n\r\n")

        // JSON replies are what they always were.
        let json = String(decoding: PhoneSyncHTTPResponse.json(200, YapSyncError(error: "x")).serialized(), as: UTF8.self)
        XCTAssertTrue(json.contains("Content-Type: application/json; charset=utf-8\r\n"))
        XCTAssertTrue(json.contains("Cache-Control: no-store\r\n"))
        XCTAssertTrue(json.contains("Content-Length: 13\r\n"))

        XCTAssertTrue(PhoneSyncArtwork.matches("\"a\"", etag: "a"))
        XCTAssertTrue(PhoneSyncArtwork.matches(" W/\"a\" , \"b\"", etag: "b"))
        XCTAssertFalse(PhoneSyncArtwork.matches(nil, etag: "a"))
        XCTAssertFalse(PhoneSyncArtwork.matches("\"ab\"", etag: "a"))
    }

    /// One request over a real socket, returning the bytes as they arrived.
    private func fetch(
        _ path: String, port: UInt16, token: String? = nil, headers: [String: String] = [:]
    ) async throws -> (status: Int, body: Data, headers: [String: String]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        var received: [String: String] = [:]
        for (key, value) in http.allHeaderFields { received["\(key)".lowercased()] = "\(value)" }
        return (http.statusCode, data, received)
    }

    func testLoopbackVibesAndArtworkRoundTrip() async throws {
        let rig = makeRig()
        let fixture = try makeVibesFixture(rig.vibes.environment)
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }

        let listed = try await fetch("/v1/vibes", port: port, token: token)
        XCTAssertEqual(listed.status, 200)
        XCTAssertEqual(listed.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(listed.headers["cache-control"], "no-store")
        let manifest = try JSONDecoder().decode(PhoneSyncVibesManifest.self, from: listed.body)
        XCTAssertEqual(manifest.days.map(\.date), ["2027-01-15", "2027-01-14"])
        XCTAssertEqual(manifest.meetings.count, 3)
        let id = try XCTUnwrap(manifest.meetings[0].artworkId)
        let etag = try XCTUnwrap(manifest.meetings[0].artworkEtag)

        // The cover arrives whole, with the headers a cache needs.
        let image = try await fetch("/v1/artwork/\(id)", port: port, token: token)
        XCTAssertEqual(image.status, 200)
        XCTAssertEqual(image.body, fixture.standupCover)
        XCTAssertEqual(image.headers["content-type"], "image/png")
        XCTAssertEqual(image.headers["content-length"], String(fixture.standupCover.count))
        XCTAssertEqual(image.headers["etag"], "\"\(etag)\"")
        XCTAssertEqual(image.headers["cache-control"], "private, max-age=3600")
        XCTAssertEqual(image.headers["x-content-type-options"], "nosniff")

        let cached = try await fetch("/v1/artwork/\(id)", port: port, token: token, headers: ["If-None-Match": "\"\(etag)\""])
        XCTAssertEqual(cached.status, 304)
        XCTAssertEqual(cached.body, Data())
        XCTAssertEqual(cached.headers["etag"], "\"\(etag)\"")
        // Exactly what goes on the wire for it: headers, a blank line, and nothing after.
        let wire = await raw(
            Data("GET /v1/artwork/\(id) HTTP/1.1\r\nHost: yap\r\nAuthorization: Bearer \(token)\r\nIf-None-Match: \"\(etag)\"\r\n\r\n".utf8),
            port: port)
        XCTAssertTrue(wire.hasPrefix("HTTP/1.1 304 Not Modified\r\n"), wire)
        XCTAssertTrue(wire.hasSuffix("Connection: close\r\n\r\n"), wire)
        XCTAssertFalse(wire.contains("Content-Length"), wire)

        // A megabyte-sized cover crosses the socket as a JPEG, whole.
        try write(try png(width: 1100, height: 1100, noisy: true), to: LocalImageGenerator.meetingCoverURL(meetingDirectory: fixture.standup))
        let large = try await fetch("/v1/artwork/\(id)", port: port, token: token, headers: ["If-None-Match": "\"\(etag)\""])
        XCTAssertEqual(large.status, 200)
        XCTAssertEqual(large.headers["content-type"], "image/jpeg")
        XCTAssertEqual(large.headers["content-length"], String(large.body.count))
        XCTAssertGreaterThan(large.body.count, 20 * 1024)
        XCTAssertLessThanOrEqual(large.body.count, 512 * 1024)
        XCTAssertLessThanOrEqual(try pixelSize(large.body).width, 1024)

        // Over the socket too: no token, a browser, a traversal and an unknown cover get nothing.
        let anonymous = try await fetch("/v1/artwork/\(id)", port: port)
        XCTAssertEqual(anonymous.status, 401)
        XCTAssertEqual(anonymous.headers["www-authenticate"], "Bearer")
        let anonymousVibes = try await fetch("/v1/vibes", port: port)
        XCTAssertEqual(anonymousVibes.status, 401)
        let browser = try await fetch("/v1/vibes", port: port, token: token, headers: ["Origin": "https://evil.example"])
        XCTAssertEqual(browser.status, 403)
        let browserArt = try await fetch("/v1/artwork/\(id)", port: port, token: token, headers: ["Origin": "https://evil.example"])
        XCTAssertEqual(browserArt.status, 403)
        let traversal = await raw(
            Data("GET /v1/artwork/../../etc/passwd HTTP/1.1\r\nHost: yap\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8), port: port)
        XCTAssertTrue(traversal.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), traversal)
        let unknown = try await fetch("/v1/artwork/\(String(repeating: "0", count: 32))", port: port, token: token)
        XCTAssertEqual(unknown.status, 404)
    }

    // MARK: - 14. Compute offload

    private let capabilityKeys: Set<String> = [
        "enabled", "macName", "macModel", "asrModel", "asrReady", "formatterReady", "repairReady", "llmModel",
        "llmRunning", "llmInstalled", "llmEnabled", "supportsAudioFormats", "busy", "supportsStreaming",
        "maxStreamDictationSeconds", "supportsRemoteSession", "supportsChat", "__KEEP_MAKIMA_REMOTE__",
    ]
    private let transcribeKeys: Set<String> = [
        "rawText", "formattedText", "macName", "asrModel", "llmModel", "polishApplied", "audioSeconds", "timingsMs",
    ]
    private let polishKeys: Set<String> = ["formattedText", "polished", "macName", "llmModel", "ms"]

    /// Raw little-endian Int16 samples, as an iPhone sends `pcm16k`.
    private func pcm(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func tone(_ hz: Double, seconds: Double, sampleRate: Int, amplitude: Double = 0.5) -> [Int16] {
        (0..<Int(seconds * Double(sampleRate))).map { index in
            Int16((sin(2 * .pi * hz * Double(index) / Double(sampleRate)) * amplitude * 32767).rounded())
        }
    }

    /// A 16-bit PCM WAV file, one array of samples per channel.
    private func wav(_ channels: [[Int16]], sampleRate: Int) -> Data {
        let frames = channels[0].count
        let size = frames * channels.count * 2
        var data = Data(capacity: 44 + size)
        func text(_ value: String) { data.append(contentsOf: Array(value.utf8)) }
        func u32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(36 + size); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(channels.count); u32(sampleRate)
        u32(sampleRate * channels.count * 2); u16(channels.count * 2); u16(16)
        text("data"); u32(size)
        for frame in 0..<frames {
            for channel in channels {
                withUnsafeBytes(of: channel[frame].littleEndian) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    /// Two seconds of a 440 Hz tone as AAC in an MPEG-4 file, the way an iPhone records it.
    private func m4a(seconds: Double = 2) throws -> Data {
        let url = tmp.appendingPathComponent("fixture-\(UUID().uuidString.prefix(6)).m4a")
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
            let frames = AVAudioFrameCount(seconds * 44_100)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for index in 0..<Int(frames) {
                samples[index] = Float(sin(2 * .pi * 440 * Double(index) / 44_100) * 0.5)
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    private func crossings(_ samples: [Float]) -> Int {
        zip(samples, samples.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
    }

    private func files(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    private func transcribeBody(_ audio: Data, format: String = "pcm16k", _ extra: [String: Any] = [:]) -> [String: Any] {
        var body: [String: Any] = ["format": format, "audioBase64": audio.base64EncodedString()]
        if format == "pcm16k" { body["sampleRate"] = 16_000 }
        body.merge(extra) { _, new in new }
        return body
    }

    private func transcribe(_ rig: Rig, token: String?, _ body: [String: Any]) async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.transcribe, token: token, json: body), connection: connection)
    }

    private func polish(_ rig: Rig, token: String?, _ body: [String: Any]) async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.polish, token: token, json: body), connection: connection)
    }

    /// `{"error": …, "code": …}`, as every refusal from a compute endpoint is shaped.
    private func refusal(_ response: PhoneSyncHTTPResponse) throws -> [String: String] {
        try XCTUnwrap(try object(response) as? [String: String])
    }

    /// One second of a tone at 16 kHz, as `pcm16k`.
    private var oneSecond: Data { pcm(tone(440, seconds: 1, sampleRate: 16_000)) }

    func testCapabilitiesNeedAPairedIPhoneAndDescribeThisMacsModels() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let path = PhoneSyncComputeRoute.capabilities
        XCTAssertEqual(path, "/v1/compute/capabilities")

        let anonymous = await rig.engine.respond(to: try request("GET", path), connection: connection)
        XCTAssertEqual(anonymous.status, 401)
        XCTAssertEqual(anonymous.headers["WWW-Authenticate"], "Bearer")
        XCTAssertEqual(try object(anonymous) as? [String: String], ["error": "Unauthorized"])
        let forged = await rig.engine.respond(
            to: try request("GET", path, token: PhoneSyncCrypto.makeToken()), connection: connection)
        XCTAssertEqual(forged.status, 401)
        XCTAssertFalse(String(decoding: forged.body, as: UTF8.self).contains("Parakeet"))

        var fromBrowser = try request("GET", path, token: token)
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        XCTAssertFalse(String(decoding: browser.body, as: UTF8.self).contains("Parakeet"))

        let wrongMethod = await rig.engine.respond(to: try request("POST", path, token: token), connection: connection)
        XCTAssertEqual(wrongMethod.status, 405)
        XCTAssertEqual(wrongMethod.headers["Allow"], "GET")

        let response = await rig.engine.respond(to: try request("GET", path, token: token), connection: connection)
        XCTAssertEqual(response.status, 200)
        let json = try object(response)
        XCTAssertEqual(Set(json.keys), capabilityKeys)
        XCTAssertEqual(json["enabled"] as? Bool, true)
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(json["macModel"] as? String, "Apple M4 Max")
        XCTAssertEqual(json["asrModel"] as? String, "Parakeet v3")
        XCTAssertEqual(json["asrReady"] as? Bool, true)
        XCTAssertEqual(json["formatterReady"] as? Bool, true)
        XCTAssertEqual(json["repairReady"] as? Bool, true)
        XCTAssertEqual(json["llmModel"] as? String, "Gemma 4 E2B (MLX)")
        XCTAssertEqual(json["llmRunning"] as? Bool, true)
        XCTAssertEqual(json["llmInstalled"] as? Bool, true)
        XCTAssertEqual(json["llmEnabled"] as? Bool, true)
        XCTAssertEqual(json["supportsAudioFormats"] as? [String], ["m4a", "wav", "pcm16k"])

        // Switched off, it still answers, so the iPhone can say why this Mac is not used.
        rig.app.config.phoneSyncComputeEnabled = false
        let off = await rig.engine.respond(to: try request("GET", path, token: token), connection: connection)
        XCTAssertEqual(off.status, 200)
        XCTAssertEqual(try object(off)["enabled"] as? Bool, false)
        XCTAssertEqual(try object(off)["asrModel"] as? String, "Parakeet v3")

        // A Mac with no local LLM and a speech model still loading says exactly that.
        rig.app.config.phoneSyncComputeEnabled = true
        rig.compute.with { state in
            state.status = PhoneSyncComputeStatus(macModel: "Apple M2", asrModel: "Fluid Speech Pro")
        }
        let bare = try object(
            await rig.engine.respond(to: try request("GET", path, token: token), connection: connection))
        XCTAssertEqual(Set(bare.keys), capabilityKeys, "llmModel is null, never missing")
        XCTAssertTrue(bare["llmModel"] is NSNull)
        XCTAssertEqual(bare["asrReady"] as? Bool, false)
        XCTAssertEqual(bare["llmRunning"] as? Bool, false)
        XCTAssertEqual(bare["llmInstalled"] as? Bool, false)
        XCTAssertEqual(bare["formatterReady"] as? Bool, false)
        XCTAssertEqual(bare["macModel"] as? String, "Apple M2")

        XCTAssertFalse(PhoneSyncComputeStatus.thisMacModel.isEmpty)
        XCTAssertFalse(PhoneSyncComputeStatus.thisMacModel.contains("\n"))
    }

    func testPingAndSyncStayCompatibleAndCarryComputeState() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        // Ping says one thing about compute, and nothing about which models this Mac has.
        let ping = try object(await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection))
        XCTAssertEqual(Set(ping.keys), ["app", "version", "macName", "pairingActive", "computeAvailable"])
        XCTAssertEqual(ping["computeAvailable"] as? Bool, true)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ping), as: UTF8.self)
        XCTAssertFalse(text.contains("Parakeet"))
        XCTAssertFalse(text.contains("Gemma"))
        XCTAssertFalse(text.contains("M4"))

        rig.compute.with { $0.ready = false }
        let loading = try object(await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection))
        XCTAssertEqual(loading["computeAvailable"] as? Bool, false, "the speech model is not loaded yet")
        rig.compute.with { $0.ready = true }
        rig.app.config.phoneSyncComputeEnabled = false
        let off = try object(await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection))
        XCTAssertEqual(off["computeAvailable"] as? Bool, false)

        // Sync carries the same object as the capabilities endpoint, off or on.
        let disabled = try await sync(rig, token: token, [:])
        XCTAssertEqual(disabled.compute?.enabled, false)
        XCTAssertEqual(disabled.compute?.available, false)
        rig.app.config.phoneSyncComputeEnabled = true
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: ["deviceId": "IPHONE-1", "since": 0]),
            connection: connection)
        let synced = try object(response)
        let compute = try XCTUnwrap(synced["compute"] as? [String: Any])
        XCTAssertEqual(Set(compute.keys), capabilityKeys)
        let capabilities = try object(await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection))
        XCTAssertEqual(compute as NSDictionary, capabilities as NSDictionary)
        XCTAssertEqual(try JSONDecoder().decode(YapSyncResponse.self, from: response.body).compute?.available, true)

        // What an older Mac sends still decodes: neither key is required.
        let oldPing = try JSONDecoder().decode(
            YapSyncPing.self,
            from: Data(#"{"app":"yap","version":"1","macName":"Old Mac","pairingActive":false}"#.utf8))
        XCTAssertNil(oldPing.computeAvailable)
        let oldSync = try JSONDecoder().decode(
            YapSyncResponse.self,
            from: Data(#"{"dictations":[],"vocabulary":[],"snippets":[],"ambientTurns":[],"serverTime":1,"macName":"Old Mac"}"#.utf8))
        XCTAssertNil(oldSync.compute)

        // And an iPhone that has never heard of compute syncs exactly as before.
        let plain = try await sync(rig, token: token, ["vocabulary": [[
            "id": "V-1", "spoken": "Kubernetes", "replacement": "", "updatedAt": t0.timeIntervalSince1970, "deleted": false,
        ]]])
        XCTAssertEqual(plain.vocabulary.map(\.spoken), ["Kubernetes"])
        XCTAssertEqual(rig.app.config.vocabulary, ["Kubernetes"])
        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty && $0.polishJobs.isEmpty })
    }

    func testAudioDecoderTurnsPCMAndWAVAndAACInto16kMonoAndLeavesNoFile() throws {
        let directory = tmp.appendingPathComponent("decode", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let nowhere = tmp.appendingPathComponent("no-such-directory", isDirectory: true)

        // pcm16k: straight to samples, without touching the disk at all.
        var ints: [Int16] = [0, 16_384, -16_384, 32_767, -32_768]
        ints += [Int16](repeating: 0, count: 800 - ints.count)
        let floats = try PhoneSyncAudioDecoder.decode(pcm(ints), format: .pcm16k, temporaryDirectory: nowhere)
        XCTAssertEqual(floats.count, 800, "0.05 seconds is the shortest take")
        XCTAssertEqual(Array(floats.prefix(5)), [0, 0.5, -0.5, Float(32_767) / 32_768, -1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: nowhere.path))
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.decode(pcm(ints) + Data([1]), format: .pcm16k)) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .invalid, "half a sample")
        }
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.decode(pcm(Array(ints.dropLast())), format: .pcm16k)) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooShort)
        }
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.decode(Data(), format: .pcm16k)) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooShort)
        }
        let tenMinutes = Int(PhoneSyncAudioDecoder.maxSeconds * 16_000)
        XCTAssertEqual(
            try PhoneSyncAudioDecoder.decode(Data(count: tenMinutes * 2), format: .pcm16k).count, tenMinutes,
            "exactly ten minutes is taken")
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.decode(Data(count: (tenMinutes + 1) * 2), format: .pcm16k)) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooLong)
        }

        // A 16 kHz mono WAV comes back sample for sample.
        let speech = tone(440, seconds: 1, sampleRate: 16_000)
        let same = try PhoneSyncAudioDecoder.decode(wav([speech], sampleRate: 16_000), format: .wav, temporaryDirectory: directory)
        XCTAssertEqual(same.count, 16_000)
        for (decoded, sent) in zip(same, speech) { XCTAssertEqual(decoded, Float(sent) / 32_768, accuracy: 0.0005) }
        XCTAssertEqual(files(in: directory), [], "the file is gone once the audio is read")

        // 44.1 kHz stereo, a tone on the left and silence on the right: resampled, and the two
        // sides averaged, so the tone comes back at half its size rather than whole or missing.
        let left = tone(440, seconds: 2, sampleRate: 44_100)
        let stereo = wav([left, [Int16](repeating: 0, count: left.count)], sampleRate: 44_100)
        let mixed = try PhoneSyncAudioDecoder.decode(stereo, format: .wav, temporaryDirectory: directory)
        XCTAssertEqual(Double(mixed.count), 32_000, accuracy: 80)
        XCTAssertEqual(Double(mixed[4_000..<28_000].map(abs).max() ?? 0), 0.25, accuracy: 0.02)
        XCTAssertEqual(Double(crossings(Array(mixed[4_000..<28_000]))), 2 * 440 * 1.5, accuracy: 6, "still 440 Hz")
        XCTAssertEqual(files(in: directory), [])

        // 48 kHz mono, the rate an iPhone's microphone records at.
        let fortyEight = try PhoneSyncAudioDecoder.decode(
            wav([tone(440, seconds: 1.5, sampleRate: 48_000)], sampleRate: 48_000), format: .wav,
            temporaryDirectory: directory)
        XCTAssertEqual(Double(fortyEight.count), 24_000, accuracy: 80)
        XCTAssertEqual(Double(fortyEight[4_000..<20_000].map(abs).max() ?? 0), 0.5, accuracy: 0.03)

        // AAC in an MPEG-4 file.
        let aac = try PhoneSyncAudioDecoder.decode(try m4a(seconds: 2), format: .m4a, temporaryDirectory: directory)
        XCTAssertEqual(Double(aac.count) / 16_000, 2, accuracy: 0.2)
        XCTAssertEqual(Double(aac[8_000..<24_000].map(abs).max() ?? 0), 0.5, accuracy: 0.06)
        XCTAssertEqual(Double(crossings(Array(aac[8_000..<24_000]))), 880, accuracy: 8)
        XCTAssertEqual(files(in: directory), [])

        // While the file exists only this user can read it, and it is in the directory asked for.
        var seen: [URL] = []
        var mode = 0
        _ = try PhoneSyncAudioDecoder.file(
            wav([speech], sampleRate: 16_000), pathExtension: "wav", directory: directory,
            written: { url in
                seen.append(url)
                mode = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?
                    .intValue ?? -1
            })
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
        XCTAssertEqual(seen.first?.pathExtension, "wav")
        XCTAssertEqual(mode, 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(seen.first).path))

        // Whatever goes wrong, nothing is left behind either.
        for (name, data, failure) in [
            ("noise", Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) }), PhoneSyncAudioDecoder.Failure.invalid),
            ("a header and nothing else", wav([[]], sampleRate: 16_000), .tooShort),
            ("30 ms", wav([tone(440, seconds: 0.03, sampleRate: 44_100)], sampleRate: 44_100), .tooShort),
            ("ten minutes and a second", wav([[Int16](repeating: 0, count: 601 * 8_000)], sampleRate: 8_000), .tooLong),
        ] {
            XCTAssertThrowsError(
                try PhoneSyncAudioDecoder.decode(data, format: .wav, temporaryDirectory: directory), name
            ) { XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, failure, name) }
            XCTAssertEqual(files(in: directory), [], name)
        }
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.decode(Data([1, 2, 3]), format: .m4a, temporaryDirectory: directory)) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .invalid)
        }
        XCTAssertThrowsError(
            try PhoneSyncAudioDecoder.decode(wav([speech], sampleRate: 16_000), format: .wav, temporaryDirectory: nowhere)
        ) { XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .storage, "nowhere to put the file is this Mac's fault") }
        XCTAssertEqual(files(in: directory), [])
    }

    func testTranscribeRunsPCMAndWAVThroughThisMacsPipeline() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncComputeRoute.transcribe, "/v1/compute/transcribe")

        // pcm16k with nothing optional: every switch on, standard style.
        let ints = tone(440, seconds: 1, sampleRate: 16_000)
        let plain = try await transcribe(rig, token: token, transcribeBody(pcm(ints)))
        XCTAssertEqual(plain.status, 200, String(decoding: plain.body, as: UTF8.self))
        let json = try object(plain)
        XCTAssertEqual(Set(json.keys), transcribeKeys)
        XCTAssertEqual(json["rawText"] as? String, "um ship it on thursday")
        XCTAssertEqual(json["formattedText"] as? String, "Ship it on Thursday.")
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(json["asrModel"] as? String, "Parakeet v3")
        XCTAssertEqual(json["llmModel"] as? String, "Gemma 4 E2B (MLX)")
        XCTAssertEqual(json["polishApplied"] as? Bool, true)
        XCTAssertEqual(json["audioSeconds"] as? Double, 1)
        let timings = try XCTUnwrap(json["timingsMs"] as? [String: Int])
        XCTAssertEqual(Set(timings.keys), ["decode", "asr", "neural", "polish", "total"])
        XCTAssertEqual(timings["asr"], 185)
        XCTAssertEqual(timings["neural"], 19)
        XCTAssertEqual(timings["polish"], 190)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(timings["total"]), try XCTUnwrap(timings["decode"]))

        let first = try XCTUnwrap(rig.compute.with { $0.transcribeJobs.first })
        XCTAssertEqual(first.samples.count, 16_000)
        XCTAssertEqual(first.samples, ints.map { Float($0) / 32_768 }, "the samples the iPhone sent, exactly")
        XCTAssertEqual(first.options, PhoneSyncComputeOptions())
        XCTAssertTrue(first.options.wantsPolish)

        // WAV with every option set, and a request id to get back.
        let body = transcribeBody(wav([tone(440, seconds: 2, sampleRate: 44_100)], sampleRate: 44_100), format: "wav", [
            "requestId": "REQ-7", "style": "Chat", "removeFillers": false, "cleanRestarts": false,
            "smartPunctuation": false, "autoCapitalization": false, "enablePolish": false,
        ])
        let fromWAV = try await transcribe(rig, token: token, body)
        XCTAssertEqual(fromWAV.status, 200, String(decoding: fromWAV.body, as: UTF8.self))
        let wavJSON = try object(fromWAV)
        XCTAssertEqual(Set(wavJSON.keys), transcribeKeys.union(["requestId"]))
        XCTAssertEqual(wavJSON["requestId"] as? String, "REQ-7")
        XCTAssertEqual(try XCTUnwrap(wavJSON["audioSeconds"] as? Double), 2, accuracy: 0.02)
        let second = try XCTUnwrap(rig.compute.with { $0.transcribeJobs.last })
        XCTAssertEqual(Double(second.samples.count), 32_000, accuracy: 80, "resampled to 16 kHz before the model sees it")
        XCTAssertEqual(second.options.style, .chat)
        XCTAssertEqual(
            second.options.formatting,
            Formatter.Options(
                removeFillers: false, cleanRestarts: false, spokenPunctuation: false, capitalizeSentences: false))
        XCTAssertFalse(second.options.enablePolish)
        XCTAssertFalse(second.options.wantsPolish)
        XCTAssertEqual(files(in: rig.computeTmp), [], "the WAV was only ever a file for the moment it took to open")

        // AAC, the way the iPhone records, and a style this Mac has never heard of.
        let fromAAC = try await transcribe(
            rig, token: token, transcribeBody(try m4a(seconds: 1.5), format: "M4A", ["style": "sonnet"]))
        XCTAssertEqual(fromAAC.status, 200, String(decoding: fromAAC.body, as: UTF8.self))
        XCTAssertEqual(try XCTUnwrap(try object(fromAAC)["audioSeconds"] as? Double), 1.5, accuracy: 0.2)
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.last?.options.style }, .standard)
        XCTAssertEqual(files(in: rig.computeTmp), [])

        // A Mac with no LLM answers with `"llmModel": null`, and says polish did not run.
        rig.compute.with { state in
            state.output.llmModel = nil
            state.output.polishApplied = false
            state.output.polishMs = 0
        }
        let bare = try object(try await transcribe(rig, token: token, transcribeBody(oneSecond)))
        XCTAssertEqual(Set(bare.keys), transcribeKeys)
        XCTAssertTrue(bare["llmModel"] is NSNull)
        XCTAssertEqual(bare["polishApplied"] as? Bool, false)
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.count }, 4)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: rig.historyURL.path),
            "a dictation made on an iPhone is the iPhone's to keep: nothing is added to this Mac's history")

        // Only asking for all three of fillers, punctuation and capitals lets the LLM run.
        var options = PhoneSyncComputeOptions()
        XCTAssertTrue(options.wantsPolish)
        options.formatting.capitalizeSentences = false
        XCTAssertFalse(options.wantsPolish)
        options.formatting = Formatter.Options(cleanRestarts: false)
        XCTAssertTrue(options.wantsPolish, "restarts are not the LLM's to undo")
        options.enablePolish = false
        XCTAssertFalse(options.wantsPolish)
    }

    func testTranscribeTurnsAwayEveryoneAndEverythingItShould() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let good = transcribeBody(oneSecond)

        let anonymous = try await transcribe(rig, token: nil, good)
        XCTAssertEqual(anonymous.status, 401)
        XCTAssertEqual(anonymous.headers["WWW-Authenticate"], "Bearer")
        for bad in [PhoneSyncCrypto.makeToken(), String(token.dropLast()), token.uppercased(), ""] {
            let response = try await transcribe(rig, token: bad, good)
            XCTAssertEqual(response.status, 401, bad)
        }
        var fromBrowser = try request("POST", PhoneSyncComputeRoute.transcribe, token: token, json: good)
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        let wrongMethod = await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.transcribe, token: token), connection: connection)
        XCTAssertEqual(wrongMethod.status, 405)
        XCTAssertEqual(wrongMethod.headers["Allow"], "POST")

        // Switched off in Settings.
        rig.app.config.phoneSyncComputeEnabled = false
        let disabled = try await transcribe(rig, token: token, good)
        XCTAssertEqual(disabled.status, 403)
        XCTAssertEqual(
            try refusal(disabled), ["error": "Compute offload is disabled on this Mac", "code": "disabled"])
        rig.app.config.phoneSyncComputeEnabled = true

        // Requests that are not well formed.
        var notJSON = try request("POST", PhoneSyncComputeRoute.transcribe, token: token)
        notJSON.body = Data("audio=abc".utf8)
        let garbled = await rig.engine.respond(to: notJSON, connection: connection)
        XCTAssertEqual(garbled.status, 400)
        XCTAssertEqual(try refusal(garbled)["code"], "invalid_request")
        let malformed: [(String, [String: Any], String)] = [
            ("no audio", ["format": "pcm16k", "sampleRate": 16_000], "invalid_request"),
            ("no format", ["audioBase64": oneSecond.base64EncodedString()], "invalid_request"),
            ("a format this Mac cannot read", transcribeBody(oneSecond, format: "opus"), "unsupported_format"),
            ("pcm16k without its rate", ["format": "pcm16k", "audioBase64": oneSecond.base64EncodedString()], "invalid_request"),
            ("pcm16k at another rate", transcribeBody(oneSecond, ["sampleRate": 44_100]), "invalid_request"),
            ("empty audio", transcribeBody(Data()), "invalid_audio"),
            ("not base64", ["format": "wav", "audioBase64": "!!!!"], "invalid_audio"),
            ("half a sample", transcribeBody(oneSecond + Data([7])), "invalid_audio"),
            ("a WAV that is not one", transcribeBody(Data(repeating: 0x5A, count: 4_096), format: "wav"), "invalid_audio"),
            ("an m4a that is not one", transcribeBody(Data(repeating: 0x5A, count: 4_096), format: "m4a"), "invalid_audio"),
            ("40 ms", transcribeBody(pcm([Int16](repeating: 0, count: 640))), "audio_too_short"),
            (
                "ten minutes and a second",
                transcribeBody(wav([[Int16](repeating: 0, count: 601 * 8_000)], sampleRate: 8_000), format: "wav"),
                "audio_too_long"
            ),
        ]
        for (name, body, code) in malformed {
            let response = try await transcribe(rig, token: token, body)
            XCTAssertEqual(response.status, 400, name)
            XCTAssertEqual(try refusal(response)["code"], code, name)
            XCTAssertEqual(Set(try refusal(response).keys), ["error", "code"], name)
        }
        XCTAssertEqual(files(in: rig.computeTmp), [], "a file that could not be read is not kept either")

        // More than 16 MB is refused whole, whoever sent it.
        var huge = try request("POST", PhoneSyncComputeRoute.transcribe, token: token)
        huge.body = Data(count: PhoneSyncProtocol.maxComputeBodyBytes + 1)
        let tooBig = await rig.engine.respond(to: huge, connection: connection)
        XCTAssertEqual(tooBig.status, 413)
        XCTAssertEqual(try refusal(tooBig), ["error": "Request body is larger than 16 MB", "code": "too_large"])

        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty }, "none of that reached the speech model")

        // The speech model is still loading.
        rig.compute.with { $0.ready = false }
        let loading = try await transcribe(rig, token: token, good)
        XCTAssertEqual(loading.status, 503)
        XCTAssertEqual(try refusal(loading)["code"], "unavailable")
        rig.compute.with { $0.ready = true }
        rig.compute.with { $0.error = PhoneSyncComputeFailure.unavailable }
        let gone = try await transcribe(rig, token: token, good)
        XCTAssertEqual(gone.status, 503)
        XCTAssertEqual(try refusal(gone)["code"], "unavailable")

        // Something broke inside: the reply says so and nothing more.
        struct Secret: LocalizedError {
            var errorDescription: String? { "the quarterly numbers are down eleven percent" }
        }
        rig.compute.with { $0.error = Secret() }
        let broken = try await transcribe(rig, token: token, good)
        XCTAssertEqual(broken.status, 500)
        XCTAssertEqual(try refusal(broken), ["error": "Transcription failed on this Mac", "code": "failed"])
        XCTAssertTrue(rig.engine.computeJobs.isIdle, "a failed job gives its slot back")
    }

    func testTranscribeNeverGetsInTheWayOfADictationOnThisMac() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let good = transcribeBody(oneSecond)
        let busy = ["error": "Mac is busy dictating", "code": "busy"]

        // This Mac is dictating: the iPhone hears so within the half second it is given.
        rig.compute.with { $0.dictating = true }
        let started = Date()
        let declined = try await transcribe(rig, token: token, good)
        XCTAssertEqual(declined.status, 503)
        XCTAssertEqual(try refusal(declined), busy)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty }, "the recognizer was never asked")
        XCTAssertEqual(PhoneSyncProtocol.computeBusyWait, 0.5)

        // A dictation that ends within the wait lets the request through, without the request
        // using up the wait once it has.
        let patient = makeRig(name: "patient", computeBusyWait: 20)
        let patientToken = try await pair(patient)
        patient.compute.with { $0.dictatingChecks = 2 }
        let waitedFrom = Date()
        let waited = try await transcribe(patient, token: patientToken, good)
        XCTAssertEqual(waited.status, 200)
        XCTAssertEqual(patient.compute.with { $0.transcribeJobs.count }, 1)
        XCTAssertLessThan(Date().timeIntervalSince(waitedFrom), 5)
        rig.compute.with { $0.dictating = false }

        // A dictation that starts as the job is handed over, or while the recognizer has it.
        rig.compute.with { $0.error = PhoneSyncComputeFailure.busy }
        let raced = try await transcribe(rig, token: token, good)
        XCTAssertEqual(raced.status, 503)
        XCTAssertEqual(try refusal(raced), busy)
        rig.compute.with { $0.error = CancellationError() }
        let cancelled = try await transcribe(rig, token: token, good)
        XCTAssertEqual(cancelled.status, 503)
        XCTAssertEqual(try refusal(cancelled), busy)
        rig.compute.with { $0.error = nil }

        // A dictation that starts in the middle of an iPhone's job stops that job at once.
        rig.compute.with { $0.delay = 8 }
        let before = rig.compute.with { $0.transcribeJobs.count }
        XCTAssertEqual(before, 2, "the two that raced a dictation got as far as the recognizer")
        let inFlight = Task { try await self.transcribe(rig, token: token, good) }
        for _ in 0..<400 where rig.compute.with({ $0.transcribeJobs.count }) == before {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(rig.engine.computeJobs.isIdle)
        let interruptedAt = Date()
        rig.engine.interactiveDictationBegan()
        let interrupted = try await inFlight.value
        XCTAssertEqual(interrupted.status, 503)
        XCTAssertEqual(try refusal(interrupted), busy)
        XCTAssertLessThan(Date().timeIntervalSince(interruptedAt), 3, "not the eight seconds the job would have taken")
        try await waitUntilIdle(rig)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 1)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        rig.engine.interactiveDictationBegan()
        XCTAssertTrue(rig.engine.computeJobs.isIdle, "with nothing in flight there is nothing to stop")

        // One transcription at a time: a second iPhone is told to look elsewhere, and the first
        // is not disturbed.
        rig.compute.with { $0.delay = 0.6 }
        let count = rig.compute.with { $0.transcribeJobs.count }
        let first = Task { try await self.transcribe(rig, token: token, good) }
        for _ in 0..<400 where rig.compute.with({ $0.transcribeJobs.count }) == count {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let second = try await transcribe(rig, token: token, good)
        XCTAssertEqual(second.status, 503)
        XCTAssertEqual(try refusal(second)["code"], "busy")
        let finished = try await first.value
        XCTAssertEqual(finished.status, 200)
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.count }, count + 1)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 1, "nobody stopped the first one")
    }

    func testComputeJobsHoldOneSlotForBothKindsAndStopOnDemand() {
        let jobs = PhoneSyncComputeJobs()
        XCTAssertTrue(jobs.isIdle)
        XCTAssertFalse(jobs.isBusy)
        XCTAssertNil(jobs.current)
        let transcription = jobs.begin(.transcribe)
        XCTAssertNotNil(transcription)
        XCTAssertEqual(jobs.current, .transcribe)
        XCTAssertNil(jobs.begin(.transcribe), "one transcription at a time")
        XCTAssertNil(jobs.begin(.polish), "and no polish beside it: the two share the one slot")
        XCTAssertFalse(jobs.isIdle)
        XCTAssertTrue(jobs.isBusy)

        var stopped: [String] = []
        jobs.attach(transcription!) { stopped.append("transcribe") }
        XCTAssertFalse(jobs.isStopped(transcription!))
        XCTAssertEqual(jobs.cancelAll(), 1)
        XCTAssertEqual(stopped, ["transcribe"])
        XCTAssertTrue(jobs.isStopped(transcription!))
        XCTAssertEqual(jobs.cancelAll(), 0, "a job is stopped once")
        XCTAssertEqual(stopped, ["transcribe"])
        XCTAssertFalse(jobs.isIdle, "stopped is not gone: the slot is taken until the job lets go of it")
        XCTAssertNil(jobs.begin(.polish))
        XCTAssertTrue(jobs.end(transcription!), "it was stopped")
        XCTAssertTrue(jobs.isIdle)
        XCTAssertFalse(jobs.end(transcription!), "and it lets go once")

        // A job that was told to stop before it could say how is stopped the moment it does.
        let polishing = jobs.begin(.polish)
        XCTAssertNotNil(polishing, "the slot is free again, for either kind")
        XCTAssertEqual(jobs.current, .polish)
        XCTAssertNil(jobs.begin(.transcribe))
        XCTAssertEqual(jobs.cancelAll(), 1)
        jobs.attach(polishing!) { stopped.append("polish") }
        XCTAssertEqual(stopped, ["transcribe", "polish"])
        XCTAssertTrue(jobs.end(polishing!))

        // A job that is over cannot free, or stop, the one that came after it.
        let next = jobs.begin(.transcribe)
        XCTAssertNotNil(next)
        XCTAssertFalse(jobs.end(polishing!))
        jobs.attach(polishing!) { stopped.append("stale") }
        XCTAssertFalse(jobs.isStopped(next!))
        XCTAssertFalse(jobs.isIdle)
        XCTAssertFalse(jobs.end(next!), "this one ran to its end")
        XCTAssertEqual(jobs.cancelAll(), 0)
        XCTAssertEqual(stopped, ["transcribe", "polish"])
        XCTAssertTrue(jobs.isIdle)
    }

    /// Waits for the engine's one compute slot to come free.
    private func waitUntilIdle(_ rig: Rig, seconds: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !rig.engine.computeJobs.isIdle, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Waits for `condition`, and fails when it never comes true.
    private func waitFor(
        _ what: String, seconds: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("never happened: \(what)", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testTranscribeAndPolishShareTheOneComputeSlot() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let good = transcribeBody(oneSecond)
        let text = "so um i think we should ship the new build on thursday"
        let busy = ["error": "Mac is busy dictating", "code": "busy"]

        // A transcription has the slot: a polish is told to look elsewhere, and the LLM is
        // never asked, so the two cannot hold the recognizer and the LLM at the same time.
        rig.compute.with { $0.delay = 0.6 }
        let transcribing = Task { try await self.transcribe(rig, token: token, good) }
        try await waitFor("the recognizer has the job") { rig.compute.with { $0.transcribeJobs.count } == 1 }
        XCTAssertEqual(rig.engine.computeJobs.current, .transcribe)
        let polishRefused = try await polish(rig, token: token, ["text": text])
        XCTAssertEqual(polishRefused.status, 503)
        XCTAssertEqual(try refusal(polishRefused), busy)
        XCTAssertTrue(rig.compute.with { $0.polishJobs.isEmpty }, "the LLM was never asked")
        let transcribed = try await transcribing.value
        XCTAssertEqual(transcribed.status, 200, "and the transcription was not disturbed")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // The other way round: a polish has the slot, and a transcription is turned away.
        let polishing = Task { try await self.polish(rig, token: token, ["text": text]) }
        try await waitFor("the LLM has the job") { rig.compute.with { $0.polishJobs.count } == 1 }
        XCTAssertEqual(rig.engine.computeJobs.current, .polish)
        let transcribeRefused = try await transcribe(rig, token: token, good)
        XCTAssertEqual(transcribeRefused.status, 503)
        XCTAssertEqual(try refusal(transcribeRefused), busy)
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.count }, 1, "the recognizer was never asked")
        let polished = try await polishing.value
        XCTAssertEqual(polished.status, 200)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // A request that arrives as the other is finishing waits its turn within `busyWait`.
        let patient = makeRig(name: "patient-slot", computeBusyWait: 20)
        let patientToken = try await pair(patient)
        patient.compute.with { $0.delay = 0.3 }
        let ahead = Task { try await self.transcribe(patient, token: patientToken, good) }
        try await waitFor("the first job started") { patient.compute.with { $0.transcribeJobs.count } == 1 }
        let behind = try await polish(patient, token: patientToken, ["text": text])
        XCTAssertEqual(behind.status, 200, "it ran after the transcription, not beside it")
        let aheadDone = try await ahead.value
        XCTAssertEqual(aheadDone.status, 200)

        // Free again, both are taken, and nobody was stopped along the way.
        rig.compute.with { $0.delay = 0 }
        let again = try await transcribe(rig, token: token, good)
        XCTAssertEqual(again.status, 200)
        let polishedAgain = try await polish(rig, token: token, ["text": text])
        XCTAssertEqual(polishedAgain.status, 200)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 0)
        XCTAssertEqual(patient.compute.with { $0.cancellations }, 0)
    }

    func testADictationOnThisMacStopsAnIPhonesJobAtOnceAndTheSlotComesBackClean() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let good = transcribeBody(oneSecond)
        let text = "so um i think we should ship the new build on thursday"
        let busy = ["error": "Mac is busy dictating", "code": "busy"]

        // A transcription in flight when the dictation starts.
        rig.compute.with { $0.delay = 30 }
        let transcribing = Task { try await self.transcribe(rig, token: token, good) }
        try await waitFor("the recognizer has the job") { rig.compute.with { $0.transcribeJobs.count } == 1 }
        XCTAssertEqual(rig.engine.computeJobs.current, .transcribe)
        var began = Date()
        rig.engine.interactiveDictationBegan()
        let stoppedTranscription = try await transcribing.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "at once, not after the thirty seconds it had left")
        XCTAssertEqual(stoppedTranscription.status, 503)
        XCTAssertEqual(try refusal(stoppedTranscription), busy)
        try await waitUntilIdle(rig)
        XCTAssertTrue(rig.engine.computeJobs.isIdle, "the slot came back")
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 1, "the work itself was cancelled, not just disowned")
        XCTAssertEqual(rig.compute.with { $0.carriedOn }, 0)

        // A polish in flight is stopped the same way, through the same slot.
        let polishing = Task { try await self.polish(rig, token: token, ["text": text]) }
        try await waitFor("the LLM has the job") { rig.compute.with { $0.polishJobs.count } == 1 }
        XCTAssertEqual(rig.engine.computeJobs.current, .polish)
        began = Date()
        rig.engine.interactiveDictationBegan()
        let stoppedPolish = try await polishing.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
        XCTAssertEqual(stoppedPolish.status, 503)
        XCTAssertEqual(try refusal(stoppedPolish), busy)
        try await waitUntilIdle(rig)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 2)

        // The slot is as good as new: the next request of either kind is served.
        rig.compute.with { $0.delay = 0 }
        let after = try await transcribe(rig, token: token, good)
        XCTAssertEqual(after.status, 200)
        let polishedAfter = try await polish(rig, token: token, ["text": text])
        XCTAssertEqual(polishedAfter.status, 200)
        XCTAssertEqual(rig.compute.with { $0.carriedOn }, 1)

        // A step that cannot be cut short (the recognizer halfway through a take): the iPhone
        // still hears `busy` at once, the slot stays taken until that step is over, so nothing
        // else can run beside it, and the job goes no further once it is.
        rig.compute.with { $0.stubborn = 1.5 }
        let stubborn = Task { try await self.transcribe(rig, token: token, good) }
        let jobs = rig.compute.with { $0.transcribeJobs.count }
        try await waitFor("the recognizer has the job") { rig.compute.with { $0.transcribeJobs.count } == jobs + 1 }
        began = Date()
        rig.engine.interactiveDictationBegan()
        let unheard = try await stubborn.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "not the second and a half the step still had to run")
        XCTAssertEqual(unheard.status, 503)
        XCTAssertEqual(try refusal(unheard), busy)
        XCTAssertFalse(rig.engine.computeJobs.isIdle, "the recognizer is still in use, so the slot is still taken")
        let tooSoon = try await polish(rig, token: token, ["text": text])
        XCTAssertEqual(tooSoon.status, 503, "nothing runs beside a job that has not let go yet")
        try await waitUntilIdle(rig)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertEqual(rig.compute.with { $0.carriedOn }, 1, "the stopped job never reached its next step")
        rig.compute.with { $0.stubborn = 0 }

        // A request that ends before its answer (timed out, or its iPhone went away) is
        // cancelled all the way down and gives the slot back too.
        rig.compute.with { $0.delay = 30 }
        let cancellations = rig.compute.with { $0.cancellations }
        let count = rig.compute.with { $0.transcribeJobs.count }
        let abandoned = Task { try await self.transcribe(rig, token: token, good) }
        try await waitFor("the recognizer has the job") { rig.compute.with { $0.transcribeJobs.count } == count + 1 }
        abandoned.cancel()
        let nobodyHeard = try await abandoned.value
        XCTAssertEqual(nobodyHeard.status, 503)
        try await waitUntilIdle(rig)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, cancellations + 1)
        rig.compute.with { $0.delay = 0 }
        let last = try await transcribe(rig, token: token, good)
        XCTAssertEqual(last.status, 200)
    }

    func testAJobAsksBeforeEachStepWhetherThisMacIsDictating() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let good = transcribeBody(oneSecond)
        let busy = ["error": "Mac is busy dictating", "code": "busy"]

        // A dictation that starts with nobody told (`interactiveDictationBegan()` is not called
        // in any of these) is still noticed before the next step is entered.
        // Admitted, then dictating before the audio is decoded. With nowhere to put a WAV,
        // decoding fails as this Mac's fault (500) the moment it is tried, so `busy` here
        // means it never was.
        let wave = transcribeBody(wav([tone(440, seconds: 1, sampleRate: 16_000)], sampleRate: 16_000), format: "wav")
        try FileManager.default.removeItem(at: rig.computeTmp)
        let tried = try await transcribe(rig, token: token, wave)
        XCTAssertEqual(tried.status, 500, "with this Mac idle, decoding is tried and fails")
        rig.compute.with { $0.dictatesAfterChecks = 1 }
        let beforeDecode = try await transcribe(rig, token: token, wave)
        XCTAssertEqual(beforeDecode.status, 503)
        XCTAssertEqual(try refusal(beforeDecode), busy)
        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty })
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        rig.compute.with { $0.dictating = false }
        try FileManager.default.createDirectory(at: rig.computeTmp, withIntermediateDirectories: true)

        // Decoded, then dictating before the recognizer: the recognizer is never asked.
        rig.compute.with { $0.dictatesAfterChecks = 2 }
        let beforeASR = try await transcribe(rig, token: token, good)
        XCTAssertEqual(beforeASR.status, 503)
        XCTAssertEqual(try refusal(beforeASR), busy)
        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty }, "the recognizer was never asked")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        rig.compute.with { $0.dictating = false }

        // Recognized, then dictating before the steps after it (the neural pass, the LLM):
        // the job is given the question to ask, and stops when the answer is yes.
        rig.compute.with { state in
            state.midJob = { rig.compute.with { $0.dictating = true } }
        }
        let afterASR = try await transcribe(rig, token: token, good)
        XCTAssertEqual(afterASR.status, 503)
        XCTAssertEqual(try refusal(afterASR), busy)
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.count }, 1)
        XCTAssertEqual(rig.compute.with { $0.carriedOn }, 0, "it went no further than the recognizer")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        rig.compute.with { state in
            state.midJob = nil
            state.dictating = false
        }

        // A polish: admitted, then dictating before the LLM is asked.
        rig.compute.with { $0.dictatesAfterChecks = 1 }
        let beforeLLM = try await polish(rig, token: token, ["text": "um ship it on thursday you know"])
        XCTAssertEqual(beforeLLM.status, 503)
        XCTAssertEqual(try refusal(beforeLLM), busy)
        XCTAssertTrue(rig.compute.with { $0.polishJobs.isEmpty }, "the LLM was never asked")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        rig.compute.with { $0.dictating = false }

        // With this Mac idle the same job asks, hears no, and runs to its end.
        let served = try await transcribe(rig, token: token, good)
        XCTAssertEqual(served.status, 200)
        XCTAssertEqual(rig.compute.with { $0.carriedOn }, 1)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 0)
    }

    func testAnIPhonesPolishWaitsBehindThisMacInTheLLMQueue() {
        // `yap-mlx` knows `speculative`/`low` and `final`/`high`, and treats anything else
        // (`background` included) as `normal`, level with what this Mac asks for itself.
        XCTAssertEqual(PhoneSyncComputePipeline.llmPriority, "low")
        let body = SpeechRewriter.requestBody(
            messages: [["role": "user", "content": "hi"]], maxTokens: 28, temperature: 0, stream: false,
            backend: .mlx(model: .gemma4_e2b, binary: URL(fileURLWithPath: "/Applications/Yap.app/Contents/MacOS/yap-mlx")),
            priority: PhoneSyncComputePipeline.llmPriority)
        XCTAssertEqual(body["priority"] as? String, "low")
        // A dictation somebody is waiting for goes ahead of all that is `normal` there: Ambient,
        // meeting briefs, covers.
        XCTAssertEqual(PhoneSyncComputePipeline.dictationLLMPriority, "final")
    }

    func testAPolishIsOnlyBegunWithTimeToFinishIt() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func left(_ seconds: Double) -> TimeInterval? {
            PhoneSyncComputePipeline.polishAllowance(answerBy: now.addingTimeInterval(seconds), now: now)
        }
        // An iPhone that does not say how long it waits is served as it always was.
        XCTAssertEqual(PhoneSyncComputePipeline.polishAllowance(answerBy: nil, now: now), PhoneSyncProtocol.computePolishWait)
        XCTAssertEqual(left(20), PhoneSyncProtocol.computePolishWait, "never more than it was")
        XCTAssertEqual(left(3) ?? 0, 2.5, accuracy: 0.001, "less what the way back takes")
        XCTAssertEqual(left(1.5) ?? 0, 1, accuracy: 0.001)
        for tight in [1.4, 0.5, 0, -2] { XCTAssertNil(left(tight), "\(tight)") }

        XCTAssertNil(PhoneSyncComputePipeline.answerBy(budgetMs: nil, from: now))
        XCTAssertNil(PhoneSyncComputePipeline.answerBy(budgetMs: 0, from: now))
        XCTAssertNil(PhoneSyncComputePipeline.answerBy(budgetMs: -5, from: now))
        XCTAssertEqual(PhoneSyncComputePipeline.answerBy(budgetMs: 6_500, from: now), now.addingTimeInterval(6.5))
        XCTAssertEqual(PhoneSyncComputePipeline.answerBy(budgetMs: .max, from: now), now.addingTimeInterval(120))

        // A cold engine that takes all of the time leaves none for the pass: the text goes out.
        let asked = Date()
        let text = "one two three four five six"
        let answer = await PhoneSyncComputePipeline.polish(text, style: .standard, wait: 1, isStrict: true) { _ in
            try? await Task.sleep(nanoseconds: 700_000_000)
            return true
        }
        XCTAssertEqual(answer, text)
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1.5)
    }

    /// Stands in for the local LLM engine: takes requests, answers `GET /ok`, and otherwise
    /// says nothing, as an engine does while it generates. Notes every caller that hangs up.
    private final class SilentEngine: @unchecked Sendable {
        struct State {
            var listening = false
            var accepted = 0
            var requests = 0
            var hungUp = 0
        }

        let listener: NWListener
        private let queue = DispatchQueue(label: "yap.phone-sync.test-engine")
        private let lock = NSLock()
        private var state = State()

        init() throws {
            let parameters = NWParameters.tcp
            parameters.acceptLocalOnly = true
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state { self?.with { $0.listening = true } }
            }
            listener.start(queue: queue)
        }

        func with<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        private func accept(_ connection: NWConnection) {
            with { $0.accepted += 1 }
            connection.start(queue: queue)
            read(connection, heard: false)
        }

        private func read(_ connection: NWConnection, heard: Bool) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    if !heard { self.with { $0.requests += 1 } }
                    if String(decoding: data, as: UTF8.self).hasPrefix("GET /ok ") {
                        let reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                        connection.send(content: Data(reply.utf8), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                }
                if complete || error != nil {
                    self.with { $0.hungUp += 1 }
                    connection.cancel()
                } else {
                    self.read(connection, heard: heard || !(data?.isEmpty ?? true))
                }
            }
        }
    }

    func testCancellingAnLLMRequestHangsUpOnTheEngine() async throws {
        let engine = try SilentEngine()
        defer { engine.listener.cancel() }
        try await waitFor("the stand-in engine is listening") { engine.with { $0.listening } }
        let port = try XCTUnwrap(engine.listener.port?.rawValue)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // A request nobody cancels gets its answer, as before.
        var ok = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/ok")!)
        ok.timeoutInterval = 10
        let (data, response) = try await SpeechRewriter.cancellableData(for: ok, session: session)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
        XCTAssertEqual(engine.with { $0.hungUp }, 0)

        // A completion the engine is still working on, with a minute before it would time out.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.httpBody = Data(#"{"model":"local","messages":[]}"#.utf8)
        let slow = request
        let call = Task { try await SpeechRewriter.cancellableData(for: slow, session: session) }
        try await waitFor("the engine has the request") { engine.with { $0.requests } == 2 }
        XCTAssertEqual(engine.with { $0.hungUp }, 0)

        // The caller gives way: it returns at once, and the engine sees the socket close, which
        // is what makes `yap-mlx` stop generating.
        let cancelledAt = Date()
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("a cancelled request has no answer")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 2, "not the minute its timeout allowed")
        try await waitFor("the engine saw the caller hang up") { engine.with { $0.hungUp } == 1 }

        // A caller that was cancelled before it asked never reaches the engine at all.
        let accepted = engine.with { $0.accepted }
        let late = Task { () async throws -> (Data, URLResponse) in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SpeechRewriter.cancellableData(for: slow, session: session)
        }
        do {
            _ = try await late.value
            XCTFail("a cancelled request has no answer")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(engine.with { $0.accepted }, accepted, "nothing was sent")
    }

    func testPolishSendsTextThroughTheLocalLLMAndRefusesTheRest() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncComputeRoute.polish, "/v1/compute/polish")
        let text = "so um i think we should ship the new build on thursday"

        rig.compute.with { $0.polished = "I think we should ship the new build on Thursday." }
        let response = try await polish(rig, token: token, ["text": text, "style": "email"])
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        let json = try object(response)
        XCTAssertEqual(Set(json.keys), polishKeys)
        XCTAssertEqual(json["formattedText"] as? String, "I think we should ship the new build on Thursday.")
        XCTAssertEqual(json["polished"] as? Bool, true)
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(json["llmModel"] as? String, "Gemma 4 E2B (MLX)")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(json["ms"] as? Int), 0)
        XCTAssertEqual(rig.compute.with { $0.polishJobs }, [PhoneSyncPolishJob(text: text, style: .email)])

        // No LLM on this Mac, or an edit it would not stand behind: the text comes back as sent.
        rig.compute.with { state in
            state.polished = nil
            state.status.llmModel = nil
        }
        let unchanged = try object(try await polish(rig, token: token, ["text": text]))
        XCTAssertEqual(Set(unchanged.keys), polishKeys)
        XCTAssertEqual(unchanged["formattedText"] as? String, text)
        XCTAssertEqual(unchanged["polished"] as? Bool, false)
        XCTAssertTrue(unchanged["llmModel"] is NSNull)
        XCTAssertEqual(rig.compute.with { $0.polishJobs.last?.style }, .standard)

        // Text is taken up to 100 KB, counted in bytes.
        let limit = PhoneSyncProtocol.maxComputeTextBytes
        XCTAssertEqual(limit, 100 * 1024)
        let full = try await polish(rig, token: token, ["text": String(repeating: "a", count: limit)])
        XCTAssertEqual(full.status, 200)
        let handled = rig.compute.with { $0.polishJobs.count }
        for (name, body, code) in [
            ("one byte over", ["text": String(repeating: "a", count: limit + 1)] as [String: Any], "text_too_long"),
            ("fewer characters but more bytes", ["text": String(repeating: "é", count: limit / 2 + 1)], "text_too_long"),
            ("empty", ["text": ""], "empty_text"),
            ("only spaces", ["text": " \n\t "], "empty_text"),
            ("no text", ["style": "chat"], "invalid_request"),
            ("text that is not text", ["text": 42], "invalid_request"),
        ] {
            let refused = try await polish(rig, token: token, body)
            XCTAssertEqual(refused.status, 400, name)
            XCTAssertEqual(try refusal(refused)["code"], code, name)
        }
        var notJSON = try request("POST", PhoneSyncComputeRoute.polish, token: token)
        notJSON.body = Data("text=hello".utf8)
        let garbled = await rig.engine.respond(to: notJSON, connection: connection)
        XCTAssertEqual(garbled.status, 400)
        XCTAssertEqual(rig.compute.with { $0.polishJobs.count }, handled, "none of that reached the LLM")

        // Who may ask.
        let anonymous = try await polish(rig, token: nil, ["text": text])
        XCTAssertEqual(anonymous.status, 401)
        XCTAssertEqual(anonymous.headers["WWW-Authenticate"], "Bearer")
        let forged = try await polish(rig, token: PhoneSyncCrypto.makeToken(), ["text": text])
        XCTAssertEqual(forged.status, 401)
        var fromBrowser = try request("POST", PhoneSyncComputeRoute.polish, token: token, json: ["text": text])
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        let wrongMethod = await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.polish, token: token), connection: connection)
        XCTAssertEqual(wrongMethod.status, 405)
        XCTAssertEqual(wrongMethod.headers["Allow"], "POST")

        rig.app.config.phoneSyncComputeEnabled = false
        let disabled = try await polish(rig, token: token, ["text": text])
        XCTAssertEqual(disabled.status, 403)
        XCTAssertEqual(
            try refusal(disabled), ["error": "Compute offload is disabled on this Mac", "code": "disabled"])
        rig.app.config.phoneSyncComputeEnabled = true

        // The LLM is this Mac's first: while it dictates, an iPhone's polish waits its turn.
        rig.compute.with { $0.dictating = true }
        let busy = try await polish(rig, token: token, ["text": text])
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(try refusal(busy), ["error": "Mac is busy dictating", "code": "busy"])
        rig.compute.with { $0.dictating = false }
        XCTAssertEqual(rig.compute.with { $0.polishJobs.count }, handled)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
    }

    /// The same request, sealed as an iPhone does it, and the answer opened.
    private func sealed(_ rig: Rig, _ path: String, token: String, json: Any) async throws -> PhoneSyncHTTPResponse {
        typealias E2EE = PhoneSyncE2EE
        let keys = E2EE.Keys(token: token)
        let header = E2EE.Header(
            direction: .toMac, keys: keys, instance: rig.engine.sealedWindow.instance, sequence: 1,
            timestamp: E2EE.milliseconds(rig.clock.now))
        var context = E2EE.Context(method: "POST", target: path)
        let frame = E2EE.Frame(headers: ["content-type": "application/json"], body: try JSONSerialization.data(withJSONObject: json))
        let envelope = try E2EE.seal(frame, header: header, context: context, keys: keys)
        context.requestSalt = header.salt
        let response = await rig.engine.respond(
            to: PhoneSyncHTTPRequest(
                method: "POST", path: path, headers: ["authorization": E2EE.Header.authorization(envelope.header)], body: envelope.body),
            connection: connection)
        XCTAssertEqual(response.status, 200)
        let answer = try E2EE.open(E2EE.envelope(inAnswer: response.body), direction: .toPhone, context: context, keys: keys)
        XCTAssertEqual(answer.header.kind, .message)
        return PhoneSyncHTTPResponse(status: answer.frame.status, body: answer.frame.body)
    }

    /// Neither what Ambient heard nor a command for this Mac is taken in the clear, from whomever it is paired with
    /// and however long ago.
    func testMakimaTakesNothingInTheClear() async throws {
        let rig = makeRig(), token = try await pair(rig)
        XCTAssertNil(rig.engine.devices.devices[0].e2eeVersion, "paired as it was done before there was a seal")
        let bodies: [(String, [String: Any])] = [
            (PhoneSyncComputeRoute.chat, ["messages": [["role": "user", "content": "T1 | van"]]]),
            (PhoneSyncParityRoute.makima, ["command": "open Safari"]),
            (PhoneSyncMakimaSearch.path, ["terms": ["van"], "people": [String]()]),
            (PhoneSyncComputeRoute.chatProgress, ["streamId": UUID().uuidString, "have": 0]),
        ]
        for (path, body) in bodies {
            XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(path), path)
            var asked = try request("POST", path, token: token, json: body)
            asked.headers["content-type"] = "application/json"
            let refused = await rig.engine.respond(to: asked, connection: connection)
            XCTAssertEqual(refused.status, PhoneSyncEngine.needsEncryption.status, path)
            XCTAssertEqual(refused.body, PhoneSyncEngine.needsEncryption.body, path)
        }
        XCTAssertEqual(rig.compute.with { $0.chatJobs.count }, 0)
        // What a dictation needs is still given to such an iPhone.
        let polished = try await polish(rig, token: token, ["text": "so the van is booked for friday"])
        XCTAssertEqual(polished.status, 200)
        let answer = try await sealed(rig, bodies[0].0, token: token, json: bodies[0].1)
        XCTAssertEqual(answer.status, 200, String(decoding: answer.body, as: UTF8.self))
        XCTAssertEqual(rig.compute.with { $0.chatJobs.count }, 1)
        // Past the seal, and stopped by what is off on this Mac.
        let command = try await sealed(rig, bodies[1].0, token: token, json: bodies[1].1)
        XCTAssertEqual(command.status, 403)
        // Nor is anything looked through before the app has said that nothing is locked.
        let searched = try await sealed(rig, bodies[2].0, token: token, json: bodies[2].1)
        XCTAssertEqual(searched.status, 403)
    }

    /// An iPhone sees an answer grow while it waits for all of it, and nothing of it is left afterwards.
    func testAnAnswerOfMakimasIsSeenWhileItIsWritten() async throws {
        let rig = makeRig(), token = try await pair(rig), id = UUID().uuidString
        let words = (1...12).map { Array(repeating: "van", count: $0).joined(separator: " ") }
        rig.compute.with { $0.chatPieces = words }
        async let whole = sealed(rig, PhoneSyncComputeRoute.chat, token: token, json: ["messages": [["role": "user", "content": "van?"]], "streamId": id])
        var seen: [String] = []
        for _ in 0..<60 where seen.count < 3 {
            let now = try await sealed(rig, PhoneSyncComputeRoute.chatProgress, token: token, json: ["streamId": id, "have": seen.last?.utf8.count ?? 0])
            XCTAssertEqual(now.status, 200)
            if let text = try object(now)["content"] as? String, !text.isEmpty { seen.append(text) } else { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(seen.count, 3)
        XCTAssertTrue(seen.allSatisfy(words.contains))
        XCTAssertEqual(seen, seen.sorted { $0.count < $1.count })
        let answer = try await whole
        XCTAssertEqual(answer.status, 200)
        let after = try object(try await sealed(rig, PhoneSyncComputeRoute.chatProgress, token: token, json: ["streamId": id, "have": 0]))
        XCTAssertEqual(after["isDone"] as? Bool, true)
        XCTAssertEqual(after["content"] as? String, "")
        rig.app.config.phoneSyncComputeEnabled = false
        let off = try await sealed(rig, PhoneSyncComputeRoute.chatProgress, token: token, json: ["streamId": id, "have": 0])
        XCTAssertEqual(off.status, 403)
    }

    /// The same request a Linux server takes, for a paired iPhone alone, and no archive of this Mac's in it.
    func testMakimasQuestionIsAnsweredForAPairedIPhoneAlone() async throws {
        let rig = makeRig(), token = try await pair(rig), path = PhoneSyncComputeRoute.chat
        XCTAssertEqual(path, "/v1/compute/chat")
        XCTAssertTrue(PhoneSyncComputeRoute.isWork(path) && PhoneSyncEngine.needsPairedDevice(path))
        func ask(_ body: Any, _ token: String?) async throws -> PhoneSyncHTTPResponse {
            if let token { return try await sealed(rig, path, token: token, json: body) }
            return await rig.engine.respond(to: try request("POST", path, json: body), connection: connection)
        }
        let messages = [["role": "system", "content": "Answer."], ["role": "user", "content": "T1 | van"]]
        let answer = try await ask(["messages": messages, "maxTokens": 9_000, "temperature": 0], token)
        XCTAssertEqual(answer.status, 200, String(decoding: answer.body, as: UTF8.self))
        XCTAssertEqual(try object(answer)["content"] as? String, "{}")
        XCTAssertEqual(rig.compute.with { $0.chatJobs }, [PhoneSyncChatJob(messages: messages, maxTokens: PhoneSyncChatRequest.maxTokens, temperature: 0)])
        let bad: [Any] = [
            ["messages": [[String: String]]()], ["messages": [["role": "tool", "content": "x"]]], ["messages": [messages[0]]],
            ["messages": [["role": "user", "content": String(repeating: "a", count: PhoneSyncChatRequest.maxTextBytes + 1_000)]]],
        ]
        for body in bad {
            let refused = try await ask(body, token)
            XCTAssertEqual(refused.status, 400)
        }
        let stranger = try await ask(["messages": messages], nil)
        XCTAssertEqual(stranger.status, 401)
        rig.app.config.phoneSyncComputeEnabled = false
        let off = try await ask(["messages": messages], token)
        XCTAssertEqual(off.status, 403)
        XCTAssertEqual(rig.compute.with { $0.chatJobs.count }, 1)
        XCTAssertFalse(((try? String(contentsOf: rig.logURL, encoding: .utf8)) ?? "").contains("van"))
    }

    /// Until the app has said that computer control is on and nothing is locked, she does nothing for an iPhone.
    func testMakimaIsShutToAnIPhoneUntilTheAppOpensHer() async throws {
        let rig = makeRig(), token = try await pair(rig), path = PhoneSyncParityRoute.makima
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(path))
        let said = try object(await rig.engine.respond(to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection))
        XCTAssertEqual((said["__KEEP_MAKIMA_REMOTE__"] as? [String: Any])?["available"] as? Bool, false)
        let refused = try await sealed(rig, path, token: token, json: ["command": "open Safari"])
        XCTAssertEqual(refused.status, 403)
        let stranger = await rig.engine.respond(to: try request("POST", path, json: ["command": "open Safari"]), connection: connection)
        XCTAssertEqual(stranger.status, 401)
    }

    private func meetingTitle(_ rig: Rig, token: String?, _ body: [String: Any]) async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.meetingTitle, token: token, json: body), connection: connection)
    }

    func testAMeetingTitleIsMadeForAPairedIPhoneAlone() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncComputeRoute.meetingTitle, "/v1/compute/meeting-title")
        XCTAssertTrue(PhoneSyncComputeRoute.isWork(PhoneSyncComputeRoute.meetingTitle))
        let transcript = "Speaker 1: Let's fix the crash in the bleed gate.\nSpeaker 2: And cut a release today."

        rig.compute.with { $0.title = "Bleed Gate Crash Fix" }
        let response = try await meetingTitle(rig, token: token, ["transcript": transcript])
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        let json = try object(response)
        XCTAssertEqual(Set(json.keys), ["title", "macName", "llmModel", "ms"])
        XCTAssertEqual(json["title"] as? String, "Bleed Gate Crash Fix")
        XCTAssertEqual(json["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(rig.compute.with { $0.titleJobs }, [PhoneSyncMeetingTitleJob(transcript: transcript)])

        // No title, or one this Mac would not give a meeting of its own.
        for bad in [nil, "Meeting Summary", "Sure, here is a title for your meeting.", "Meeting — Dec 7, 7:01 AM"] {
            rig.compute.with { $0.title = bad }
            let none = try object(try await meetingTitle(rig, token: token, ["transcript": transcript]))
            XCTAssertTrue(none["title"] is NSNull, bad ?? "nil")
        }
        rig.compute.with { $0.title = "Bleed Gate Crash Fix" }

        let limit = PhoneSyncProtocol.maxMeetingTitleTextBytes
        XCTAssertEqual(limit, 32 * 1024)
        let full = try await meetingTitle(rig, token: token, ["transcript": String(repeating: "a", count: limit)])
        XCTAssertEqual(full.status, 200)
        let handled = rig.compute.with { $0.titleJobs.count }
        for (name, body, status, code) in [
            ("one byte over", ["transcript": String(repeating: "a", count: limit + 1)] as [String: Any], 400, "text_too_long"),
            ("more bytes than characters", ["transcript": String(repeating: "é", count: limit / 2 + 1)], 400, "text_too_long"),
            ("far too much", ["transcript": String(repeating: "a", count: PhoneSyncProtocol.maxMeetingTitleBodyBytes)], 413, "too_large"),
            ("only spaces", ["transcript": " \n "], 400, "empty_text"),
            ("no transcript", ["text": "hello"], 400, "invalid_request"),
        ] {
            let refused = try await meetingTitle(rig, token: token, body)
            XCTAssertEqual(refused.status, status, name)
            XCTAssertEqual(try refusal(refused)["code"], code, name)
        }

        let anonymous = try await meetingTitle(rig, token: nil, ["transcript": transcript])
        XCTAssertEqual(anonymous.status, 401)
        let forged = try await meetingTitle(rig, token: PhoneSyncCrypto.makeToken(), ["transcript": transcript])
        XCTAssertEqual(forged.status, 401)
        var fromBrowser = try request("POST", PhoneSyncComputeRoute.meetingTitle, token: token, json: ["transcript": transcript])
        fromBrowser.headers["origin"] = "https://evil.example"
        let browser = await rig.engine.respond(to: fromBrowser, connection: connection)
        XCTAssertEqual(browser.status, 403)
        let wrongMethod = await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.meetingTitle, token: token), connection: connection)
        XCTAssertEqual(wrongMethod.status, 405)

        rig.app.config.phoneSyncComputeEnabled = false
        let disabled = try await meetingTitle(rig, token: token, ["transcript": transcript])
        XCTAssertEqual(disabled.status, 403)
        XCTAssertEqual(try refusal(disabled)["code"], "disabled")
        rig.app.config.phoneSyncComputeEnabled = true

        rig.compute.with { $0.dictating = true }
        let busy = try await meetingTitle(rig, token: token, ["transcript": transcript])
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(try refusal(busy)["code"], "busy")
        rig.compute.with { $0.dictating = false }
        XCTAssertEqual(rig.compute.with { $0.titleJobs.count }, handled, "none of that reached the LLM")

        rig.compute.with { $0.error = PhoneSyncComputeFailure.unavailable }
        let noModel = try await meetingTitle(rig, token: token, ["transcript": transcript])
        XCTAssertEqual(noModel.status, 503)
        XCTAssertEqual(try refusal(noModel)["code"], "unavailable")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // The parser turns a body that is too large away before it reads any of it.
        let head = PhoneSyncHTTPRequest(
            method: "POST", path: PhoneSyncComputeRoute.meetingTitle, headers: ["authorization": "Bearer \(token)"])
        XCTAssertEqual(rig.engine.bodyLimit(for: head), PhoneSyncProtocol.maxMeetingTitleBodyBytes)
        // The log is told how much there was, and whether it was named.
        XCTAssertEqual(
            PhoneSyncComputePipeline.meetingTitleLogLine(words: 14, ms: 210, titled: true),
            "phone sync: compute meeting title 14 words in 210ms (titled)")
    }

    func testAnIPhonesTranscriptMakesTheSameExcerptAsThisMacsOwn() throws {
        XCTAssertEqual(
            MeetingTitleGenerator.buildContextExcerpt(transcript: "You:  Fix the\tcrash\r\n\n Sarah: Today "),
            "Transcript:\nYou: Fix the crash\nSarah: Today")
        XCTAssertNil(MeetingTitleGenerator.buildContextExcerpt(transcript: "You: Hi there"))
        XCTAssertNil(MeetingTitleGenerator.buildContextExcerpt(transcript: " \n "))
        let long = (0..<2_000).map { "You: line \($0) of the meeting" }.joined(separator: "\n")
        let excerpt = try XCTUnwrap(MeetingTitleGenerator.buildContextExcerpt(transcript: long))
        XCTAssertLessThan(excerpt.count, 3_400)
        XCTAssertTrue(excerpt.hasPrefix("Transcript:\nYou: line 0 of"))
        XCTAssertTrue(excerpt.hasSuffix("line 1999 of the meeting"))
    }

    func testOnlyAPairedIPhoneSendingAudioGetsTheLargerBodyLimit() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let small = PhoneSyncProtocol.maxBodyBytes
        let large = PhoneSyncProtocol.maxComputeBodyBytes
        XCTAssertEqual(small, 2 * 1024 * 1024)
        XCTAssertEqual(large, 16 * 1024 * 1024)

        func head(_ method: String, _ path: String, token: String?, origin: String? = nil) -> PhoneSyncHTTPRequest {
            var headers: [String: String] = [:]
            if let token { headers["authorization"] = "Bearer \(token)" }
            if let origin { headers["origin"] = origin }
            return PhoneSyncHTTPRequest(method: method, path: path, headers: headers)
        }
        let transcribe = PhoneSyncComputeRoute.transcribe
        XCTAssertEqual(rig.engine.bodyLimit(for: head("POST", transcribe, token: token)), large)
        XCTAssertEqual(rig.engine.bodyLimit(for: head("POST", transcribe, token: nil)), small, "not paired")
        XCTAssertEqual(rig.engine.bodyLimit(for: head("POST", transcribe, token: PhoneSyncCrypto.makeToken())), small)
        XCTAssertEqual(
            rig.engine.bodyLimit(for: head("POST", transcribe, token: token, origin: "https://evil.example")), small)
        XCTAssertEqual(rig.engine.bodyLimit(for: head("PUT", transcribe, token: token)), small)
        for path in ["/v1/sync", "/v1/logs", "/v1/paste", "/v1/pair", PhoneSyncComputeRoute.polish, "/v1/compute/transcribe/x"] {
            XCTAssertEqual(rig.engine.bodyLimit(for: head("POST", path, token: token)), small, path)
        }
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        XCTAssertEqual(rig.engine.bodyLimit(for: head("POST", transcribe, token: token)), small, "unpaired since")

        // The parser asks before it reads a byte of the body.
        let again = try await pair(rig)
        func announce(_ path: String, token: String?, length: Int) -> PhoneSyncHTTPAccumulator.Result {
            var accumulator = PhoneSyncHTTPAccumulator(bodyLimit: { rig.engine.bodyLimit(for: $0) })
            let authorization = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
            return accumulator.append(Data("POST \(path) HTTP/1.1\r\nHost: x\r\n\(authorization)Content-Length: \(length)\r\n\r\n".utf8))
        }
        XCTAssertEqual(announce(transcribe, token: again, length: large), .incomplete, "exactly 16 MB is waited for")
        XCTAssertEqual(
            announce(transcribe, token: again, length: large + 1),
            .failure(status: 413, message: "Request body is larger than 16 MB"))
        XCTAssertEqual(
            announce(transcribe, token: nil, length: small + 1),
            .failure(status: 413, message: "Request body is larger than 2 MB"),
            "a parser that is not told who may ask can only go by the size")
        for path in ["/v1/sync", "/v1/logs", "/v1/paste", PhoneSyncComputeRoute.polish] {
            XCTAssertEqual(
                announce(path, token: again, length: small + 1),
                .failure(status: 413, message: "Request body is larger than 2 MB"), path)
            XCTAssertEqual(announce(path, token: again, length: small), .incomplete, path)
        }
    }

    func testLoopbackComputeRoundTrip() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }

        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(ping.json["computeAvailable"] as? Bool, true)

        let capabilities = try await http("GET", PhoneSyncComputeRoute.capabilities, port: port, token: token)
        XCTAssertEqual(capabilities.status, 200)
        XCTAssertEqual(Set(capabilities.json.keys), capabilityKeys)
        XCTAssertEqual(capabilities.headers["cache-control"], "no-store")
        let anonymous = try await http("GET", PhoneSyncComputeRoute.capabilities, port: port)
        XCTAssertEqual(anonymous.status, 401)

        // A minute and a half of audio is 3.8 MB of JSON: more than any other request may send.
        let long = pcm([Int16](repeating: 1_000, count: 90 * 16_000))
        let body = transcribeBody(long, ["requestId": "REQ-LONG"])
        XCTAssertGreaterThan(try JSONSerialization.data(withJSONObject: body).count, PhoneSyncProtocol.maxBodyBytes)
        let transcribed = try await http("POST", PhoneSyncComputeRoute.transcribe, port: port, token: token, json: body)
        XCTAssertEqual(transcribed.status, 200)
        XCTAssertEqual(Set(transcribed.json.keys), transcribeKeys.union(["requestId"]))
        XCTAssertEqual(transcribed.json["formattedText"] as? String, "Ship it on Thursday.")
        XCTAssertEqual(transcribed.json["audioSeconds"] as? Double, 90)
        XCTAssertEqual(transcribed.headers["cache-control"], "no-store")
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.last?.samples.count }, 90 * 16_000)

        // The same bytes from anyone else are not read at all, and to any other endpoint they
        // stop at 2 MB.
        let transcribe = PhoneSyncComputeRoute.transcribe
        let over = PhoneSyncProtocol.maxBodyBytes + 1
        let stranger = await raw(
            Data("POST \(transcribe) HTTP/1.1\r\nHost: x\r\nContent-Length: \(over)\r\n\r\n".utf8), port: port)
        XCTAssertTrue(stranger.hasPrefix("HTTP/1.1 401 "), stranger)
        XCTAssertFalse(stranger.contains("larger than"), stranger)
        for path in ["/v1/sync", "/v1/logs", "/v1/paste", PhoneSyncComputeRoute.polish] {
            let reply = await raw(
                Data("POST \(path) HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(over)\r\n\r\n".utf8),
                port: port)
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 413 "), "\(path): \(reply)")
            XCTAssertTrue(reply.contains("larger than 2 MB"), "\(path): \(reply)")
        }
        // And a paired iPhone stops at 16 MB, told so before it has sent any of it.
        let tooMuch = await raw(
            Data("POST \(transcribe) HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(PhoneSyncProtocol.maxComputeBodyBytes + 1)\r\n\r\n".utf8),
            port: port)
        XCTAssertTrue(tooMuch.hasPrefix("HTTP/1.1 413 Content Too Large\r\n"), tooMuch)
        XCTAssertTrue(tooMuch.contains("larger than 16 MB"), tooMuch)
        XCTAssertTrue(tooMuch.contains("Connection: close"), tooMuch)

        rig.compute.with { $0.polished = "Ship it on Thursday." }
        let polished = try await http(
            "POST", PhoneSyncComputeRoute.polish, port: port, token: token, json: ["text": "um ship it on thursday you know"])
        XCTAssertEqual(polished.status, 200)
        XCTAssertEqual(Set(polished.json.keys), polishKeys)
        XCTAssertEqual(polished.json["formattedText"] as? String, "Ship it on Thursday.")

        rig.compute.with { $0.dictating = true }
        let busy = try await http("POST", transcribe, port: port, token: token, json: transcribeBody(oneSecond))
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(busy.json["code"] as? String, "busy")
        rig.compute.with { $0.dictating = false }

        let browser = await raw(
            Data("GET \(PhoneSyncComputeRoute.capabilities) HTTP/1.1\r\nHost: x\r\nOrigin: https://evil.example\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8),
            port: port)
        XCTAssertTrue(browser.hasPrefix("HTTP/1.1 403 "), browser)

        // The ordinary endpoints are as they were.
        let synced = try await http(
            "POST", "/v1/sync", port: port, token: token, json: ["deviceId": "IPHONE-1", "since": 0])
        XCTAssertEqual(synced.status, 200)
        XCTAssertNotNil(synced.json["compute"] as? [String: Any])

        // A request whose connection ends before its answer is ready (iPhone Sync turned off,
        // here) does not keep the speech model busy for an answer nobody will get.
        rig.compute.with { $0.delay = 30 }
        let jobs = rig.compute.with { $0.transcribeJobs.count }
        let abandoned = Task {
            try? await self.http("POST", transcribe, port: port, token: token, json: self.transcribeBody(self.oneSecond))
        }
        for _ in 0..<400 where rig.compute.with({ $0.transcribeJobs.count }) == jobs {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(rig.engine.computeJobs.isIdle)
        server.stop()
        try await waitUntilIdle(rig)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 1)
        let answer = await abandoned.value
        XCTAssertNil(answer?.json["formattedText"], "nobody got a transcript out of it")
    }

    // MARK: Review round 1: bounded decoding, one large upload, who may ask, and busy

    func testAudioDecoderRefusesSampleRatesNoRecordingHasBeforeItAllocatesForThem() async throws {
        let directory = tmp.appendingPathComponent("rates", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertEqual(PhoneSyncAudioDecoder.sourceSampleRates, 8_000...192_000)
        XCTAssertEqual(PhoneSyncAudioDecoder.maxChunkFrames, 65_536)

        // No block of a conversion is ever sized by the rate a file claims. At 1 Hz the old
        // arithmetic asked for 16 384 × 16 000 frames, a gigabyte, for a single block.
        for rate in [0.001, 1, 2, 7, 100, 500, 7_999, 8_000, 11_025, 16_000, 44_100, 48_000, 96_000, 192_000, 1e9] {
            let chunk = PhoneSyncAudioDecoder.chunkFrames(sourceRate: rate)
            XCTAssertLessThanOrEqual(chunk.output, PhoneSyncAudioDecoder.maxChunkFrames, "\(rate) Hz")
            XCTAssertLessThanOrEqual(chunk.input, 16_384, "\(rate) Hz")
            XCTAssertGreaterThanOrEqual(chunk.input, 1, "\(rate) Hz")
            XCTAssertGreaterThanOrEqual(chunk.output, 1, "\(rate) Hz")
        }
        for rate in [Double.nan, .infinity, 0, -44_100] {
            let chunk = PhoneSyncAudioDecoder.chunkFrames(sourceRate: rate)
            XCTAssertLessThanOrEqual(chunk.output, PhoneSyncAudioDecoder.maxChunkFrames, "\(rate) Hz")
            XCTAssertGreaterThanOrEqual(chunk.input, 1, "\(rate) Hz")
        }
        XCTAssertEqual(PhoneSyncAudioDecoder.chunkFrames(sourceRate: 16_000).input, 16_384, "ordinary rates read as before")
        XCTAssertEqual(PhoneSyncAudioDecoder.chunkFrames(sourceRate: 48_000).input, 16_384)

        // A well-formed WAV whose header says 1 Hz: 600 samples are "ten minutes", so its length
        // is no reason to refuse it. Its rate is, at once.
        let oneHertz = wav([[Int16](repeating: 1_000, count: 600)], sampleRate: 1)
        let fiveHundred = wav([tone(100, seconds: 4, sampleRate: 500)], sampleRate: 500)
        let refused: [(String, Data)] = [
            ("1 Hz", oneHertz), ("500 Hz", fiveHundred),
            ("just under 8 kHz", wav([tone(440, seconds: 1, sampleRate: 7_999)], sampleRate: 7_999)),
            ("just over 192 kHz", wav([tone(440, seconds: 0.5, sampleRate: 192_001)], sampleRate: 192_001)),
            ("1 Hz in stereo", wav([[Int16](repeating: 1, count: 600), [Int16](repeating: 2, count: 600)], sampleRate: 1)),
        ]
        for (name, file) in refused {
            let started = Date()
            XCTAssertThrowsError(
                try PhoneSyncAudioDecoder.decode(file, format: .wav, temporaryDirectory: directory), name
            ) {
                XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .invalid, name)
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 1, name)
            XCTAssertEqual(files(in: directory), [], "\(name): the file is gone all the same")
        }

        // The rule itself, for any such file the system is willing to open: the refusal comes
        // from the decoder's own check of the rate, before a converter or a buffer exists.
        for (name, file, rate) in [("1 Hz", oneHertz, 1.0), ("500 Hz", fiveHundred, 500.0)] {
            let url = directory.appendingPathComponent("\(Int(rate))hz.wav")
            try file.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            guard let opened = try? AVAudioFile(forReading: url) else { continue }
            XCTAssertEqual(opened.processingFormat.sampleRate, rate, name)
            XCTAssertThrowsError(try PhoneSyncAudioDecoder.resample(opened), name) {
                XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .invalid, name)
            }
        }

        // Both ends of the range are still read.
        let low = try PhoneSyncAudioDecoder.decode(
            wav([tone(440, seconds: 1, sampleRate: 8_000)], sampleRate: 8_000), format: .wav, temporaryDirectory: directory)
        XCTAssertEqual(Double(low.count), 16_000, accuracy: 80)
        let high = try PhoneSyncAudioDecoder.decode(
            wav([tone(440, seconds: 0.5, sampleRate: 192_000)], sampleRate: 192_000), format: .wav,
            temporaryDirectory: directory)
        XCTAssertEqual(Double(high.count), 8_000, accuracy: 80)
        XCTAssertEqual(Double(crossings(Array(high[2_000..<6_000]))), 2 * 440 * 0.25, accuracy: 6, "still 440 Hz")

        // Ten minutes is still measured a block at a time while decoding, at any rate.
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.decode(
            wav([[Int16](repeating: 0, count: 601 * 8_000)], sampleRate: 8_000), format: .wav, temporaryDirectory: directory)
        ) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooLong)
        }
        XCTAssertEqual(files(in: directory), [])

        // Over the wire: `400 invalid_audio`, at once, and the recognizer never hears of it.
        let rig = makeRig()
        let token = try await pair(rig)
        for (name, file) in refused {
            let started = Date()
            let response = try await transcribe(rig, token: token, transcribeBody(file, format: "wav"))
            XCTAssertEqual(response.status, 400, name)
            XCTAssertEqual(try refusal(response), ["error": "The audio could not be read", "code": "invalid_audio"], name)
            XCTAssertLessThan(Date().timeIntervalSince(started), 1, name)
        }
        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty })
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertEqual(files(in: rig.computeTmp), [])
    }

    /// A caller that sends what it is told to, a piece at a time, and keeps what the server says.
    private final class Caller: @unchecked Sendable {
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "yap.phone-sync.test-caller")
        private let lock = NSLock()
        private var received = Data()
        private var ended = false

        init(port: UInt16) {
            connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.read()
                case .failed, .cancelled: self?.note(nil, ended: true)
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func note(_ data: Data?, ended: Bool) {
            lock.lock()
            if let data { received.append(data) }
            if ended { self.ended = true }
            lock.unlock()
        }

        private var heard: (text: String, ended: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (String(decoding: received, as: UTF8.self), ended)
        }

        private func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                guard let self else { return }
                let over = complete || error != nil
                self.note(data, ended: over)
                if !over { self.read() }
            }
        }

        /// Returns once the bytes have been handed to the network.
        func send(_ data: Data) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
            }
        }

        /// Everything the server said, once it has hung up (or `timeout` has passed).
        func reply(timeout: TimeInterval = 10) async -> String {
            let deadline = Date().addingTimeInterval(timeout)
            while !heard.ended, Date() < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return heard.text
        }

        func hangUp() {
            connection.cancel()
        }
    }

    func testOnlyOneLargeUploadIsHeldAtATime() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        XCTAssertEqual(PhoneSyncProtocol.maxLargeBodies, 1)
        let transcribe = PhoneSyncComputeRoute.transcribe

        // A hundred seconds of audio: over 4 MB of JSON, twice what any other request may send.
        let json = transcribeBody(pcm([Int16](repeating: 1_000, count: 100 * 16_000)))
        let body = try JSONSerialization.data(withJSONObject: json)
        XCTAssertGreaterThan(body.count, 4 * 1024 * 1024)
        let head = Data(
            "POST \(transcribe) HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
                .utf8)
        XCTAssertEqual(server.heldLargeBodies, 0)

        // The first iPhone is a megabyte into its upload.
        let first = Caller(port: port)
        await first.send(head + body.prefix(1_000_000))
        try await waitFor("the first upload has the room") { server.heldLargeBodies == 1 }

        // A second one is told `busy` from its headers alone: none of its body is read, so the
        // two are never held together.
        let second = Caller(port: port)
        let asked = Date()
        await second.send(head)
        let refused = await second.reply()
        XCTAssertLessThan(Date().timeIntervalSince(asked), 2, "told at once, not when the first one is done")
        XCTAssertTrue(refused.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"), refused)
        XCTAssertTrue(refused.hasSuffix("\r\n\r\n{\"code\":\"busy\",\"error\":\"Server busy\"}"), refused)
        XCTAssertTrue(refused.contains("Connection: close\r\n"), refused)
        XCTAssertEqual(server.heldLargeBodies, 1, "the refusal took no room and gave none back")
        // And a third, and a fourth: however many ask, one is held.
        for _ in 0..<2 {
            let another = Caller(port: port)
            await another.send(head)
            let reply = await another.reply()
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 503 "), reply)
            XCTAssertEqual(server.heldLargeBodies, 1)
        }
        XCTAssertTrue(rig.compute.with { $0.transcribeJobs.isEmpty })

        // Small requests are not in anyone's way while that upload is going on.
        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(ping.status, 200)
        let short = try await http("POST", transcribe, port: port, token: token, json: transcribeBody(oneSecond))
        XCTAssertEqual(short.status, 200)
        XCTAssertEqual(server.heldLargeBodies, 1)

        // The first finishes sending, is answered, and its room is free the moment it closes.
        await first.send(Data(body.dropFirst(1_000_000)))
        let answered = await first.reply()
        XCTAssertTrue(answered.hasPrefix("HTTP/1.1 200 OK\r\n"), String(answered.prefix(200)))
        XCTAssertTrue(answered.contains("\"formattedText\":\"Ship it on Thursday.\""), String(answered.suffix(300)))
        XCTAssertEqual(rig.compute.with { $0.transcribeJobs.last?.samples.count }, 100 * 16_000)
        try await waitFor("the first upload's room came back") { server.heldLargeBodies == 0 }

        // So the next large upload is taken.
        let next = try await http("POST", transcribe, port: port, token: token, json: json)
        XCTAssertEqual(next.status, 200)
        XCTAssertEqual(next.json["audioSeconds"] as? Double, 100)
        try await waitFor("the room came back again") { server.heldLargeBodies == 0 }

        // An iPhone that goes away halfway through its upload gives the room back.
        let quitter = Caller(port: port)
        await quitter.send(head + body.prefix(500_000))
        try await waitFor("the upload has the room") { server.heldLargeBodies == 1 }
        quitter.hangUp()
        try await waitFor("hanging up gave it back") { server.heldLargeBodies == 0 }

        // One that is refused for its answer (the Mac is dictating) gives it back too.
        rig.compute.with { $0.dictating = true }
        let unlucky = try await http("POST", transcribe, port: port, token: token, json: json)
        XCTAssertEqual(unlucky.status, 503)
        XCTAssertEqual(unlucky.json["error"] as? String, "Mac is busy dictating")
        rig.compute.with { $0.dictating = false }
        try await waitFor("a refused request gave it back") { server.heldLargeBodies == 0 }

        // And so does one that stalls until the server gives up on it, or is cut off when
        // iPhone Sync is turned off.
        let (impatient, impatientPort) = try await startServer(rig.engine, requestTimeout: 0.2)
        let staller = Caller(port: impatientPort)
        await staller.send(head + body.prefix(100_000))
        try await waitFor("the upload has the room") { impatient.heldLargeBodies == 1 }
        let timedOut = await staller.reply()
        XCTAssertTrue(timedOut.hasPrefix("HTTP/1.1 408 "), timedOut)
        try await waitFor("timing out gave it back") { impatient.heldLargeBodies == 0 }
        let cutOff = Caller(port: impatientPort)
        await cutOff.send(head + body.prefix(100_000))
        try await waitFor("the upload has the room") { impatient.heldLargeBodies == 1 }
        impatient.stop()
        try await waitFor("stopping the server gave it back") { impatient.heldLargeBodies == 0 }

        let last = try await http("POST", transcribe, port: port, token: token, json: json)
        XCTAssertEqual(last.status, 200, "after all of that, a large upload is still taken")
    }

    func testAnOversizedRequestIsToldWhoMayAskBeforeHowMuchItSent() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let small = PhoneSyncProtocol.maxBodyBytes
        let large = PhoneSyncProtocol.maxComputeBodyBytes
        let transcribe = PhoneSyncComputeRoute.transcribe
        let evil = "https://evil.example"

        func announce(_ path: String, token: String?, origin: String? = nil, length: Int) -> PhoneSyncHTTPAccumulator.Result {
            var accumulator = PhoneSyncHTTPAccumulator(
                bodyLimit: { rig.engine.bodyLimit(for: $0) }, refusal: { rig.engine.refusalBeforeBody(for: $0) })
            let authorization = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
            let from = origin.map { "Origin: \($0)\r\n" } ?? ""
            return accumulator.append(
                Data("POST \(path) HTTP/1.1\r\nHost: x\r\n\(authorization)\(from)Content-Length: \(length)\r\n\r\n".utf8))
        }
        let unauthorized = PhoneSyncHTTPAccumulator.Result.refusal(
            .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"]))
        let forbidden = PhoneSyncHTTPAccumulator.Result.refusal(.error(403, "Forbidden"))
        let over2 = PhoneSyncHTTPAccumulator.Result.failure(status: 413, message: "Request body is larger than 2 MB")
        let over16 = PhoneSyncHTTPAccumulator.Result.failure(status: 413, message: "Request body is larger than 16 MB")

        // Everything only a paired iPhone gets: an oversized request from anyone else hears
        // what it would have heard with a small body, 401, and a web page 403. Neither learns
        // from a 413 that the endpoint is there or how much it takes.
        let paired = [
            "/v1/sync", "/v1/logs", "/v1/paste", "/v1/vibes", PhoneSyncComputeRoute.capabilities, transcribe,
            PhoneSyncComputeRoute.polish, PhoneSyncArtwork.pathPrefix + String(repeating: "a", count: 32),
        ]
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(PhoneSyncComputeRoute.meetingTitle))
        XCTAssertEqual(announce(PhoneSyncComputeRoute.meetingTitle, token: nil, length: large), unauthorized)
        XCTAssertEqual(announce(PhoneSyncComputeRoute.meetingTitle, token: token, origin: evil, length: large), forbidden)
        for path in paired {
            XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(path), path)
            for length in [small + 1, large + 1, 999_999_999] {
                XCTAssertEqual(announce(path, token: nil, length: length), unauthorized, "\(path) \(length)")
                XCTAssertEqual(
                    announce(path, token: PhoneSyncCrypto.makeToken(), length: length), unauthorized, "\(path) forged")
                XCTAssertEqual(announce(path, token: "not-a-token", length: length), unauthorized, path)
                XCTAssertEqual(announce(path, token: token, origin: evil, length: length), forbidden, "\(path) \(length)")
                XCTAssertEqual(
                    announce(path, token: nil, origin: evil, length: length), forbidden,
                    "\(path): a page is told it is a page, and nothing about pairing")
            }
            // The paired iPhone itself is the only one told about the size.
            XCTAssertEqual(announce(path, token: token, length: large + 1), path == transcribe ? over16 : over2, path)
        }
        XCTAssertEqual(announce(transcribe, token: token, length: large), .incomplete, "exactly 16 MB is waited for")
        XCTAssertEqual(announce("/v1/sync", token: token, length: small + 1), over2)

        // What anyone may ask for is still judged by its size, and a page is still a page.
        for path in ["/v1/ping", "/v1/pair", "/v1/nowhere"] {
            XCTAssertFalse(PhoneSyncEngine.needsPairedDevice(path), path)
            XCTAssertEqual(announce(path, token: nil, length: small + 1), over2, path)
            XCTAssertEqual(announce(path, token: nil, origin: evil, length: small + 1), forbidden, path)
        }

        // Within the limit they hear the same, and as soon: from their headers alone, with none
        // of the body waited for. The replies are the very ones the engine gives.
        for length in [0, 1, 1_000_000, small] {
            for path in paired {
                XCTAssertEqual(announce(path, token: nil, length: length), unauthorized, "\(path) \(length)")
                XCTAssertEqual(announce(path, token: token, origin: evil, length: length), forbidden, "\(path) \(length)")
            }
            XCTAssertEqual(announce("/v1/pair", token: nil, origin: evil, length: length), forbidden, "\(length)")
        }
        // The paired iPhone, and anyone asking for what anyone may, are read from as before.
        XCTAssertEqual(announce("/v1/sync", token: token, length: small), .incomplete)
        XCTAssertEqual(announce("/v1/pair", token: nil, length: small), .incomplete)
        let engine401 = await rig.engine.respond(to: try request("POST", "/v1/sync", json: [:]), connection: connection)
        XCTAssertEqual(PhoneSyncHTTPAccumulator.Result.refusal(engine401), unauthorized)
        var fromPage = try request("POST", "/v1/sync", token: token, json: [:])
        fromPage.headers["origin"] = evil
        let engine403 = await rig.engine.respond(to: fromPage, connection: connection)
        XCTAssertEqual(PhoneSyncHTTPAccumulator.Result.refusal(engine403), forbidden)

        // An iPhone that was unpaired is anyone else again.
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        XCTAssertEqual(announce(transcribe, token: token, length: small + 1), unauthorized, "unpaired since")
        XCTAssertEqual(announce("/v1/sync", token: token, length: small + 1), unauthorized)

        // Over the wire.
        let again = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        func send(_ path: String, token: String?, origin: String? = nil, length: Int) async -> String {
            let authorization = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
            let from = origin.map { "Origin: \($0)\r\n" } ?? ""
            return await raw(
                Data("POST \(path) HTTP/1.1\r\nHost: x\r\n\(authorization)\(from)Content-Length: \(length)\r\n\r\n".utf8),
                port: port)
        }
        for path in ["/v1/sync", transcribe, PhoneSyncComputeRoute.polish] {
            let anonymous = await send(path, token: nil, length: large + 1)
            XCTAssertTrue(anonymous.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), "\(path): \(anonymous)")
            XCTAssertTrue(anonymous.contains("WWW-Authenticate: Bearer\r\n"), "\(path): \(anonymous)")
            XCTAssertTrue(anonymous.hasSuffix("{\"error\":\"Unauthorized\"}"), "\(path): \(anonymous)")
            XCTAssertFalse(anonymous.contains("larger than"), "\(path): \(anonymous)")
            let forged = await send(path, token: PhoneSyncCrypto.makeToken(), length: small + 1)
            XCTAssertTrue(forged.hasPrefix("HTTP/1.1 401 "), "\(path): \(forged)")
            let page = await send(path, token: again, origin: evil, length: large + 1)
            XCTAssertTrue(page.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), "\(path): \(page)")
            XCTAssertTrue(page.hasSuffix("{\"error\":\"Forbidden\"}"), "\(path): \(page)")
            XCTAssertFalse(page.contains("larger than"), "\(path): \(page)")
            let anonymousPage = await send(path, token: nil, origin: evil, length: small + 1)
            XCTAssertTrue(anonymousPage.hasPrefix("HTTP/1.1 403 "), "\(path): \(anonymousPage)")
            let iPhone = await send(path, token: again, length: large + 1)
            XCTAssertTrue(iPhone.hasPrefix("HTTP/1.1 413 Content Too Large\r\n"), "\(path): \(iPhone)")
        }
        XCTAssertEqual(server.heldLargeBodies, 0, "none of them was given room")
    }

    func testRefusedStrangersHoldNoneOfThePlacesAPairedIPhoneNeeds() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        let places = YapPhoneSyncServer.maxConnections
        XCTAssertEqual(places, 8)
        XCTAssertLessThanOrEqual(YapPhoneSyncServer.lingerTimeout, 1, "even a paired iPhone is read from only briefly")
        let small = PhoneSyncProtocol.maxBodyBytes
        let large = PhoneSyncProtocol.maxComputeBodyBytes
        let evil = "https://evil.example"

        func head(_ path: String, token: String? = nil, origin: String? = nil, length: Int) -> Data {
            let authorization = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
            let from = origin.map { "Origin: \($0)\r\n" } ?? ""
            return Data("POST \(path) HTTP/1.1\r\nHost: x\r\n\(authorization)\(from)Content-Length: \(length)\r\n\r\n".utf8)
        }

        // Every way of being refused before a body is read, by someone who is not a paired
        // iPhone: no token, a token nobody was given, a web page (even one with a good token),
        // a photo from a stranger, more than anyone may send, and something that is not HTTP.
        let refusals: [(what: String, head: Data, reply: String)] = [
            ("no token", head("/v1/sync", length: large + 1), "HTTP/1.1 401 Unauthorized\r\n"),
            ("a forged token", head(PhoneSyncComputeRoute.transcribe, token: PhoneSyncCrypto.makeToken(), length: large + 1),
             "HTTP/1.1 401 Unauthorized\r\n"),
            ("a web page", head("/v1/sync", origin: evil, length: small + 1), "HTTP/1.1 403 Forbidden\r\n"),
            ("a web page with a paired token", head(PhoneSyncComputeRoute.polish, token: token, origin: evil, length: large + 1),
             "HTTP/1.1 403 Forbidden\r\n"),
            ("a stranger's photo", head(PhoneSyncMedia.path, length: 4 * 1024 * 1024), "HTTP/1.1 401 Unauthorized\r\n"),
            ("a web page's photo", head(PhoneSyncMedia.path, token: token, origin: evil, length: 64), "HTTP/1.1 403 Forbidden\r\n"),
            ("too much for anyone", head("/v1/pair", length: small + 1), "HTTP/1.1 413 Content Too Large\r\n"),
            ("not HTTP", Data("NOT HTTP AT ALL\r\n\r\n".utf8), "HTTP/1.1 400 Bad Request\r\n"),
        ]
        XCTAssertEqual(refusals.count, places)

        // Three times as many of them as there are places, one straight after another. Each
        // announces a body it never sends and none of them hangs up. Were any still being read
        // from, the ninth would find no place left and hear nothing.
        var strangers: [Caller] = []
        for index in 0..<(3 * places) {
            let refusal = refusals[index % refusals.count]
            let stranger = Caller(port: port)
            strangers.append(stranger)
            await stranger.send(refusal.head)
            let reply = await stranger.reply()
            XCTAssertTrue(reply.hasPrefix(refusal.reply), "\(index) \(refusal.what): \(reply)")
            XCTAssertTrue(reply.contains("Connection: close\r\n"), "\(index) \(refusal.what): \(reply)")
        }

        // The paired iPhone is answered straight away, with all of them still connected.
        let payload: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0]
        let synced = try await http("POST", "/v1/sync", port: port, token: token, json: payload)
        XCTAssertEqual(synced.status, 200)
        let ping = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(ping.status, 200)
        try await waitFor("no stranger has a place") { server.openConnections == 0 }
        XCTAssertEqual(server.heldLargeBodies, 0)

        // The same at once: a crowd of them connects together, and the moment each is answered
        // its place is free. However many get in, none is left holding one.
        let crowd = (0..<(3 * places)).map { _ in Caller(port: port) }
        await withTaskGroup(of: Void.self) { group in
            for (index, stranger) in crowd.enumerated() {
                let refusal = refusals[index % refusals.count]
                group.addTask {
                    await stranger.send(refusal.head)
                    let reply = await stranger.reply(timeout: 5)
                    // One that found all eight places taken for that instant hears nothing.
                    XCTAssertTrue(reply.isEmpty || reply.hasPrefix(refusal.reply), "\(refusal.what): \(reply)")
                }
            }
        }
        try await waitFor("the crowd has no place either") { server.openConnections == 0 }
        let after = try await http("POST", "/v1/sync", port: port, token: token, json: payload)
        XCTAssertEqual(after.status, 200)

        // A paired iPhone that announces too much is the one caller still read from, so that
        // its 413 reaches it with its body on the way. And only for a moment: it never hangs
        // up here, and its place comes back by itself.
        let iPhone = Caller(port: port)
        await iPhone.send(head("/v1/sync", token: token, length: small + 1) + Data(repeating: 0x41, count: 256 * 1024))
        let tooMuch = await iPhone.reply()
        XCTAssertTrue(tooMuch.hasPrefix("HTTP/1.1 413 Content Too Large\r\n"), tooMuch)
        XCTAssertTrue(tooMuch.hasSuffix("{\"error\":\"Request body is larger than 2 MB\"}"), tooMuch)
        try await waitFor("the linger ran out") { server.openConnections == 0 }
        // An iPhone that was unpaired is a stranger again, and is not read from.
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        for index in 0..<(2 * places) {
            let unpaired = Caller(port: port)
            strangers.append(unpaired)
            await unpaired.send(head("/v1/sync", token: token, length: small + 1))
            let reply = await unpaired.reply()
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), "\(index): \(reply)")
        }
        let stillThere = try await http("GET", "/v1/ping", port: port)
        XCTAssertEqual(stillThere.status, 200)
        for stranger in strangers + crowd + [iPhone] { stranger.hangUp() }
    }

    func testPingAndCapabilitiesSayWhenThisMacIsBusy() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let good = transcribeBody(oneSecond)

        func pingAvailable() async throws -> Bool? {
            let ping = try object(await rig.engine.respond(to: try request("GET", "/v1/ping"), connection: connection))
            XCTAssertEqual(Set(ping.keys), ["app", "version", "macName", "pairingActive", "computeAvailable"])
            return ping["computeAvailable"] as? Bool
        }
        func capabilities() async throws -> PhoneSyncComputeCapabilities {
            let response = await rig.engine.respond(
                to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection)
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(Set(try object(response).keys), capabilityKeys)
            return try JSONDecoder().decode(PhoneSyncComputeCapabilities.self, from: response.body)
        }

        // Idle.
        var available = try await pingAvailable()
        XCTAssertEqual(available, true)
        var state = try await capabilities()
        XCTAssertEqual(state.busy, false)
        XCTAssertTrue(state.available)

        // Dictating: an iPhone that pings first goes straight to another Mac, or works on the
        // device, rather than send its audio here to hear `busy`.
        rig.compute.with { $0.dictating = true }
        available = try await pingAvailable()
        XCTAssertEqual(available, false)
        state = try await capabilities()
        XCTAssertEqual(state.busy, true)
        XCTAssertTrue(state.enabled, "it is allowed")
        XCTAssertTrue(state.asrReady, "and its model is loaded: busy is the one thing in the way")
        XCTAssertFalse(state.available)
        let syncing = try await sync(rig, token: token, [:])
        XCTAssertEqual(syncing.compute?.busy, true, "a sync says so too")
        XCTAssertEqual(syncing.compute?.available, false)
        let turnedAway = try await transcribe(rig, token: token, good)
        XCTAssertEqual(turnedAway.status, 503, "which is what a request sent anyway would have heard")
        rig.compute.with { $0.dictating = false }
        available = try await pingAvailable()
        XCTAssertEqual(available, true, "and it is live: free again the moment the dictation is over")
        state = try await capabilities()
        XCTAssertEqual(state.busy, false)

        // Working for an iPhone: busy for every other one, whichever kind of job it is.
        rig.compute.with { $0.delay = 0.6 }
        let transcribing = Task { try await self.transcribe(rig, token: token, good) }
        try await waitFor("the recognizer has the job") { rig.compute.with { $0.transcribeJobs.count } == 1 }
        available = try await pingAvailable()
        XCTAssertEqual(available, false)
        state = try await capabilities()
        XCTAssertEqual(state.busy, true)
        XCTAssertFalse(state.available)
        let transcribed = try await transcribing.value
        XCTAssertEqual(transcribed.status, 200)
        available = try await pingAvailable()
        XCTAssertEqual(available, true)

        let polishing = Task { try await self.polish(rig, token: token, ["text": "um ship it on thursday you know"]) }
        try await waitFor("the LLM has the job") { rig.compute.with { $0.polishJobs.count } == 1 }
        available = try await pingAvailable()
        XCTAssertEqual(available, false)
        state = try await capabilities()
        XCTAssertEqual(state.busy, true)
        let polished = try await polishing.value
        XCTAssertEqual(polished.status, 200)
        state = try await capabilities()
        XCTAssertEqual(state.busy, false)
        XCTAssertTrue(state.available)

        // Busy never makes a Mac that is switched off or still loading look any different.
        rig.compute.with { state in
            state.dictating = true
            state.ready = false
        }
        available = try await pingAvailable()
        XCTAssertEqual(available, false)
        rig.compute.with { state in
            state.dictating = false
            state.ready = true
        }
        rig.app.config.phoneSyncComputeEnabled = false
        available = try await pingAvailable()
        XCTAssertEqual(available, false)
        state = try await capabilities()
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(state.busy, false)

        // What a Mac from before this sends still decodes, and counts as not busy.
        let old = try JSONDecoder().decode(
            PhoneSyncComputeCapabilities.self,
            from: Data(#"{"enabled":true,"macName":"Old Mac","macModel":"Apple M1","asrModel":"Parakeet v3","asrReady":true,"formatterReady":true,"repairReady":true,"llmModel":null,"llmRunning":false,"llmInstalled":false,"llmEnabled":false,"supportsAudioFormats":["m4a","wav","pcm16k"]}"#.utf8))
        XCTAssertNil(old.busy)
        XCTAssertTrue(old.available)
    }

    /// Everything `Log.info` wrote to stderr while `body` ran.
    private func capturingLog(_ body: () async throws -> Void) async throws -> String {
        let url = tmp.appendingPathComponent("stderr-\(UUID().uuidString.prefix(6)).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        // What earlier tests logged goes where it belongs, and not in here.
        Log.drain()
        fflush(stderr)
        let saved = dup(STDERR_FILENO)
        let descriptor = open(url.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        dup2(descriptor, STDERR_FILENO)
        close(descriptor)
        defer {
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
        }
        try await body()
        // The log is written in order on one queue, so once this line is there, so is the rest.
        let sentinel = "log-sentinel-\(UUID().uuidString)"
        Log.info(sentinel)
        for _ in 0..<500 {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if text.contains(sentinel) { return text }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the log never caught up")
        return ""
    }

    func testComputeLogsCountsAndTimingsAndNeverAWord() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let raw = "um the quarterly numbers are down eleven percent"
        let formatted = "The quarterly numbers are down eleven percent."
        rig.compute.with { state in
            state.output.rawText = raw
            state.output.formattedText = formatted
            state.polished = "The merger closes on Friday."
        }
        let log = try await capturingLog {
            let transcribed = try await self.transcribe(rig, token: token, self.transcribeBody(self.oneSecond))
            XCTAssertEqual(transcribed.status, 200)
            XCTAssertEqual(try self.object(transcribed)["formattedText"] as? String, formatted)
            let polished = try await self.polish(rig, token: token, ["text": "so the merger closes on friday i think"])
            XCTAssertEqual(polished.status, 200)
            rig.compute.with { $0.dictating = true }
            _ = try await self.transcribe(rig, token: token, self.transcribeBody(self.oneSecond))
            _ = try await self.polish(rig, token: token, ["text": "the merger closes on friday"])
            rig.compute.with { $0.dictating = false }
            struct Secret: LocalizedError {
                var errorDescription: String? { "merger numbers" }
            }
            rig.compute.with { $0.error = Secret() }
            _ = try await self.transcribe(rig, token: token, self.transcribeBody(self.oneSecond))
            _ = try await self.polish(rig, token: token, ["text": "the merger closes on friday"])
        }
        let lines = log.split(separator: "\n").filter { $0.contains("phone sync: compute") }.map(String.init)
        XCTAssertEqual(lines.count, 6, log)
        guard lines.count == 6 else { return }
        XCTAssertTrue(
            lines[0].hasSuffix("phone sync: compute transcribe 1.0s audio → 7 words in "
                + lines[0].components(separatedBy: " words in ").last!), lines[0])
        XCTAssertNotNil(
            lines[0].range(
                of: #"compute transcribe 1\.0s audio → 7 words in \d+ms \(decode=\d+ms, asr=185ms, neural=19ms, polish=190ms\)$"#,
                options: .regularExpression), lines[0])
        XCTAssertNotNil(
            lines[1].range(of: #"compute polish 8 words in \d+ms \(polished\)$"#, options: .regularExpression), lines[1])
        XCTAssertTrue(lines[2].hasSuffix("compute transcribe declined (busy)"), lines[2])
        XCTAssertTrue(lines[3].hasSuffix("compute polish declined (busy)"), lines[3])
        XCTAssertTrue(lines[4].contains("compute transcribe failed ("), lines[4])
        XCTAssertTrue(lines[5].contains("compute polish failed ("), lines[5])
        for word in ["quarterly", "numbers", "eleven", "percent", "merger", "Friday", "friday", "closes"] {
            XCTAssertFalse(log.contains(word), "“\(word)” reached the log")
        }

        // The lines are built from numbers alone, so there is nowhere for a word to go.
        XCTAssertEqual(
            PhoneSyncComputePipeline.transcribeLogLine(
                audioSeconds: 18.4, words: 37, totalMs: 412, decodeMs: 8, asrMs: 185, neuralMs: 19, polishMs: 190),
            "phone sync: compute transcribe 18.4s audio → 37 words in 412ms (decode=8ms, asr=185ms, neural=19ms, polish=190ms)")
        XCTAssertEqual(
            PhoneSyncComputePipeline.polishLogLine(words: 12, ms: 180, polished: false),
            "phone sync: compute polish 12 words in 180ms (unchanged)")
        // And when the LLM's edit is turned down, the rule is logged without the word it tripped on.
        XCTAssertEqual(DictationRewriter.rejectionCode("dropped_number:42"), "dropped_number")
        XCTAssertEqual(DictationRewriter.rejectionCode("unhinted_swap:merger>murder"), "unhinted_swap")
        XCTAssertEqual(DictationRewriter.rejectionCode("negation_flip"), "negation_flip")
    }

    func testAnIPhonesSwitchesTurnGroupsOfFormatterPassesOff() {
        let spoken = "Um, I think we should, uh, ship it today. Let's meet at 5, scratch that, let's meet at 6. Is that okay question mark"
        XCTAssertEqual(Formatter.format(spoken), Formatter.format(spoken, options: .all), "dictation on this Mac is unchanged")
        XCTAssertEqual(Formatter.Options.all, Formatter.Options())

        let everything = Formatter.format(spoken)
        XCTAssertFalse(everything.lowercased().contains("uh"), everything)
        XCTAssertFalse(everything.contains("at 5"), "the take it took back is gone: \(everything)")
        XCTAssertTrue(everything.contains("at 6"), everything)
        XCTAssertFalse(everything.lowercased().contains("question mark"), everything)
        XCTAssertTrue(everything.hasSuffix("?"), everything)

        let keepsFillers = Formatter.format(spoken, options: Formatter.Options(removeFillers: false))
        XCTAssertTrue(keepsFillers.lowercased().contains("uh"), keepsFillers)
        XCTAssertFalse(keepsFillers.contains("at 5"), keepsFillers)
        XCTAssertTrue(keepsFillers.hasSuffix("?"), keepsFillers)

        let keepsRestarts = Formatter.format(spoken, options: Formatter.Options(cleanRestarts: false))
        XCTAssertTrue(keepsRestarts.contains("at 5"), keepsRestarts)
        XCTAssertTrue(keepsRestarts.lowercased().contains("scratch that"), keepsRestarts)
        XCTAssertFalse(keepsRestarts.lowercased().contains("uh"), keepsRestarts)

        let keepsWords = Formatter.format(spoken, options: Formatter.Options(spokenPunctuation: false))
        XCTAssertTrue(keepsWords.lowercased().contains("question mark"), keepsWords)
        XCTAssertFalse(keepsWords.lowercased().contains("uh"), keepsWords)

        XCTAssertEqual(Formatter.tidy("hello there. how are you"), "Hello there. How are you")
        XCTAssertEqual(Formatter.tidy("hello there. how are you", capitalize: false), "hello there. how are you")
        let lower = Formatter.format("okay. we ship today", options: Formatter.Options(capitalizeSentences: false))
        XCTAssertTrue(lower.contains("we ship"), lower)
        XCTAssertTrue(Formatter.format("okay. we ship today").contains("We ship"))

        // The same switches reach the whole text pass. The neural steps delete fillers and
        // drop restarts, so with those two off nothing after the formatter touches them.
        let off = Formatter.Options(
            removeFillers: false, cleanRestarts: false, spokenPunctuation: false, capitalizeSentences: false)
        let literal = Dictation.process(from: spoken, format: true, screen: nil, options: off).text
        XCTAssertTrue(literal.lowercased().contains("uh"), literal)
        XCTAssertTrue(literal.contains("at 5"), literal)
        XCTAssertTrue(literal.lowercased().contains("question mark"), literal)
        XCTAssertEqual(
            Dictation.process(from: spoken, format: true, useFDT: false, screen: nil).text,
            Dictation.process(from: spoken, format: true, useFDT: false, screen: nil, options: .all).text)
    }

    func testThisMacsVocabularyAndReplacementsApplyToAnIPhonesTake() {
        var config = Config()
        config.screenContext = false
        config.vocabulary = ["FluidAudio"]
        config.replacements = ["my address": "12 Lake Road"]
        config.snippets = ["sig": "Raj Kumar, Yap"]
        let profile = FileTranscription(
            config: config, arguments: [], extra: [], loadLearned: { .empty }, loadSpeakers: { [] },
            loadPersonal: { [] })
        XCTAssertEqual(profile.specs.map(\.text).contains("FluidAudio"), true, "listened for in the audio")
        let off = Formatter.Options(removeFillers: false, cleanRestarts: false)
        let formatted = PhoneSyncComputePipeline.format(
            Transcriber.Transcript(text: "check whether Fluid Audio runs and send it to my address"), profile: profile,
            itn: false, options: off)
        XCTAssertTrue(formatted.text.contains("FluidAudio"), formatted.text)
        XCTAssertTrue(formatted.hints.isEmpty)
        // Replacements and snippets go on last, after the LLM, as in a dictation on this Mac.
        XCTAssertTrue(formatted.text.contains("my address"), formatted.text)
        XCTAssertEqual(
            profile.replacements.apply(to: "Send it to my address. sig"), "Send it to 12 Lake Road. Raj Kumar, Yap")
    }

    func testLongTextIsPolishedAPieceAtATimeAndKeepsItsLines() async {
        let sentence = "one two three four five six seven eight nine ten."
        let paragraph = Array(repeating: sentence, count: 70).joined(separator: " ")
        let pieces = PhoneSyncComputePipeline.pieces(of: paragraph, limit: 300)
        XCTAssertEqual(pieces.map { $0.split(separator: " ").count }, [300, 300, 100])
        XCTAssertEqual(pieces.joined(separator: " "), paragraph, "nothing is lost between pieces")
        XCTAssertTrue(pieces.allSatisfy { $0.hasSuffix(".") }, "cut where a sentence ends")
        XCTAssertEqual(PhoneSyncComputePipeline.pieces(of: "short and sweet", limit: 300), ["short and sweet"])
        let unbroken = Array(repeating: "word", count: 25).joined(separator: " ")
        XCTAssertEqual(
            PhoneSyncComputePipeline.pieces(of: unbroken, limit: 10).map { $0.split(separator: " ").count }, [10, 10, 5])
        XCTAssertEqual(PhoneSyncComputePipeline.pieces(of: paragraph, limit: 0), [paragraph])

        let text = "first line here\n\n\(paragraph)\n  \nlast line"
        var asked: [String] = []
        let result = await PhoneSyncComputePipeline.polishLong(text, budget: 60) { piece in
            asked.append(piece)
            return piece.uppercased()
        }
        XCTAssertEqual(asked.count, 5, "two short lines and three pieces of the long one")
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.text, "FIRST LINE HERE\n\n\(paragraph.uppercased())\n  \nLAST LINE")

        let untouched = await PhoneSyncComputePipeline.polishLong(text, budget: 60) { $0 }
        XCTAssertFalse(untouched.changed)
        XCTAssertEqual(untouched.text, text)

        // Out of time: what was not reached comes back as it was sent.
        var calls = 0
        let late = await PhoneSyncComputePipeline.polishLong(text, budget: 0) { piece in
            calls += 1
            return piece.uppercased()
        }
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(late.changed)
        XCTAssertEqual(late.text, text)
    }

    /// The real thing, end to end: `say` speaks a sentence, and it goes through the engine, the
    /// decoder, a real Parakeet and this Mac's formatter. Opt-in, since it loads a speech model:
    /// `YAP_COMPUTE_LIVE=1 swift test --filter testLiveComputeTranscribe`.
    func testLiveComputeTranscribeWithARealSpeechModel() async throws {
        guard ProcessInfo.processInfo.environment["YAP_COMPUTE_LIVE"] == "1" else {
            throw XCTSkip("loads a real speech model; opt in with YAP_COMPUTE_LIVE=1")
        }
        let model = ModelID.v3
        guard model.isCached else { throw XCTSkip("\(model.displayName) is not downloaded on this Mac") }
        let spoken = tmp.appendingPathComponent("spoken.wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = [
            "-o", spoken.path, "--data-format=LEI16@22050",
            "Um, I think we should ship the new build on Thursday. Please send the release notes to the whole team.",
        ]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { throw XCTSkip("say could not speak on this Mac") }
        let audio = try Data(contentsOf: spoken)

        let transcriber = Transcriber(model: model)
        try await transcriber.load()
        var config = Config()
        config.screenContext = false
        config.localPolish = ProcessInfo.processInfo.environment["YAP_COMPUTE_LIVE_POLISH"] == "1"
        config.replacements = ["release notes": "RELEASE-NOTES"]
        let localPolish = config.localPolish
        let live = PhoneSyncComputeHost(
            isReady: { true },
            status: { await PhoneSyncComputePipeline.status(model: model, asrReady: true, localPolish: localPolish) },
            transcribe: { job in
                try await PhoneSyncComputePipeline.transcribe(job, context: PhoneSyncComputePipeline.Context(
                    transcriber: transcriber, config: config, learned: .empty, speakerTerms: [], personalTerms: []))
            },
            polish: { await PhoneSyncComputePipeline.polish($0, localPolish: localPolish) },
            temporaryDirectory: tmp)
        let app = FakeApp()
        let engine = PhoneSyncEngine(
            host: PhoneSyncEngine.Host(
                readConfig: { app.config }, applyConfig: { app.config = $0 },
                historyURL: tmp.appendingPathComponent("live-history.jsonl"), macName: { "Live Mac" }, compute: live),
            devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("live-devices.json")),
            stateURL: tmp.appendingPathComponent("live-state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("live-iphone.log")))
        let code = engine.pairing.begin()
        let paired = await engine.respond(
            to: try request("POST", "/v1/pair", json: ["pin": code.pin, "deviceName": "iPhone", "deviceId": "LIVE"]),
            connection: connection)
        let token = try XCTUnwrap(try object(paired)["token"] as? String)

        let capabilities = try object(await engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection))
        print("live capabilities:", capabilities)
        XCTAssertEqual(capabilities["asrModel"] as? String, "Parakeet v3")

        let response = await engine.respond(
            to: try request(
                "POST", PhoneSyncComputeRoute.transcribe, token: token, json: transcribeBody(audio, format: "wav")),
            connection: connection)
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        let json = try object(response)
        print("live transcribe:", json)
        let rawText = try XCTUnwrap(json["rawText"] as? String)
        let formatted = try XCTUnwrap(json["formattedText"] as? String)
        XCTAssertTrue(rawText.lowercased().contains("thursday"), rawText)
        XCTAssertTrue(formatted.contains("Thursday"), formatted)
        XCTAssertTrue(formatted.contains("RELEASE-NOTES"), "this Mac's replacements applied: \(formatted)")
        XCTAssertFalse(formatted.lowercased().hasPrefix("um"), "the filler is gone: \(formatted)")
        XCTAssertGreaterThan(try XCTUnwrap(json["audioSeconds"] as? Double), 3)
        XCTAssertEqual(files(in: tmp).filter { $0.hasPrefix("yap-compute-") }, [])

        // The same take as raw samples gives the same words.
        let samples = try PhoneSyncAudioDecoder.decode(audio, format: .wav, temporaryDirectory: tmp)
        let asPCM = pcm(samples.map { Int16(max(-1, min(1, $0)) * 32_767) })
        let again = try object(await engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.transcribe, token: token, json: transcribeBody(asPCM)),
            connection: connection))
        print("live transcribe (pcm16k):", again)
        XCTAssertTrue((again["formattedText"] as? String ?? "").contains("Thursday"))

        let polished = try object(await engine.respond(
            to: try request(
                "POST", PhoneSyncComputeRoute.polish, token: token,
                json: ["text": "so um i think we should ship the new build on thursday"]),
            connection: connection))
        print("live polish:", polished)
        XCTAssertEqual(Set(polished.keys), polishKeys)
        if localPolish { await SpeechRewriter.shared.shutdown() }
    }
}
