#if os(macOS)
import Foundation
import XCTest
@testable import YapCore

/// The iPhone's own code against the real `yap server` in Node: its CLI, its pairing at the terminal,
/// its sealing. Only the two model servers behind it are stand-ins. Skipped where there is no Node.
final class YapServerInteropTests: XCTestCase {
    private var server: NodeYapServer!
    private var pins: MemoryPins!
    private var transport: YapPhoneSyncE2EETransport!

    override func setUp() async throws {
        server = try await NodeYapServer()
        pins = MemoryPins()
        transport = YapPhoneSyncE2EETransport(base: YapNetworkTransport(), pins: pins, identity: .thisIPhone)
    }

    override func tearDown() {
        server?.stop()
    }

    private func pair(
        answering: String = "y", key: Data? = nil, sameHere: Bool = true
    ) async throws -> (YapSyncPairResponse, YapPairedMac) {
        let client = YapPeerSyncClient(transport: transport, timeout: 20)
        let terminal = try await server.pair()
        let shown = Shown()
        async let answered: Void = terminal.answer(answering)
        let response = try await client.pair(
            server.endpoint, pin: terminal.code, deviceName: "Raj’s iPhone", deviceId: "test-phone", allowsLegacy: false,
            serverKey: key, confirm: { code in
                shown.code = code
                return sameHere
            })
        try await answered
        XCTAssertEqual(terminal.matchCode, shown.code, "both ends show the same four digits")
        var node = YapPairedMac(macName: response.macName, token: response.token, kind: response.kind)
        node.notePairing(via: server.endpoint, reportedHost: response.host, reportedPort: response.port)
        return (response, node)
    }

    func testPairsAndComputesOverTheSeal() async throws {
        let (response, node) = try await pair()
        XCTAssertEqual(response.kind, .linuxServer)
        XCTAssertEqual(response.macName, "Interop Rig")
        XCTAssertEqual(pins.count, 1, "held to encryption before it is first used")

        let api = YapMacComputeAPI(transport: transport)
        let capabilities = try await api.capabilities(server.endpoint, token: node.token, timeout: 20).get()
        XCTAssertEqual(capabilities.kind, .linuxServer)
        XCTAssertTrue(capabilities.canStream)
        XCTAssertFalse(capabilities.formatterReady)
        XCTAssertEqual(capabilities.supportsRemoteSession, false)
        XCTAssertEqual(YapOffloadAudioFormat.automatic.wireFormat(audioSeconds: 60, capabilities: capabilities), .pcm16k)

        let audio = YapComputeAudio.pcm16([Float](repeating: 0.1, count: 16_000))
        let body = YapComputeTranscribeRequest(requestId: UUID(), format: .pcm16k, audio: audio, settings: YapSettings())
        let read = try await api.transcribe(server.endpoint, token: node.token, request: body, timeout: 20, connectTimeout: 20).get()
        XCTAssertEqual(read.rawText, "so um ship build 42 today")
        XCTAssertEqual(read.formattedText, "So, ship build 42 today.")
        XCTAssertEqual(read.audioSeconds, 1)

        let polished = try await api.polish(
            server.endpoint, token: node.token, request: YapComputePolishRequest(text: "so ship build 42 today — 牛奶"),
            timeout: 20, connectTimeout: 20)
        // The stand-in says the same to everything, and that drops a word: the server keeps the text.
        XCTAssertEqual(try polished.get().polished, false)
        let title = try await api.meetingTitle(
            server.endpoint, token: node.token, request: YapComputeMeetingTitleRequest(transcript: "A: build 42"), timeout: 20, connectTimeout: 20)
        XCTAssertEqual(try title.get().title, "Build 42 Release Plan")
        // Makima's question goes to the same model, by the same walk as a title.
        XCTAssertEqual(capabilities.supportsChat, true)
        var known = node
        known.capabilities = capabilities
        XCTAssertTrue(known.does(.makima))
        let ask = YapComputeChatRequest(messages: [["role": "user", "content": "T1 | build 42"]], maxTokens: 64)
        let walk = YapComputeTextWalk(api: api)
        let answer = await walk.run(
            route: YapComputeRoute(macs: [known]), knownEndpoints: [known.id: server.endpoint], deadline: 20, maySend: { true }
        ) { await api.chat($0, token: $1, request: ask, timeout: $2, connectTimeout: $3) }
        XCTAssertEqual(answer.answer?.content.isEmpty, false)
        XCTAssertEqual(answer.node?.macName, "Interop Rig")
        let shut = await walk.run(
            route: YapComputeRoute(macs: [known]), knownEndpoints: [known.id: server.endpoint], deadline: 20, maySend: { false }
        ) { await api.chat($0, token: $1, request: ask, timeout: $2, connectTimeout: $3) }
        XCTAssertNil(shut.answer, "nothing goes out under Privacy Lock")
    }

