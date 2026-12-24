import Foundation
import XCTest
@testable import yap_helper

/// Linux compute servers from the Mac's end: its own client against the real `yap server` in Node, and
/// what Privacy Lock lets out. Only the model servers behind it are stand-ins.
final class ComputeServersTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = URL(fileURLWithPath: "/tmp/yapsrv-mac-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private static let question = [["role": "user", "content": "Write the plan for build 42 — 牛奶"]]

    func testPairsAsksAndForgetsOverTheSeal() async throws {
        let rig = try await Rig(in: folder)
        defer { rig.stop() }
        let mac = folder.appendingPathComponent("mac")
        let open = Flag(true)
        let servers = ComputeServers()
        servers.open(folder: mac) { open.isOn }
        let address = try XCTUnwrap(ComputeServerAddress("127.0.0.1:\(rig.port)"))

        // A no at the terminal, then one here.
        for (typed, same) in [("n", true), ("y", false)] {
            do {
                try await rig.pairing(typing: typed) { code in try await servers.pair(address, code: code) { _ in same } }
                XCTFail("paired without a yes on both")
            } catch { XCTAssertEqual(error as? ComputeServerFailure, .declined) }
            XCTAssertFalse(servers.hasServer)
        }
        do {
            try await rig.pairing(typing: nil) { _ in try await servers.pair(address, code: "wrong!") { _ in true } }
            XCTFail("paired with a wrong code")
        } catch { XCTAssertEqual(error as? ComputeServerFailure, .wrongCode) }

        let shown = Shown()
        let asked = try await rig.pairing(typing: "y") { code in
            try await servers.pair(address, code: code) { match in
                shown.code = match
                return true
            }
        }
        XCTAssertEqual(asked, shown.code, "both ends show the same four digits")
        XCTAssertTrue(servers.hasServer)
        let file = mac.appendingPathComponent("compute-servers.json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        let answer = await servers.complete(messages: Self.question, maxTokens: 50, temperature: 0, timeout: 20)
        XCTAssertEqual(answer, "So, ship build 42 today.")

        // It is still paired after a restart. Under Privacy Lock nothing is sent, and nothing is asked.
        let again = ComputeServers()
        again.open(folder: mac) { open.isOn }
        open.isOn = false
        let before = rig.log
        let locked = await again.complete(messages: Self.question, maxTokens: 50, temperature: 0, timeout: 20)
        XCTAssertNil(locked)
        XCTAssertEqual(rig.log, before, "not even a hello")
        open.isOn = true
        let unlocked = await again.complete(messages: Self.question, maxTokens: 50, temperature: 0, timeout: 20)
        XCTAssertNotNil(unlocked)

        let id = try XCTUnwrap(JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)).servers.first?.id)
        again.setEnabled(false, id)
        XCTAssertFalse(again.hasServer)
        again.remove(id)
        try await rig.waitUntilNobodyIsPaired()
        XCTAssertFalse(rig.log.contains("牛奶") || rig.log.contains("plan for build"), "the log has none of it")
    }

    private struct Saved: Decodable { var servers: [ComputeServer] }
    private final class Shown: @unchecked Sendable { var code: String? }

    /// The lock comes on while the server thinks: what it says then is not used.
    func testAnAnswerThatComesUnderTheLockIsDropped() async throws {
        let rig = try await Rig(in: folder)
        defer { rig.stop() }
        let client = ComputeServerClient()
        let address = try XCTUnwrap(ComputeServerAddress("127.0.0.1:\(rig.port)"))
        let paired = Box()
        try await rig.pairing(typing: "y") { code in
            paired.server = try await client.pair(
                address, code: code, lasting: PhoneSyncPairV2.PrivateKey(), deviceId: "mac-1", deviceName: "Mac") { _ in true }
        }
        let server = try XCTUnwrap(paired.server)
        XCTAssertEqual(server.name, "Interop Rig")
        let status = try await client.status(of: server)
        XCTAssertEqual(status.llmModel, "llm-test")
        let asked = Counter()
        do {
            _ = try await client.chat(
                Self.question, maxTokens: 10, temperature: 0, on: server, timeout: 20, maySend: { asked.next() <= 2 })
            XCTFail("used under the lock")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(rig.log.contains("POST /v1/compute/chat"))
    }

    /// The first address does not answer, and the lock comes on meanwhile: the next is not even greeted.
    func testNoFurtherAddressIsTriedUnderTheLock() async throws {
        let tried = Tried()
        let client = ComputeServerClient { _, address, _ in
            tried.add(address.host)
            throw ComputeServerFailure.unreachable
        }
        let server = ComputeServer(
            id: "rig", name: "Rig", hosts: ["10.0.0.9", "100.64.0.9"], port: 48391, publicKey: Data(count: 32), token: "t", pairedAt: Date())
        func ask(_ maySend: @escaping @Sendable () -> Bool) async -> Error? {
            do {
                _ = try await client.chat(Self.question, maxTokens: 1, temperature: 0, on: server, timeout: 5, maySend: maySend)
                return nil
            } catch { return error }
        }
        let locked = await ask { tried.hosts.isEmpty }
        XCTAssertTrue(locked is CancellationError)
        XCTAssertEqual(tried.hosts, ["10.0.0.9"])
        let open = await ask { true }
        XCTAssertEqual(open as? ComputeServerFailure, .unreachable)
        XCTAssertEqual(tried.hosts, ["10.0.0.9", "10.0.0.9", "100.64.0.9"])
    }

    private final class Tried: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        var hosts: [String] { lock.withLock { all } }
        func add(_ host: String) { lock.withLock { all.append(host) } }
    }

    private final class Box: @unchecked Sendable { var server: ComputeServer? }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    // MARK: - Privacy Lock

    func testTheLockIsStrictUntilItIsToldOtherwise() throws {
        let config = folder.appendingPathComponent("config.json")
        func maySend(_ text: String?, isLocked: Bool) throws -> Bool {
            try? FileManager.default.removeItem(at: config)
            if let text { try Data(text.utf8).write(to: config) }
            return ComputeServers.maySend(isLocked: isLocked, config: config)
        }
        XCTAssertTrue(try maySend(nil, isLocked: false), "a new install")
        XCTAssertFalse(try maySend(nil, isLocked: true))
        XCTAssertTrue(try maySend("{}", isLocked: false))
        XCTAssertFalse(try maySend("{}", isLocked: true))
        XCTAssertTrue(try maySend(#"{"computeServersWhileLocked":true}"#, isLocked: true))
        for saved in [#"{"computeServersWhileLocked":false}"#, #"{"computeServersWhileLocked":"true"}"#, #"{"computeServersWhileLocked":null}"#] {
            XCTAssertFalse(try maySend(saved, isLocked: true), saved)
        }
        // Damaged: locked, whatever anybody was told.
        for damaged in ["", "{", "[]", #"{"ambientEncryptWithSecureEnclave":"?","computeServersWhileLocked":true}"#] {
            XCTAssertFalse(try maySend(damaged, isLocked: false), damaged)
        }
        // A number is no switch, nor is one that is there twice.
        for unclear in [
            #"{"computeServersWhileLocked":1}"#, #"{"ambientEncryptWithSecureEnclave":0}"#, #"{"ambientEncryptWithSecureEnclave":null}"#,
            #"{"ambientEncryptWithSecureEnclave":true,"ambientEncryptWithSecureEnclave":false}"#
        ] {
            for isLocked in [true, false] { XCTAssertFalse(try maySend(unclear, isLocked: isLocked), unclear) }
        }
        // The Vault is on in what is saved, and the app was not told yet.
        XCTAssertFalse(try maySend(#"{"ambientEncryptWithSecureEnclave":true}"#, isLocked: false))
        XCTAssertTrue(try maySend(#"{"ambientEncryptWithSecureEnclave":true,"computeServersWhileLocked":true}"#, isLocked: false))
        XCTAssertTrue(try maySend(#"{"ambientEncryptWithSecureEnclave":false}"#, isLocked: false))

        // A link, wherever it leads, is not the settings. One that leads nowhere is not a new install.
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: elsewhere)
        XCTAssertFalse(ComputeServers.maySend(isLocked: false, config: config))
        try Data(#"{"computeServersWhileLocked":true}"#.utf8).write(to: elsewhere)
        XCTAssertFalse(ComputeServers.maySend(isLocked: false, config: config))
        XCTAssertFalse(Config().computeServersWhileLocked)
    }

    func testNobodyIsAskedBeforeTheAppSaysHow() async {
        XCTAssertFalse(ComputeServers.shared.hasServer)
        let answer = await ComputeServers().complete(messages: Self.question, maxTokens: 1, temperature: 0, timeout: 1)
        XCTAssertNil(answer)
    }

    /// What an iPhone sends this Mac to be named or summed up stays here. Neither dictation nor Ambient asks.
    func testOnlyThisMacsOwnMeetingsAreSent() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let sources = root.appendingPathComponent("Sources/yap-helper")
        var allowed: [String] = []
        var asking: Set<String> = []
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            allowed += Array(repeating: file.lastPathComponent, count: text.components(separatedBy: "mayAskServer: true").count - 1)
            if text.contains("ComputeServers.shared.complete(") { asking.insert(file.lastPathComponent) }
        }
        XCTAssertEqual(allowed, ["App.swift", "App.swift"])
        XCTAssertEqual(asking, ["MeetingTitleGenerator.swift", "MeetingBriefGenerator.swift"])
    }

    func testReadsAnAddress() {
        XCTAssertEqual(ComputeServerAddress(" 192.168.1.20 "), ComputeServerAddress(host: "192.168.1.20", port: 48391))
        XCTAssertEqual(ComputeServerAddress("rig.local:5000"), ComputeServerAddress(host: "rig.local", port: 5000))
        XCTAssertEqual(ComputeServerAddress("[fd7a::1]:5000"), ComputeServerAddress(host: "fd7a::1", port: 5000))
        XCTAssertEqual(ComputeServerAddress("fd7a::1"), ComputeServerAddress(host: "fd7a::1", port: 48391))
        for bad in ["", "a b", "http://rig", "rig:0", "rig:99999", ":5000", "[::1", "me@rig", "rig\r\nX: y", "rig\u{0}", "rig\u{1B}[2J", "r\u{202E}ig"] {
            XCTAssertNil(ComputeServerAddress(bad), bad)
        }
    }

    /// What a server says of itself ends up in a request's header, so it is held to being an address.
    func testKeepsOnlyRealAddressesOfAServer() {
        XCTAssertEqual(
            ComputeServerAddress.hosts(typed: "rig.local", reported: ["192.168.1.20", "fd7a::1"]), ["rig.local", "192.168.1.20", "fd7a::1"])
        XCTAssertEqual(ComputeServerAddress.hosts(typed: "rig.local", reported: ["rig.local", nil]), ["rig.local"])
        for bad in ["", " ", "a b", "10.0.0.1\r\nX-Evil: 1", "10.0.0.1\n", " 10.0.0.1", "\t10.0.0.1", "10.0.0.1\u{0}", "10.0.0.1:80", "me@rig", "http://rig"] {
            XCTAssertEqual(ComputeServerAddress.hosts(typed: "rig.local", reported: [bad, "100.64.0.9"]), ["rig.local", "100.64.0.9"], bad)
        }
    }

    func testReadsAnAnswerOnlyWhenItIsWhole() {
        func parse(_ text: String) -> ComputeServerClient.Answer? { ComputeServerClient.parse(Data(text.utf8)) }
        XCTAssertEqual(parse("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi")?.body, Data("hi".utf8))
        for bad in ["", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nhi", "HTTP/1.1 200 OK\r\n\r\nhi", "SSH-2.0-x\r\n\r\n", "HTTP/1.1 9 x\r\nContent-Length: 0\r\n\r\n"] {
            XCTAssertNil(parse(bad), bad)
        }
    }
}

// MARK: - The Real Server

/// `yap server` in Node, on loopback, with stand-in models behind it. Skipped where there is no Node.
private final class Rig: @unchecked Sendable {
    private final class Running: @unchecked Sendable {
        let process = Process()
        private let input = Pipe(), output = Pipe()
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
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                self?.lock.withLock { self?.printed += String(decoding: data, as: UTF8.self) }
            }
            try process.run()
        }

        var text: String { lock.withLock { printed } }

        /// What `pattern` captures once it is printed. Nil when the process ends without it.
        func wait(for pattern: String) async throws -> [String]? {
            let regex = try NSRegularExpression(pattern: pattern)
            for _ in 0..<3000 {
                let isRunning = process.isRunning, text = text
                if let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
                    return (1..<max(1, match.numberOfRanges)).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
                }
                guard isRunning else { return nil }
                try await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }

        func type(_ text: String) { input.fileHandleForWriting.write(Data("\(text)\n".utf8)) }
        func stop() { if process.isRunning { process.terminate() } }
    }

    let port: Int
    private let node: URL
    private let cli: String
    private let environment: [String: String]
    private let models: Running
    private let server: Running

    var log: String { server.text }

    init(in folder: URL) async throws {
        let places = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let node = places.map({ URL(fileURLWithPath: $0).appendingPathComponent("node") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { throw XCTSkip("Node is not installed") }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        self.node = node
        cli = root.appendingPathComponent("bin/yap.js").path
        models = try Running(node, [root.appendingPathComponent("lib/server/test/models.mjs").path], ["PATH": "/usr/bin:/bin"])
        guard let url = try await models.wait(for: #"(http://\S+)"#)?.first else { throw XCTSkip("The stand-in models did not start: \(models.text)") }
        environment = [
            "PATH": "/usr/bin:/bin", "HOME": folder.path, "YAP_SERVER_HOME": folder.appendingPathComponent("server").path,
            "YAP_SERVER_NAME": "Interop Rig", "YAP_SERVER_PORT": "0", "YAP_SERVER_BIND": "127.0.0.1",
            "YAP_LLM_BASE_URL": url, "YAP_LLM_MODEL": "llm-test",
        ]
        server = try Running(node, [cli, "server", "start"], environment)
        let line = try await server.wait(for: #"listening port=(\d+)"#)
        port = try XCTUnwrap(line?.first.flatMap(Int.init), server.text)
    }

    /// Runs `yap server pair`, hands its code to `work`, and types `answer` when it asks. Returns the
    /// digits it showed.
    @discardableResult
    func pairing(typing answer: String?, _ work: @escaping @Sendable (_ code: String) async throws -> Void) async throws -> String? {
        let terminal = try Running(node, [cli, "server", "pair"], environment)
        defer { terminal.stop() }
        let digits = try await terminal.wait(for: #"Code +(\d{3}) (\d{3})"#)
        let code = try XCTUnwrap(digits, terminal.text).joined()
        let typist = Task { () -> String? in
            guard let answer, let shown = try await terminal.wait(for: #"show (\d{4})\? \[y/N\]"#)?.first else { return nil }
            terminal.type(answer)
            return shown
        }
        do {
            try await work(code)
        } catch {
            // A no here may come before the server has asked anybody there.
            typist.cancel()
            throw error
        }
        return try await typist.value
    }

    func waitUntilNobodyIsPaired() async throws {
        for _ in 0..<200 {
            let status = try Running(node, [cli, "server", "status"], environment)
            if try await status.wait(for: "No device is paired") != nil { return }
        }
        XCTFail("still paired")
    }

    func stop() {
        server.stop()
        models.stop()
    }
}