    func testStreamsADictation() async throws {
        let (_, node) = try await pair()
        let api = YapRemoteMacAPI(transport: transport)
        let stream = YapThinClientStream(macID: node.id, mode: .dictation, transport: .remoteMac(node, api: api))
        await stream.append([Float](repeating: 0.1, count: 40_000))
        guard case .text(let answer) = await stream.finish(applyPolish: true, within: 20) else { return XCTFail("no text") }
        XCTAssertEqual(answer.rawText, "so um ship build 42 today")
        XCTAssertEqual(answer.polishedText, "So, ship build 42 today.")

        for mode in [YapComputeStreamMode.ambient, .meeting] {
            let refused = YapThinClientStream(macID: node.id, mode: mode, transport: .remoteMac(node, api: api))
            await refused.append([Float](repeating: 0.1, count: 40_000))
            guard case .fallBack(let samples, let failure) = await refused.finish(applyPolish: false, within: 20) else {
                return XCTFail("\(mode) was taken")
            }
            XCTAssertEqual(failure, .disabled)
            XCTAssertEqual(samples.count, 40_000)
        }
    }

    /// Whatever asks it to keep something is told that there is no such thing.
    func testItHasNoRouteForAnythingPersonal() async throws {
        let (_, node) = try await pair()
        for path in ["/v1/sync", "/v1/logs", "/v1/telemetry", "/v1/paste", "/v1/media", "/v1/trace"] {
            let answer = try await transport.send(
                YapHTTPRequest(method: "POST", path: path, headers: ["Authorization": "Bearer \(node.token)"], body: Data(#"{"a":1}"#.utf8)),
                to: server.endpoint, timeout: 20)
            XCTAssertEqual(answer.status, 404, path)
        }
    }

    func testAReplayedRequestIsRefused() async throws {
        let (_, node) = try await pair()
        let wire = Recorder(base: YapNetworkTransport())
        let recorded = YapPhoneSyncE2EETransport(base: wire, pins: pins)
        let api = YapMacComputeAPI(transport: recorded)
        _ = try await api.capabilities(server.endpoint, token: node.token, timeout: 20).get()
        let sent = try XCTUnwrap(wire.last)
        XCTAssertNil(sent.headers["Authorization"]?.range(of: node.token), "the token never goes out")
        let again = try await YapNetworkTransport().send(sent, to: server.endpoint, timeout: 20)
        XCTAssertEqual(again.status, 401)
    }

    func testNobodyIsPairedWithoutAYesOnBothEnds() async throws {
        do {
            _ = try await pair(answering: "n")
            XCTFail("paired without a yes there")
        } catch let error as YapPeerSyncError {
            XCTAssertEqual(error, YapPeerSyncClient.declinedOnMac)
        }
        do {
            _ = try await pair(sameHere: false)
            XCTFail("paired without a yes here")
        } catch let error as YapPeerSyncError {
            XCTAssertEqual(error, YapPeerSyncClient.declinedHere)
        }
        XCTAssertEqual(pins.count, 0)
    }

    func testAQRCodeNamesTheOneServer() async throws {
        let client = YapPeerSyncClient(transport: transport, timeout: 20)
        let terminal = try await server.pair()
        do {
            _ = try await client.pair(
                server.endpoint, pin: terminal.code, deviceName: "x", deviceId: "x", allowsLegacy: false,
                serverKey: Data(repeating: 9, count: 32), confirm: { _ in true })
            XCTFail("paired with another server than the code names")
        } catch let error as YapPeerSyncError {
            XCTAssertEqual(error, .unauthenticatedRefusal)
        }
    }

    func testUnpairingIsHeardThere() async throws {
        let (_, node) = try await pair()
        await YapPeerSyncClient(transport: transport).unpairServer(node)
        let status = try await server.run(["status"])
        XCTAssertTrue(status.contains("No device is paired"), status)
        let gone = await YapMacComputeAPI(transport: transport).capabilities(server.endpoint, token: node.token, timeout: 20)
        XCTAssertEqual(gone, .failure(.badResponse), "refused in the clear, which is not proof of anything")
    }
}

// MARK: - The Real Server

private final class Shown: @unchecked Sendable { var code: String? }

private final class MemoryPins: YapE2EEPinStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: Set<UUID> = []
    var count: Int { lock.withLock { kept.count } }
    func hasPin(_ id: UUID) throws -> Bool { lock.withLock { kept.contains(id) } }
    func savePin(_ id: UUID) throws { lock.withLock { _ = kept.insert(id) } }
}

private final class Recorder: YapSyncTransport, @unchecked Sendable {
    private let base: YapSyncTransport
    private let lock = NSLock()
    private var request: YapHTTPRequest?
    init(base: YapSyncTransport) { self.base = base }
    var last: YapHTTPRequest? { lock.withLock { request } }
    func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
        lock.withLock { self.request = request }
        return try await base.send(request, to: endpoint, timeout: timeout)
    }
}

/// One Node process, and what it has printed so far.
private final class NodeProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var printed = ""

    init(_ node: URL, _ arguments: [String], _ environment: [String: String]) throws {
        process.executableURL = node
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            if text.isEmpty { handle.readabilityHandler = nil }
            self?.lock.withLock { self?.printed += text }
        }
        try process.run()
    }

    var text: String { lock.withLock { printed } }
    var isRunning: Bool { process.isRunning }

    /// What `pattern` captures, once it has been printed.
    func wait(for pattern: String, seconds: TimeInterval = 60) async throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern)
        let end = Date().addingTimeInterval(seconds)
        while true {
            let text = text
            if let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
                return (1..<max(1, match.numberOfRanges)).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
            }
            guard Date() < end, isRunning else {
                throw NSError(domain: "yap server", code: 1, userInfo: [NSLocalizedDescriptionKey: "never printed \(pattern): \(text)"])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func waitForExit() async throws {
        while isRunning { try await Task.sleep(for: .milliseconds(20)) }
    }

    func type(_ line: String) { input.fileHandleForWriting.write(Data("\(line)\n".utf8)) }
    func stop() { if isRunning { process.terminate() } }
}

private final class NodeYapServer: @unchecked Sendable {
    final class Terminal: @unchecked Sendable {
        let code: String
        private(set) var matchCode: String?
        private let process: NodeProcess

        init(code: String, process: NodeProcess) {
            self.code = code
            self.process = process
        }

        func answer(_ word: String) async throws {
            matchCode = try? await process.wait(for: #"show (\d{4})\? \[y/N\]"#).first
            guard matchCode != nil else { return }
            process.type(word)
            try await process.waitForExit()
        }
    }

    let endpoint: YapSyncEndpoint
    private let node: URL
    private let cli: String
    private let environment: [String: String]
    private let home: URL
    private let models: NodeProcess
    private let server: NodeProcess
    private let lock = NSLock()
    private var others: [NodeProcess] = []

    init() async throws {
        let places = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let node = places.map({ URL(fileURLWithPath: $0).appendingPathComponent("node") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("Node is not installed")
        }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        self.node = node
        cli = root.appendingPathComponent("bin/yap.js").path
        guard FileManager.default.fileExists(atPath: cli) else { throw XCTSkip("The CLI is not beside these tests") }
        home = URL(fileURLWithPath: "/tmp/yapsrv-\(UUID().uuidString.prefix(8))")
        models = try NodeProcess(node, [root.appendingPathComponent("lib/server/test/models.mjs").path], ["PATH": "/usr/bin:/bin"])
        let url = try await models.wait(for: #"(http://\S+)"#)[0]
        environment = [
            "PATH": "/usr/bin:/bin", "HOME": home.path, "YAP_SERVER_HOME": home.path, "YAP_SERVER_NAME": "Interop Rig",
            "YAP_SERVER_PORT": "0", "YAP_SERVER_BIND": "127.0.0.1", "YAP_SERVER_LAN_HOST": "127.0.0.1",
            "YAP_ASR_BASE_URL": url, "YAP_ASR_MODEL": "whisper-test", "YAP_LLM_BASE_URL": url, "YAP_LLM_MODEL": "llm-test"
        ]
        server = try NodeProcess(node, [cli, "server", "start"], environment)
        let port = try await server.wait(for: #"listening port=(\d+)"#)[0]
        endpoint = YapSyncEndpoint(host: "127.0.0.1", port: try XCTUnwrap(Int(port)))
    }

    private func start(_ arguments: [String]) throws -> NodeProcess {
        let process = try NodeProcess(node, [cli, "server"] + arguments, environment)
        lock.withLock { others.append(process) }
        return process
    }

    func pair() async throws -> Terminal {
        let process = try start(["pair"])
        let digits = try await process.wait(for: #"Code +(\d{3}) (\d{3})"#)
        return Terminal(code: digits.joined(), process: process)
    }

    func run(_ arguments: [String]) async throws -> String {
        let process = try start(arguments)
        try await process.waitForExit()
        try await Task.sleep(for: .milliseconds(50))
        return process.text
    }

    func stop() {
        for process in lock.withLock({ others }) + [server, models] { process.stop() }
        try? FileManager.default.removeItem(at: home)
    }
}
#endif
