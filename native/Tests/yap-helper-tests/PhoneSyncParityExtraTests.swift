import AVFoundation
import Foundation
import XCTest

@testable import yap_helper

/// The eight parity endpoints an iPhone asks of this Mac, with models of the test's own, and the
/// parts of the live wiring that need no model.
final class PhoneSyncParityExtraTests: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let device = PhoneSyncDevice(deviceId: "phone-1", deviceName: "Test iPhone", tokenHash: "x", pairedAt: 0)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-parity-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
        func change(_ body: (inout Value) -> Void) { lock.lock(); defer { lock.unlock() }; body(&stored) }
    }

    /// Opens once, for whoever waits on it.
    private actor Latch {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private static func little(_ value: Int, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }

    private static func chunk(_ name: String, _ body: Data) -> Data { Data(name.utf8) + little(body.count, 4) + body }

    /// A whole WAV file around `samples`. `tag` 1 is PCM and 3 is float.
    private static func wavFile(
        tag: Int = 1, channels: Int = 1, rate: Int = 16_000, bits: Int = 16, blockAlign: Int? = nil,
        samples: Data = Data(count: 64)
    ) -> Data {
        let align = blockAlign ?? channels * bits / 8
        let format = little(tag, 2) + little(channels, 2) + little(rate, 4) + little(rate * align, 4)
            + little(align, 2) + little(bits, 2)
        return chunk("RIFF", Data("WAVE".utf8) + chunk("fmt ", format) + chunk("data", samples))
    }

    private static func floatWAV(_ samples: [Float], channels: Int = 1, rate: Int = 16_000) -> Data {
        wavFile(tag: 3, channels: channels, rate: rate, bits: 32, samples: samples.reduce(into: Data()) { $0 += little(Int($1.bitPattern), 4) })
    }

    private static func box(_ name: String, _ body: Data) -> Data {
        Data(little(body.count + 8, 4).reversed()) + Data(name.utf8) + body
    }

    private static let ftyp = box("ftyp", Data("M4A ".utf8) + Data(count: 4) + Data("M4A mp42isom".utf8))
    private static let wav = wavFile()
    private static let m4a = ftyp + box("moov", Data(count: 32)) + box("mdat", Data(count: 32))

    private static func png(width: UInt32 = 512, height: UInt32 = 512) -> Data {
        func bytes(_ n: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) } }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]) + Data("IHDR".utf8)
            + Data(bytes(width) + bytes(height)) + Data([8, 6, 0, 0, 0]) + Data(count: 32)
    }

    private static let turns: [[String: Any]] = [
        ["id": "t1", "speaker": "Asha", "start": 0.0, "end": 4.0, "text": "we ship the pay wall friday"],
        ["id": "t2", "speaker": "Ben", "start": 4.0, "end": 9.0, "text": "I will write the notes"],
    ]

    /// A body each endpoint takes.
    private func validBody(_ route: PhoneSyncParityExtraRoute) -> [String: Any] {
        let audio = Self.wav.base64EncodedString()
        switch route {
        case .isolateVoice: return ["format": "wav", "audioBase64": audio, "transcript": "hello word"]
        case .moodRibbon:
            return ["meetingId": "m1", "format": "wav", "audioBase64": audio, "turns": [["start": 0, "end": 4]]]
        case .meetingIntel: return ["meetingId": "m1", "mode": "fullBrief", "turns": Self.turns, "marks": [5.0]]
        case .search: return ["query": "paywall"]
        case .voiceprints: return ["records": [Any]()]
        case .coverArt: return ["kind": "meetingCover", "seed": 7]
        case .fireHook:
            return ["eventID": "e1", "event": "meetingEnded", "metadata": ["timestamp": now.timeIntervalSince1970]]
        case .agentPanels: return ["action": "list"]
        }
    }

    /// Everything works, everything is allowed.
    private func openHost() -> PhoneSyncParityHost {
        var host = PhoneSyncParityHost()
        let now = now
        host.gate = { .open }
        host.now = { now }
        host.log = { _ in }
        host.isolateVoice = { _ in
            PhoneSyncIsolatedVoice(
                audio: Self.m4a, format: .m4a, samples: [0.1, 0.2], audioSeconds: 2, snrBeforeDb: 8, snrAfterDb: 21.5)
        }
        host.transcribe = { _ in "hello world" }
        host.analyzeMood = { _ in
            [PhoneSyncMoodRibbonPoint(offsetSeconds: 2, valence: 0.8, energy: 0.6, dominantTone: .happy)]
        }
        host.intel = PhoneSyncIntelGenerators(
            brief: { _ in
                MeetingBrief(
                    summary: "Shipping Friday.", decisions: ["Ship"], openQuestions: ["Who tests?"],
                    actions: [.init(text: "Write notes", owner: "Ben", due: "Friday")])
            },
            recap: { _ in ["Shipping Friday"] }, title: { _ in "Paywall launch" },
            moments: { $0.marks.map { PhoneSyncIntelMoment(offsetSeconds: $0, note: "Notes") } },
            clean: { turns in
                turns.map { turn in
                    var turn = turn
                    turn.text = turn.text.replacingOccurrences(of: "pay wall", with: "paywall")
                    return turn
                }
            })
        host.search = PhoneSyncArchiveSearchers(
            ambient: { _ in [] }, meetings: { _ in [] }, saved: { _ in [] }, web: { _ in nil })
        host.updateVoiceprints = { _, merge in merge([]) }
        host.renderCover = { _ in Self.png() }
        host.allowedHookEvents = { Set(PhoneSyncHookEvent.allCases) }
        host.fireHook = { _ in PhoneSyncHookCounts(triggered: 1, skipped: 0) }
        host.panels = PhoneSyncAgentPanelSource(
            list: { _ in
                [
                    PhoneSyncAgentPanel(id: "yap-brief", title: "Brief", kind: .builtIn),
                    PhoneSyncAgentPanel(id: "crm", title: "CRM", kind: .agent),
                ]
            },
            run: { run in
                PhoneSyncAgentPanelOutput(
                    panelID: run.panelID, title: "Brief", blocks: [.init(type: "markdown", text: "Done")], updatedAt: 1)
            },
            fetch: { _, id in
                id == "crm"
                    ? PhoneSyncAgentPanelOutput(panelID: id, title: "CRM", blocks: [], updatedAt: 2) : nil
            })
        return host
    }

    private func request(_ route: PhoneSyncParityExtraRoute, _ body: [String: Any]) -> PhoneSyncHTTPRequest {
        PhoneSyncHTTPRequest(
            method: "POST", path: route.rawValue, body: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }

    private func send(
        _ route: PhoneSyncParityExtraRoute, _ body: [String: Any]? = nil, to handler: PhoneSyncParityHandler
    ) async -> PhoneSyncHTTPResponse {
        await handler.respond(to: request(route, body ?? validBody(route)), device: device)
    }

    private func code(_ response: PhoneSyncHTTPResponse) -> String? {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["code"] as? String
    }

    private func decode<Value: Decodable>(_ response: PhoneSyncHTTPResponse, as type: Value.Type = Value.self) throws -> Value {
        XCTAssertEqual(response.status, 200)
        return try JSONDecoder().decode(type, from: response.body)
    }

    private func voice(_ axis: Int, second: Int? = nil, weight: Float = 0) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = 1
        if let second { vector[second] = weight }
        return YapVoiceprintSyncRecord.unit(vector)!
    }

    private func record(
        _ id: String, name: String = "Asha", _ embedding: [Float]? = nil, samples: Int = 1, at: Double = 100,
        version: Int = 1, deleted: Bool = false
    ) -> YapVoiceprintSyncRecord {
        YapVoiceprintSyncRecord(
            id: id, displayName: name, embedding: embedding ?? voice(0), sampleCount: samples, updatedAt: at,
            syncVersion: version, isDeleted: deleted)
    }

    // MARK: Every endpoint

    func testEveryEndpointAnswersAPairedIPhone() async {
        let handler = PhoneSyncParityHandler(host: openHost())
        for route in PhoneSyncParityExtraRoute.allCases {
            let response = await send(route, to: handler)
            XCTAssertEqual(response.status, 200, route.rawValue)
            XCTAssertEqual(response.cacheControl, "no-store")
        }
    }

    func testEveryEndpointRefusesTheUnpairedWebPagesAndOtherMethods() async {
        let handler = PhoneSyncParityHandler(host: openHost())
        for route in PhoneSyncParityExtraRoute.allCases {
            var request = request(route, validBody(route))
            let unpaired = await handler.respond(to: request, device: nil)
            XCTAssertEqual(unpaired.status, 401)
            XCTAssertEqual(unpaired.headers["WWW-Authenticate"], "Bearer")
            request.headers["origin"] = "https://evil.example"
            let page = await handler.respond(to: request, device: device)
            XCTAssertEqual(page.status, 403)
            request.headers = [:]
            request.method = "GET"
            let get = await handler.respond(to: request, device: device)
            XCTAssertEqual(get.status, 405)
        }
        let unknown = await handler.respond(
            to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/compute/other"), device: device)
        XCTAssertEqual(unknown.status, 404)
        XCTAssertFalse(PhoneSyncParityHandler.handles("/v1/sync"))
    }

    func testWhatReadsThisMacIsClosedByVaultAndPrivacyLockAndEverythingByDefault() async {
        XCTAssertEqual(
            PhoneSyncParityExtraRoute.allCases.filter { !$0.worksOnlyOnWhatWasSent },
            [.search, .voiceprints, .fireHook, .agentPanels])
        for route in PhoneSyncParityExtraRoute.allCases {
            let touched = Box(false)
            var host = openHost()
            host.updateVoiceprints = { _, _ in touched.value = true; return [] }
            host.fireHook = { _ in touched.value = true; return PhoneSyncHookCounts() }
            host.search.meetings = { _ in touched.value = true; return [] }
            host.panels.list = { _ in touched.value = true; return [] }
            for (gate, expected) in [
                (PhoneSyncParityGate(computeEnabled: true, vaultLocked: true, privacyLocked: false, hooksPaused: false), "vault_locked"),
                (PhoneSyncParityGate(computeEnabled: true, vaultLocked: false, privacyLocked: true, hooksPaused: false), "privacy_locked"),
            ] {
                host.gate = { gate }
                let response = await send(route, to: PhoneSyncParityHandler(host: host))
                if route.worksOnlyOnWhatWasSent {
                    XCTAssertEqual(response.status, 200, "\(route.rawValue) \(expected)")
                } else {
                    XCTAssertEqual(response.status, 403, route.rawValue)
                    XCTAssertEqual(code(response), expected)
                }
            }
            XCTAssertFalse(touched.value)
            let unwired = await send(route, to: PhoneSyncParityHandler(host: PhoneSyncParityHost()))
            XCTAssertEqual(unwired.status, 403, "closed until the app says otherwise")
        }
    }

    func testComputeAndHookSwitches() async {
        var host = openHost()
        host.gate = { PhoneSyncParityGate(computeEnabled: false, vaultLocked: false, privacyLocked: false, hooksPaused: true) }
        let handler = PhoneSyncParityHandler(host: host)
        for route in PhoneSyncParityExtraRoute.allCases {
            let response = await send(route, to: handler)
            switch route {
            case .voiceprints: XCTAssertEqual(response.status, 200)
            case .fireHook: XCTAssertEqual(code(response), "paused")
            default: XCTAssertEqual(code(response), "disabled", route.rawValue)
            }
        }
    }

    /// Both locks on leaves the iPhone's own work alone, and never the switch that allows it.
    func testTheComputeSwitchStillClosesWorkOnWhatWasSent() async {
        var host = openHost()
        host.gate = {
            PhoneSyncParityGate(computeEnabled: false, vaultLocked: true, privacyLocked: true, hooksPaused: true)
        }
        let handler = PhoneSyncParityHandler(host: host)
        for route in PhoneSyncParityExtraRoute.allCases {
            let response = await send(route, to: handler)
            XCTAssertEqual(code(response), route.worksOnlyOnWhatWasSent ? "disabled" : "vault_locked", route.rawValue)
        }
    }

    func testAVaultThatLocksDuringTheWorkKeepsTheAnswer() async {
        let gate = Box(PhoneSyncParityGate.open)
        var host = openHost()
        host.gate = { gate.value }
        host.search.meetings = { _ in
            gate.change { $0.vaultLocked = true }
            return [.init(
                momentID: "s#1", sessionID: "s", source: .meeting, title: "the secret", snippet: "the secret", timestamp: 60,
                offsetSeconds: 3, score: 0.5)]
        }
        let response = await send(.search, to: PhoneSyncParityHandler(host: host))
        XCTAssertEqual(code(response), "vault_locked")
        XCTAssertFalse(String(decoding: response.body, as: UTF8.self).contains("secret"))

        // The iPhone's own recording is nothing of the vault's, whenever it locks.
        gate.value = .open
        host.isolateVoice = { _ in
            gate.change { $0.vaultLocked = true; $0.privacyLocked = true }
            return PhoneSyncIsolatedVoice(
                audio: Self.m4a, format: .m4a, samples: [0.1], audioSeconds: 1, snrBeforeDb: 1, snrAfterDb: 2)
        }
        let own = await send(.isolateVoice, to: PhoneSyncParityHandler(host: host))
        XCTAssertEqual(own.status, 200)
    }

    func testBodiesOverTheLimitAreRefusedUnread() async {
        let handler = PhoneSyncParityHandler(host: openHost())
        for route in PhoneSyncParityExtraRoute.allCases {
            let body = Data(count: route.maxBodyBytes + 1)
            let response = await handler.respond(
                to: PhoneSyncHTTPRequest(method: "POST", path: route.rawValue, body: body), device: device)
            XCTAssertEqual(response.status, 413, route.rawValue)
        }
    }

    func testBrokenBodiesAreInvalid() async {
        let handler = PhoneSyncParityHandler(host: openHost())
        for route in PhoneSyncParityExtraRoute.allCases {
            let response = await handler.respond(
                to: PhoneSyncHTTPRequest(method: "POST", path: route.rawValue, body: Data("nope".utf8)), device: device)
            XCTAssertEqual(response.status, 400, route.rawValue)
        }
    }

    func testTheLogNeverHoldsAnythingThatWasSent() async {
        let lines = Box<[String]>([])
        var host = openHost()
        host.log = { line in lines.change { $0.append(line) } }
        host.transcribe = { _ in "XSECRET" }
        let handler = PhoneSyncParityHandler(host: host)
        let turn: [String: Any] = ["id": "XSECRET", "speaker": "XSECRET", "start": 0, "end": 1, "text": "XSECRET"]
        let bodies: [PhoneSyncParityExtraRoute: [String: Any]] = [
            .isolateVoice: ["format": "wav", "audioBase64": Self.wav.base64EncodedString(), "transcript": "XSECRET"],
            .meetingIntel: ["meetingId": "XSECRET", "mode": "titleOnly", "title": "XSECRET", "turns": [turn]],
            .search: ["query": "XSECRET"],
            .voiceprints: ["records": [["id": "XSECRET", "displayName": "XSECRET"]]],
            .coverArt: ["kind": "dayCover", "seed": 1, "abstractMotif": "XSECRET"],
            .fireHook: ["eventID": "XSECRET", "event": "XSECRET", "command": "XSECRET"],
            .agentPanels: ["action": "run", "meetingID": "XSECRET", "panelID": "yap-brief", "turns": [turn]],
        ]
        for route in PhoneSyncParityExtraRoute.allCases { _ = await send(route, bodies[route], to: handler) }
        XCTAssertEqual(lines.value.count, PhoneSyncParityExtraRoute.allCases.count)
        XCTAssertFalse(lines.value.joined().contains("XSECRET"))
        let shape = #"^phone sync: [a-z/-]+ \d{3} in \d+ms$"#
        XCTAssertTrue(lines.value.allSatisfy { $0.range(of: shape, options: .regularExpression) != nil })
    }

    // MARK: The wire

    /// What goes over the wire, request and answer, for every endpoint. The same text is in the
    /// tests of the other side: change one and the other has to change with it.
    private static let contract: [(path: String, request: String, answer: String)] = [
        ("/v1/compute/isolate-voice",
         #"{"format":"wav","audioBase64":"<WAV>","transcript":"hello word"}"#,
         #"{"format":"m4a","audioBase64":"<M4A>","cleanedTranscript":"hello world","diff":[{"op":"equal","text":"hello"},{"op":"delete","text":"word"},{"op":"insert","text":"world"}],"audioSeconds":2,"snrBeforeDb":8,"snrAfterDb":21.5,"snrImprovementDb":13.5}"#),
        ("/v1/compute/mood-ribbon",
         #"{"meetingId":"m1","format":"wav","audioBase64":"<WAV>","turns":[{"start":0,"end":4}]}"#,
         #"{"meetingId":"m1","points":[{"offsetSeconds":2,"valence":0.75,"energy":0.5,"dominantTone":"happy"}]}"#),
        ("/v1/compute/meeting-intel",
         #"{"meetingId":"m1","mode":"fullBrief","title":"Sync","startedAt":1800000000,"turns":[{"id":"t1","speaker":"Asha","start":0,"end":4,"text":"the pay wall"}],"marks":[5]}"#,
         #"{"meetingId":"m1","mode":"fullBrief","title":"Paywall launch","summary":"Shipping Friday.","recap":[],"decisions":["Ship"],"openQuestions":["Who tests?"],"actionItems":[{"text":"Write notes","owner":"Ben","due":"Friday"}],"moments":[{"offsetSeconds":5,"note":"Notes"}],"cleanedTurns":[{"id":"t1","text":"the paywall"}]}"#),
        ("/v1/compute/search",
         #"{"query":"moon","scope":"all","from":50,"to":90,"limit":5,"allowWebAnswers":true}"#,
         #"{"hits":[{"momentID":"s#1","sessionID":"s","source":"ambient","title":"Kitchen","snippet":"the moon","timestamp":60,"offsetSeconds":3,"score":0.5}],"webAnswer":{"title":"Moon","passage":"A moon.","url":"https://en.wikipedia.org/wiki/Moon"},"truncated":false}"#),
        ("/v1/sync/voiceprints",
         #"{"records":[{"id":"p","displayName":"Asha","embedding":<VOICE>,"sampleCount":2,"updatedAt":100,"syncVersion":3,"isDeleted":false}]}"#,
         #"{"records":[{"id":"p","displayName":"Asha","embedding":<VOICE>,"sampleCount":2,"updatedAt":100,"syncVersion":3,"isDeleted":false}],"rejected":0,"serverTime":1800000000}"#),
        ("/v1/compute/cover-art",
         #"{"kind":"dayCover","mood":"calm","paletteHint":"teal","abstractMotif":"copper ribbons","seed":7}"#,
         #"{"kind":"dayCover","pngBase64":"<PNG>","width":512,"height":512,"seed":7,"savedToPhotos":false}"#),
        ("/v1/remote/hooks/fire",
         #"{"eventID":"e1","event":"momentMarked","metadata":{"momentID":"m1","timestamp":1800000000,"mediaKind":"audio"}}"#,
         #"{"eventID":"e1","triggeredCount":1,"skippedCount":0,"duplicate":false}"#),
        ("/v1/remote/agent-panels",
         #"{"action":"run","meetingID":"m1","panelID":"yap-brief","turns":[{"id":"t1","speaker":"Asha","start":0,"end":4,"text":"the pay wall"}]}"#,
         #"{"panels":[{"id":"yap-brief","title":"Brief","kind":"builtIn","isRunning":false},{"id":"crm","title":"CRM","kind":"agent","isRunning":false}],"output":{"panelID":"yap-brief","title":"Brief","blocks":[{"type":"markdown","text":"Done","items":[]}],"updatedAt":1}}"#),
    ]

    private static func filled(_ json: String) -> Data {
        let voice = "[1" + String(repeating: ",0", count: 255) + "]"
        return Data(json.replacingOccurrences(of: "<WAV>", with: wav.base64EncodedString())
            .replacingOccurrences(of: "<M4A>", with: m4a.base64EncodedString())
            .replacingOccurrences(of: "<PNG>", with: png().base64EncodedString())
            .replacingOccurrences(of: "<VOICE>", with: voice).utf8)
    }

    /// JSON without what is different every time.
    private static func comparable(_ data: Data) -> NSDictionary? {
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        object["requestId"] = nil
        object["elapsedMs"] = nil
        return object as NSDictionary
    }

    func testAnIPhonesRequestsAreReadAndItReadsTheAnswers() async {
        var host = openHost()
        host.analyzeMood = { _ in [.init(offsetSeconds: 2, valence: 0.75, energy: 0.5, dominantTone: .happy)] }
        host.search.ambient = { _ in
            [.init(
                momentID: "s#1", sessionID: "s", source: .ambient, title: "Kitchen", snippet: "the moon", timestamp: 60,
                offsetSeconds: 3, score: 0.5)]
        }
        host.search.web = { _ in .init(title: "Moon", passage: "A moon.", url: "https://en.wikipedia.org/wiki/Moon") }
        let handler = PhoneSyncParityHandler(host: host)
        XCTAssertEqual(Set(Self.contract.map(\.path)), Set(PhoneSyncParityExtraRoute.allCases.map(\.rawValue)))
        for known in Self.contract {
            let response = await handler.respond(
                to: PhoneSyncHTTPRequest(method: "POST", path: known.path, body: Self.filled(known.request)), device: device)
            XCTAssertEqual(response.status, 200, known.path)
            XCTAssertEqual(Self.comparable(response.body), Self.comparable(Self.filled(known.answer)), known.path)
        }
    }

    // MARK: The slot

    func testADictationOnThisMacComesFirst() async {
        var host = openHost()
        host.isDictating = { true }
        let handler = PhoneSyncParityHandler(host: host)
        for route in [PhoneSyncParityExtraRoute.isolateVoice, .moodRibbon, .meetingIntel, .coverArt] {
            let response = await send(route, to: handler)
            XCTAssertEqual(code(response), "busy", route.rawValue)
        }
        XCTAssertTrue(handler.jobs.isIdle)
    }

    func testOneJobAtATimeAndADictationStopsIt() async {
        let entered = Latch()
        var host = openHost()
        host.isolateVoice = { _ in
            await entered.open()
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw PhoneSyncParityFailure.unavailable
        }
        let handler = PhoneSyncParityHandler(host: host)
        async let first = send(.isolateVoice, to: handler)
        await entered.wait()
        let second = await send(.meetingIntel, to: handler)
        XCTAssertEqual(code(second), "busy")
        XCTAssertEqual(handler.jobs.cancelAll(), 1)
        let stopped = await first
        XCTAssertEqual(code(stopped), "busy")
        XCTAssertTrue(handler.jobs.isIdle)
    }

    // MARK: Voice isolation

    func testIsolationReturnsAudioDiffAndImprovement() async throws {
        let answer: PhoneSyncIsolateVoiceResponse = try decode(
            await send(.isolateVoice, to: PhoneSyncParityHandler(host: openHost())))
        XCTAssertEqual(Data(base64Encoded: answer.audioBase64), Self.m4a)
        XCTAssertEqual(answer.cleanedTranscript, "hello world")
        XCTAssertEqual(answer.diff, [.init(op: .equal, text: "hello"), .init(op: .delete, text: "word"), .init(op: .insert, text: "world")])
        XCTAssertEqual(answer.snrImprovementDb, 13.5)
    }

    func testWithNoTranscriptToCompareNoRecognizerIsAsked() async throws {
        let asked = Box(0)
        var host = openHost()
        host.transcribe = { _ in
            asked.change { $0 += 1 }
            throw PhoneSyncParityFailure.unavailable
        }
        let handler = PhoneSyncParityHandler(host: host)
        let body = ["format": "wav", "audioBase64": Self.wav.base64EncodedString()]
        let answer: PhoneSyncIsolateVoiceResponse = try decode(await send(.isolateVoice, body, to: handler))
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(Data(base64Encoded: answer.audioBase64), Self.m4a)
        XCTAssertEqual(answer.cleanedTranscript, "", "there all the same: every iPhone reads the key")
        XCTAssertEqual(answer.diff, [])
        XCTAssertEqual(answer.snrImprovementDb, 13.5)

        let compared = await send(.isolateVoice, to: handler)
        XCTAssertEqual(code(compared), "unavailable", "one that sent its transcript is told it could not be compared")
        XCTAssertEqual(asked.value, 1)
    }

    /// Eight kilohertz and eight bits keep a long recording small.
    private static func silence(seconds: Int) throws -> PhoneSyncParityAudio {
        let file = wavFile(rate: 8_000, bits: 8, samples: Data(repeating: 0x80, count: seconds * 8_000))
        return try PhoneSyncParityAudio(format: "wav", base64: file.base64EncodedString())
    }

    func testAMeetingLongerThanADictationMayBeHasItsVoicesIsolated() async throws {
        XCTAssertEqual(PhoneSyncParityLive.maxMeetingSeconds, 3_600)
        // Ten minutes and a second is more than a dictation may be. It is read, and gets as far as
        // the model, which may not be on this Mac.
        let meeting = try Self.silence(seconds: 601)
        XCTAssertThrowsError(try PhoneSyncParityLive.samples(of: meeting)) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooLong)
        }
        XCTAssertEqual(
            Double(try PhoneSyncParityLive.samples(of: meeting, maxSeconds: PhoneSyncParityLive.maxMeetingSeconds).count),
            601 * 16_000, accuracy: 1_600)
        if !MeetingVoiceIsolator.isModelCached {
            do {
                _ = try await PhoneSyncParityLive.isolate(meeting)
                XCTFail("there is no model")
            } catch {
                XCTAssertEqual(error as? PhoneSyncParityFailure, .unavailable)
            }
        }
    }

    func testARecordingOverAnHourIsTooLongAndNotTooLarge() async throws {
        // As an iPhone records one: compressed, and far under 25 MB.
        let file = root.appendingPathComponent("long.m4a")
        XCTAssertTrue(MeetingStorageTier.writeCompactAAC(
            samples16k: [Float](repeating: 0, count: 3_602 * 16_000), to: file))
        let meeting = try PhoneSyncParityAudio(format: "m4a", base64: Data(contentsOf: file).base64EncodedString())
        var host = openHost()
        host.isolateVoice = { _ in try await PhoneSyncParityLive.isolate(meeting) }
        host.analyzeMood = { try await PhoneSyncParityLive.mood(.init(audio: meeting, turns: $0.turns)) }
        let handler = PhoneSyncParityHandler(host: host)
        for route in [PhoneSyncParityExtraRoute.isolateVoice, .moodRibbon] {
            let response = await send(route, to: handler)
            XCTAssertEqual(response.status, 413, route.rawValue)
            XCTAssertEqual(code(response), "too_long", route.rawValue)
        }
        XCTAssertEqual(code(PhoneSyncParityFailure.tooLarge.response), "too_large")
    }

    func testAudioMustBeWhatItSaysAndWithinItsLimit() {
        XCTAssertNoThrow(try PhoneSyncParityAudio(format: "m4a", base64: Self.m4a.base64EncodedString()))
        XCTAssertThrowsError(try PhoneSyncParityAudio(format: "m4a", base64: Self.wav.base64EncodedString()))
        XCTAssertThrowsError(try PhoneSyncParityAudio(format: "mp3", base64: Self.wav.base64EncodedString()))
        XCTAssertThrowsError(try PhoneSyncParityAudio(format: "wav", base64: "%%%"))
        let long = String(repeating: "A", count: PhoneSyncParityAudio.maxBase64Length + 4)
        XCTAssertThrowsError(try PhoneSyncParityAudio(format: "wav", base64: long)) {
            XCTAssertEqual($0 as? PhoneSyncParityFailure, .tooLarge)
        }
    }

    private func isAudio(_ data: Data, _ format: String) -> Bool {
        (try? PhoneSyncParityAudio(format: format, base64: data.base64EncodedString())) != nil
    }

    /// The iPhone's tests hold the same files.
    func testOnlyAWholeWAVIsAWAV() {
        for good in [
            Self.wavFile(), Self.wavFile(channels: 2, rate: 48_000, bits: 24, samples: Data(count: 60)), Self.wavFile(bits: 8),
            Self.wavFile(channels: 8, rate: 192_000, bits: 32), Self.wavFile(rate: 8_000),
            Self.floatWAV([0, 0.5, -1, .leastNonzeroMagnitude]),
        ] {
            XCTAssertTrue(isAudio(good, "wav"))
        }
        let format = Self.wavFile().subdata(in: 20..<36)
        XCTAssertTrue(isAudio(Self.chunk(
            "RIFF", Data("WAVE".utf8) + Self.chunk("JUNK", Data(count: 3)) + Data(count: 1) + Self.chunk("fmt ", format)
                + Self.chunk("data", Data(count: 4))), "wav"))

        var bad: [(String, Data)] = [
            ("a 12-byte stub", Data("RIFF".utf8) + Data([4, 0, 0, 0]) + Data("WAVE".utf8)),
            ("a stub and zeros", Data("RIFF".utf8) + Data(count: 4) + Data("WAVE".utf8) + Data(count: 64)),
            ("only a header", Data(Self.wavFile().prefix(44))), ("cut short", Self.wavFile().dropLast()),
            ("no samples", Self.wavFile(samples: Data())),
            ("no format", Self.chunk("RIFF", Data("WAVE".utf8) + Self.chunk("data", Data(count: 64)))),
            ("no data", Self.chunk("RIFF", Data("WAVE".utf8) + Self.chunk("fmt ", format) + Self.chunk("JUNK", Data(count: 64)))),
            ("no channels", Self.wavFile(channels: 0, blockAlign: 2)), ("no block", Self.wavFile(blockAlign: 0)),
            ("nine channels", Self.wavFile(channels: 9, samples: Data(count: 36))),
            ("12 bits", Self.wavFile(bits: 12, blockAlign: 2)), ("16-bit float", Self.wavFile(tag: 3)),
            ("a wrong block", Self.wavFile(blockAlign: 4)), ("ADPCM", Self.wavFile(tag: 2)),
            ("extensible without its extension", Self.wavFile(tag: 0xFFFE)),
        ]
        for rate in [0, 1, 7_999, 192_001, 4_000_000_000] { bad.append(("\(rate) Hz", Self.wavFile(rate: rate))) }
        for poison in [Float.nan, .infinity, -.infinity] { bad.append(("\(poison)", Self.floatWAV([0, 0.5, poison]))) }
        for (name, data) in bad { XCTAssertFalse(isAudio(data, "wav"), name) }
        for length in 0..<Self.wav.count { XCTAssertFalse(isAudio(Self.wav.prefix(length), "wav"), "\(length) bytes") }
    }

    func testAWAVEndsWithAWholeFrame() {
        for (channels, bits, bytes) in [(2, 16, 6), (1, 16, 1), (1, 16, 5), (2, 24, 64), (2, 32, 12), (8, 32, 65), (1, 24, 4)] {
            let file = Self.wavFile(channels: channels, bits: bits, samples: Data(count: bytes))
            XCTAssertFalse(isAudio(file, "wav"), "\(bytes) bytes of \(channels) x \(bits) bits")
            let whole = Self.wavFile(channels: channels, bits: bits, samples: Data(count: channels * bits / 8 * 3))
            XCTAssertTrue(isAudio(whole, "wav"))
        }
        XCTAssertFalse(isAudio(Self.wavFile(tag: 3, channels: 2, bits: 32, samples: Data(count: 12)), "wav"))
    }

    func testTheIPhoneChecksAudioByTheSameRules() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repo = tests.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func rules(_ path: String, _ prefix: String) throws -> String {
            let source = try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
            let start = try XCTUnwrap(source.range(of: "enum \(prefix)Container {")).lowerBound
            let end = try XCTUnwrap(source.range(of: "\n}\n", range: start..<source.endIndex)).upperBound
            return source[start..<end].replacingOccurrences(of: prefix, with: "")
        }
        XCTAssertEqual(
            try rules("native/Sources/yap-helper/PhoneSyncParityExtra/PhoneSyncParityVoice.swift", "PhoneSyncParity"),
            try rules("ios/YapCore/Sources/YapCore/MacParityExtra/YapMacParityVoice.swift", "YapParity"))
    }

    func testOnlyAWholeMPEG4FileIsAnM4A() {
        let moov = Self.box("moov", Data(count: 32)), mdat = Self.box("mdat", Data(count: 32))
        let wide = Data([0, 0, 0, 1]) + Data("mdat".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 20]) + Data(count: 4)
        for good in [Self.m4a, Self.ftyp + Self.box("free", Data()) + mdat + moov, Self.ftyp + moov + wide] {
            XCTAssertTrue(isAudio(good, "m4a"))
        }
        let bad: [(String, Data)] = [
            ("a 12-byte stub", Data([0, 0, 0, 12]) + Data("ftypM4A ".utf8)),
            ("a stub and zeros", Data([0, 0, 0, 32]) + Data("ftypM4A ".utf8) + Data(count: 64)),
            ("ftyp alone", Self.ftyp), ("no moov", Self.ftyp + mdat), ("no mdat", Self.ftyp + moov),
            ("nothing in mdat", Self.ftyp + moov + Self.box("mdat", Data())), ("no ftyp", moov + mdat),
            ("ftyp not first", moov + Self.ftyp + mdat), ("cut short", Self.m4a.dropLast()),
            ("a picture", Self.box("ftyp", Data("heic".utf8) + Data(count: 4) + Data("mif1".utf8)) + moov + mdat),
            ("a box of no size", Self.ftyp + moov + mdat + Data(count: 8)),
            ("a box past the end", Self.ftyp + moov + mdat + Data([0xFF, 0xFF, 0xFF, 0xFF]) + Data("free".utf8)),
            ("a 64-bit size past the end", Self.ftyp + moov + Data([0, 0, 0, 1]) + Data("mdat".utf8) + Data(repeating: 0xFF, count: 12)),
        ]
        for (name, data) in bad { XCTAssertFalse(isAudio(data, "m4a"), name) }
        for length in 0..<Self.m4a.count { XCTAssertFalse(isAudio(Self.m4a.prefix(length), "m4a"), "\(length) bytes") }
    }

    /// Files as AVFoundation writes them, and as this Mac writes the voices it isolated.
    func testRealRecordingsPass() throws {
        for (name, isFloat, channels) in [("wav", false, 1), ("wav", true, 1), ("wav", false, 2), ("wav", true, 2), ("m4a", false, 1)] {
            let url = root.appendingPathComponent("real-\(isFloat)-\(channels).\(name)")
            var settings: [String: Any] = [AVSampleRateKey: 16_000, AVNumberOfChannelsKey: channels]
            if name == "m4a" {
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            } else {
                settings[AVFormatIDKey] = kAudioFormatLinearPCM
                settings[AVLinearPCMBitDepthKey] = isFloat ? 32 : 16
                settings[AVLinearPCMIsFloatKey] = isFloat
            }
            do {
                let file = try AVAudioFile(forWriting: url, settings: settings)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_001))
                buffer.frameLength = 16_001
                for channel in 0..<channels {
                    for index in 0..<16_001 { buffer.floatChannelData?[channel][index] = 0.2 * sinf(Float(index) * 0.1) }
                }
                try file.write(from: buffer)
            }
            let data = try Data(contentsOf: url)
            XCTAssertTrue(isAudio(data, name), url.lastPathComponent)
            let audio = try PhoneSyncParityAudio(format: name, base64: data.base64EncodedString())
            XCTAssertGreaterThan(try PhoneSyncParityLive.samples(of: audio).count, 15_000)
        }
        let voices = root.appendingPathComponent("voices.m4a")
        XCTAssertTrue(MeetingStorageTier.writeCompactAAC(
            samples16k: (0..<16_000).map { 0.2 * sinf(Float($0) * 0.1) }, to: voices))
        XCTAssertTrue(isAudio(try Data(contentsOf: voices), "m4a"))
    }

    func testBrokenAudioIsNeitherTakenNorSent() async {
        let broken: [(PhoneSyncParityAudio.Format, Data)] = [
            (.wav, Data("RIFF".utf8) + Data([4, 0, 0, 0]) + Data("WAVE".utf8)), (.wav, Self.floatWAV([0, .nan])),
            (.wav, Self.wavFile(rate: 1)), (.wav, Self.wavFile(channels: 2, samples: Data(count: 6))),
            (.m4a, Data([0, 0, 0, 12]) + Data("ftypM4A ".utf8)), (.m4a, Self.ftyp),
        ]
        for (format, data) in broken {
            let asked = Box(0)
            var host = openHost()
            host.isolateVoice = { _ in
                asked.change { $0 += 1 }
                return PhoneSyncIsolatedVoice(
                    audio: data, format: format, samples: [0.1], audioSeconds: 1, snrBeforeDb: 1, snrAfterDb: 2)
            }
            host.analyzeMood = { _ in asked.change { $0 += 1 }; return [] }
            let handler = PhoneSyncParityHandler(host: host)
            for route in [PhoneSyncParityExtraRoute.isolateVoice, .moodRibbon] {
                var body = validBody(route)
                body["format"] = format.rawValue
                body["audioBase64"] = data.base64EncodedString()
                let taken = await send(route, body, to: handler)
                XCTAssertEqual(taken.status, 400, "\(route) \(format) \(data.count)")
            }
            XCTAssertEqual(asked.value, 0, "no model is given a broken file")
            let sent = await send(.isolateVoice, to: handler)
            XCTAssertEqual(code(sent), "unavailable", "\(format) \(data.count)")
        }
    }

    func testSamplesThatAreNotNumbersNeverReachAModel() async throws {
        var host = openHost()
        let asked = Box(0)
        host.isolateVoice = { audio in
            let voice = try await PhoneSyncParityLive.isolate(audio)
            asked.change { $0 += 1 }
            return voice
        }
        host.analyzeMood = { job in
            let points = try await PhoneSyncParityLive.mood(job)
            asked.change { $0 += 1 }
            return points
        }
        let handler = PhoneSyncParityHandler(host: host)
        let tone = (0..<16_000).map { 0.2 * sinf(Float($0) * 0.1) }
        let clean = try PhoneSyncParityAudio(format: "wav", base64: Self.floatWAV(tone).base64EncodedString())
        XCTAssertEqual(try PhoneSyncParityLive.samples(of: clean).count, 16_000, "a float file is fine as such")
        for poison in [Float.nan, .infinity, -.infinity] {
            for place in [0, 8_000, 15_999] {
                var samples = tone
                samples[place] = poison
                let base64 = Self.floatWAV(samples).base64EncodedString()
                var audio = clean
                audio.data = Self.floatWAV(samples)
                XCTAssertThrowsError(try PhoneSyncParityLive.samples(of: audio), "\(poison) at \(place)") {
                    XCTAssertEqual(PhoneSyncParityFailure($0), .invalid)
                }
                for route in [PhoneSyncParityExtraRoute.isolateVoice, .moodRibbon] {
                    var body = validBody(route)
                    body["audioBase64"] = base64
                    let response = await send(route, body, to: handler)
                    XCTAssertEqual(response.status, 400, "\(route) \(poison) at \(place)")
                    XCTAssertEqual(code(response), "invalid")
                }
            }
        }
        XCTAssertEqual(asked.value, 0)

        // Nor when the file is resampled, or only one of its two sides is poisoned.
        for (channels, rate) in [(1, 44_100), (2, 16_000), (2, 48_000), (1, 8_000)] {
            let whole = [Float](repeating: 0.1, count: rate * channels)
            for poison in [nil, Float.nan, .infinity] {
                var samples = whole
                if let poison { samples[samples.count / 2 + channels - 1] = poison }
                let file = Self.floatWAV(samples, channels: channels, rate: rate)
                var audio = clean
                audio.data = file
                if poison == nil {
                    XCTAssertNoThrow(try PhoneSyncParityLive.samples(of: audio))
                } else {
                    XCTAssertThrowsError(
                        try PhoneSyncParityLive.samples(of: audio), "\(String(describing: poison)), \(channels) at \(rate) Hz")
                }
            }
        }
    }

    func testDiffPutsBothTranscriptsBackTogether() {
        let old = "so we we ship the pay wall on friday", new = "we ship the paywall on friday then"
        let diff = PhoneSyncVoiceIsolation.diff(from: old, to: new)
        XCTAssertEqual(diff.filter { $0.op != .insert }.map(\.text).joined(separator: " "), old)
        XCTAssertEqual(diff.filter { $0.op != .delete }.map(\.text).joined(separator: " "), new)
        XCTAssertEqual(PhoneSyncVoiceIsolation.diff(from: "", to: ""), [])
        let a = (0..<2_500).map { "a\($0)" }.joined(separator: " "), b = (0..<2_500).map { "b\($0)" }.joined(separator: " ")
        XCTAssertEqual(PhoneSyncVoiceIsolation.diff(from: a, to: b).map(\.op), [.delete, .insert])
    }

    func testEstimatedSNRRisesWhenTheNoiseGoes() {
        func take(noise: Float) -> [Float] {
            (0..<48_000).map { index -> Float in
                let time = Float(index)
                let speech: Float = (index / 8_000) % 2 == 0 ? 0.2 * sinf(time * 0.1) : 0
                return speech + noise * sinf(time * 1.7)
            }
        }
        let noisy = PhoneSyncVoiceIsolation.estimatedSNR(take(noise: 0.05))
        let clean = PhoneSyncVoiceIsolation.estimatedSNR(take(noise: 0.002))
        XCTAssertGreaterThan(clean, noisy + 10)
        XCTAssertEqual(PhoneSyncVoiceIsolation.estimatedSNR([]), 0)
        XCTAssertEqual(PhoneSyncVoiceIsolation.decibels(.nan), 0)
        XCTAssertEqual(PhoneSyncVoiceIsolation.decibels(.infinity), 0)
    }

    // MARK: Mood ribbon

    func testMoodPointsAreClampedSortedAndReal() {
        func point(_ t: Double, _ v: Double = 0.5, _ e: Double = 0.5) -> PhoneSyncMoodRibbonPoint {
            .init(offsetSeconds: t, valence: v, energy: e, dominantTone: .neutral)
        }
        let curve = PhoneSyncMoodRibbon.normalized([
            point(9, 3, -1), point(.nan), point(1), point(4, .infinity), point(5, 0.5, .nan), point(-2), point(1, 0.9),
        ])
        XCTAssertEqual(curve, [point(1), point(9, 1, 0)])
        let long = PhoneSyncMoodRibbon.normalized((0..<5_000).map { point(Double($0)) })
        XCTAssertEqual(long.count, PhoneSyncMoodRibbon.maxPoints)
        XCTAssertEqual(long.last?.offsetSeconds, 4_999)
        for tone in MeetingEmotion.allCases {
            let p = PhoneSyncMoodRibbon.point(at: 0, tone: tone, confidence: 7, loudness: 9)
            XCTAssertTrue((0...1).contains(p.valence) && (0...1).contains(p.energy))
        }
    }

    func testMoodRibbonRefusesTurnsThatAreNotTurns() async {
        let handler = PhoneSyncParityHandler(host: openHost())
        var body = validBody(.moodRibbon)
        for turns in [[], [["start": 4, "end": 4]], [["start": -1, "end": 4]]] as [[[String: Any]]] {
            body["turns"] = turns
            let response = await send(.moodRibbon, body, to: handler)
            XCTAssertEqual(response.status, 400)
        }
        // One bad turn among good ones costs the whole request. The iPhone's tests hold the same.
        for bad in [(-1.0, 4.0), (5, 4), (4, 4), (0, 86_401)] {
            body["turns"] = [["start": 0, "end": 1], ["start": bad.0, "end": bad.1], ["start": 6, "end": 7]]
            let response = await send(.moodRibbon, body, to: handler)
            XCTAssertEqual(response.status, 400, "\(bad)")
        }
        body = validBody(.moodRibbon)
        body["meetingId"] = "../m1"
        let response = await send(.moodRibbon, body, to: handler)
        XCTAssertEqual(response.status, 400)
    }

    // MARK: Meeting intelligence

    func testFullBriefHasEveryPart() async throws {
        let answer: PhoneSyncMeetingIntelResponse = try decode(
            await send(.meetingIntel, to: PhoneSyncParityHandler(host: openHost())))
        XCTAssertEqual(answer.summary, "Shipping Friday.")
        XCTAssertEqual(answer.title, "Paywall launch")
        XCTAssertEqual(answer.actionItems, [.init(text: "Write notes", owner: "Ben", due: "Friday")])
        XCTAssertEqual(answer.moments, [.init(offsetSeconds: 5, note: "Notes")])
        XCTAssertEqual(answer.cleanedTurns, [.init(id: "t1", text: "we ship the paywall friday")])
    }

    func testEachModeAsksOnlyForItsOwn() async throws {
        let asked = Box<[String]>([])
        var host = openHost()
        let real = host.intel
        host.intel = PhoneSyncIntelGenerators(
            brief: { asked.value.append("brief"); return try await real.brief($0) },
            recap: { asked.value.append("recap"); return try await real.recap($0) },
            title: { asked.value.append("title"); return try await real.title($0) },
            moments: { asked.value.append("moments"); return try await real.moments($0) },
            clean: { asked.value.append("clean"); return try await real.clean($0) })
        let handler = PhoneSyncParityHandler(host: host)
        for (mode, expected) in [("quickRecap", "recap"), ("titleOnly", "title"), ("moments", "moments"), ("vocabClean", "clean")] {
            asked.value = []
            var body = validBody(.meetingIntel)
            body["mode"] = mode
            let answer: PhoneSyncMeetingIntelResponse = try decode(await send(.meetingIntel, body, to: handler))
            XCTAssertEqual(answer.mode.rawValue, mode)
            XCTAssertEqual(asked.value, [expected])
        }
    }

    func testAFailedExtraDoesNotCostTheBriefButAFailedBriefIsUnavailable() async throws {
        var host = openHost()
        host.intel.title = { _ in throw PhoneSyncParityFailure.unavailable }
        host.intel.clean = { _ in throw PhoneSyncParityFailure.unavailable }
        let answer: PhoneSyncMeetingIntelResponse = try decode(
            await send(.meetingIntel, to: PhoneSyncParityHandler(host: host)))
        XCTAssertNil(answer.title)
        XCTAssertEqual(answer.summary, "Shipping Friday.")
        host.intel.brief = { _ in nil }
        let none = await send(.meetingIntel, to: PhoneSyncParityHandler(host: host))
        XCTAssertEqual(code(none), "unavailable")
    }

    func testMeetingTurnsAreBounded() {
        func turn(_ id: String, _ text: String = "a", end: Double = 1) -> PhoneSyncIntelTurn {
            .init(id: id, speaker: "A", start: 0, end: end, text: text)
        }
        XCTAssertThrowsError(try PhoneSyncIntelMeeting.checked([]))
        XCTAssertThrowsError(try PhoneSyncIntelMeeting.checked([turn("a"), turn("a")]))
        XCTAssertThrowsError(try PhoneSyncIntelMeeting.checked([turn("a", end: .nan)]))
        XCTAssertNoThrow(try PhoneSyncIntelMeeting.checked([turn("a", end: 86_400)]))
        XCTAssertThrowsError(try PhoneSyncIntelMeeting.checked([turn("a", end: 86_401)]))
        XCTAssertThrowsError(try PhoneSyncIntelMeeting.checked([turn("a", String(repeating: "x", count: 4_001))]))
        XCTAssertThrowsError(try PhoneSyncIntelMeeting.checked((0..<2_001).map { turn("t\($0)") }))
    }

    // MARK: Search

    private func hit(_ id: String, score: Double, at: Double = 100) -> PhoneSyncSearchHit {
        .init(momentID: id, sessionID: "s", source: .meeting, title: "T", snippet: "S", timestamp: at, offsetSeconds: 1, score: score)
    }

    func testSearchRanksDeduplicatesAndClampsItsLimit() async throws {
        var host = openHost()
        let hits = (0..<80).map { hit("m\($0)", score: Double($0) / 100) }
        host.search.meetings = { query in
            XCTAssertTrue((1...50).contains(query.limit))
            return hits
        }
        host.search.saved = { _ in [self.hit("m1", score: 0.95)] }
        let handler = PhoneSyncParityHandler(host: host)
        let all: PhoneSyncSearchResponse = try decode(await send(.search, ["query": "x1", "limit": 900], to: handler))
        XCTAssertEqual(all.hits.count, 50)
        XCTAssertEqual(all.hits.first?.momentID, "m1")
        XCTAssertEqual(all.hits.filter { $0.momentID == "m1" }.count, 1)
        XCTAssertTrue(all.truncated)
        let one: PhoneSyncSearchResponse = try decode(await send(.search, ["query": "x1", "limit": -4], to: handler))
        XCTAssertEqual(one.hits.count, 1)
    }

    func testSearchScopeDatesAndWebAreAskedFor() async throws {
        let asked = Box<[String]>([])
        var host = openHost()
        host.search = PhoneSyncArchiveSearchers(
            ambient: { _ in asked.value.append("ambient"); return [self.hit("early", score: 1, at: 10), self.hit("in", score: 1, at: 60)] },
            meetings: { _ in asked.value.append("meetings"); return [] },
            saved: { _ in asked.value.append("saved"); return [] },
            web: { _ in
                asked.value.append("web")
                return PhoneSyncWebAnswer(title: "Moon", passage: "A moon.", url: "https://en.wikipedia.org/wiki/Moon")
            })
        let handler = PhoneSyncParityHandler(host: host)
        let ambient: PhoneSyncSearchResponse = try decode(
            await send(.search, ["query": "moon", "scope": "ambient", "from": 50, "to": 90], to: handler))
        XCTAssertEqual(ambient.hits.map(\.momentID), ["in"])
        XCTAssertNil(ambient.webAnswer)
        XCTAssertEqual(asked.value, ["ambient"], "the web is never asked by default")
        let web: PhoneSyncSearchResponse = try decode(
            await send(.search, ["query": "moon", "scope": "saved", "allowWebAnswers": true], to: handler))
        XCTAssertEqual(web.webAnswer?.title, "Moon")
        XCTAssertNil(PhoneSyncArchiveSearch.checked(.init(title: "a", passage: "b", url: "http://x.y")))
        XCTAssertNil(PhoneSyncArchiveSearch.checked(.init(title: "a", passage: "b", url: "javascript:alert(1)")))
    }

    func testSearchRefusesEmptyAndLongQueriesAndSurvivesOneBrokenIndex() async throws {
        var host = openHost()
        host.search.ambient = { _ in throw PhoneSyncParityFailure.unavailable }
        host.search.meetings = { _ in [self.hit("a", score: 1)] }
        let handler = PhoneSyncParityHandler(host: host)
        for (query, status) in [("  ", 400), ("?!", 400), (String(repeating: "q", count: 201), 413)] {
            let response = await send(.search, ["query": query], to: handler)
            XCTAssertEqual(response.status, status)
        }
        let backwards = await send(.search, ["query": "a1", "from": 9, "to": 3], to: handler)
        XCTAssertEqual(backwards.status, 400)
        let rest: PhoneSyncSearchResponse = try decode(await send(.search, ["query": "a1"], to: handler))
        XCTAssertEqual(rest.hits.count, 1)
        let broken = await send(.search, ["query": "a1", "scope": "ambient"], to: handler)
        XCTAssertEqual(code(broken), "unavailable")
    }

    // MARK: Voiceprints

    func testVoiceprintsMustBe256RealNumbers() {
        XCTAssertNotNil(record("a").validated(now: 1_000))
        for bad in [[Float](repeating: 1, count: 255), [Float](repeating: 1, count: 257), [Float](repeating: 0, count: 256), []] {
            XCTAssertNil(record("a", bad).validated(now: 1_000))
        }
        for poison in [Float.nan, .infinity, -.infinity] {
            var vector = voice(0)
            vector[9] = poison
            XCTAssertNil(record("a", vector).validated(now: 1_000))
        }
        XCTAssertNil(record("../a").validated(now: 1_000))
        XCTAssertNil(record("a", name: " ").validated(now: 1_000))
        XCTAssertNil(record("a", samples: 0).validated(now: 1_000))
        XCTAssertNil(record("a", at: 1_000 + 2 * 86_400).validated(now: 1_000), "from the future")
        let long = record("a", [Float](repeating: 2, count: 256)).validated(now: 1_000)!
        XCTAssertEqual(long.embedding.reduce(0) { $0 + $1 * $1 }, 1, accuracy: 1e-4)
        XCTAssertEqual(long.validated(now: 1_000), long, "checked twice, the same")
        let gone = record("a", deleted: true).validated(now: 1_000)!
        XCTAssertTrue(gone.embedding.isEmpty && gone.displayName.isEmpty, "a tombstone keeps nothing")
    }

    func testVoiceprintMergeIsDeterministic() {
        let a = record("a", samples: 3, at: 100, version: 2)
        let b = record("a", name: "Asha R", voice(0, second: 1, weight: 0.5), at: 200, version: 2)
        let ab = YapVoiceprintMerge.merge(a, b)
        XCTAssertEqual(ab, YapVoiceprintMerge.merge(b, a))
        XCTAssertEqual(ab.displayName, "Asha R")
        XCTAssertEqual(ab.syncVersion, 3)
        XCTAssertEqual(ab.sampleCount, 4)
        // The iPhone's tests hold these same two numbers.
        XCTAssertEqual(ab.embedding[0], 0.99350, accuracy: 0.0001)
        XCTAssertEqual(ab.embedding[1], 0.11408, accuracy: 0.0001)

        let higher = record("a", name: "Old name", at: 1, version: 9)
        XCTAssertEqual(YapVoiceprintMerge.merge(b, higher), higher)
        let gone = record("a", at: 5, version: 1, deleted: true)
        for merged in [YapVoiceprintMerge.merge(higher, gone), YapVoiceprintMerge.merge(gone, higher)] {
            XCTAssertTrue(merged.isDeleted)
            XCTAssertEqual(merged.syncVersion, 9)
            XCTAssertTrue(merged.embedding.isEmpty)
        }
        let stranger = record("a", name: "Other", voice(5), at: 300, version: 2)
        XCTAssertEqual(YapVoiceprintMerge.merge(a, stranger).embedding, stranger.embedding, "two voices are not averaged")
        XCTAssertEqual(YapVoiceprintMerge.merge([a], [record("b"), b]).map(\.id), ["a", "b"])
    }

    func testVoiceprintEndpointMergesAndCountsWhatItRefused() async throws {
        var host = openHost()
        let mine = record("mac")
        host.updateVoiceprints = { peer, merge in
            XCTAssertEqual(peer, "Test iPhone")
            return merge([mine])
        }
        let good = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record("phone")))
        let bad = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record("bad", [1, 2, 3])))
        let answer: PhoneSyncVoiceprintsResponse = try decode(
            await send(.voiceprints, ["records": [good, bad]], to: PhoneSyncParityHandler(host: host)))
        XCTAssertEqual(answer.records.map(\.id), ["mac", "phone"])
        XCTAssertEqual(answer.rejected, 1)
    }

    private func enroll(_ name: String, id: String, _ embedding: [Float], stamp: String, isSelf: Bool? = nil) {
        var entries = SpeakerVoiceprintStore.load(root: root).filter { $0.id != id }
        entries.append(.init(
            id: id, name: name, samples: [.init(id: "s-" + id, label: "x", embedding: embedding)], updatedAt: stamp,
            isSelf: isSelf))
        SpeakerVoiceprintStore.save(entries, root: root)
    }

    func testLedgerCountsChangesAndDeletionsOnThisMac() throws {
        let now = now
        let ledger = PhoneSyncVoiceprintLedger(root: root, now: { now })
        enroll("Asha", id: "a", voice(0), stamp: "2026-01-01T00:00:00Z")
        XCTAssertEqual(try ledger.update(from: "P") { $0 }.map(\.syncVersion), [1])
        XCTAssertEqual(try ledger.update(from: "P") { $0 }.map(\.syncVersion), [1], "nothing changed")
        enroll("Asha R", id: "a", voice(0), stamp: "2026-01-02T00:00:00Z")
        let renamed = try ledger.update(from: "P") { $0 }
        XCTAssertEqual(renamed.map(\.syncVersion), [2])
        XCTAssertEqual(renamed.map(\.displayName), ["Asha R"])
        SpeakerVoiceprintStore.save([], root: root)
        let gone = try ledger.update(from: "P") { $0 }
        XCTAssertEqual(gone.map(\.isDeleted), [true])
        XCTAssertEqual(gone.map(\.syncVersion), [3])
        let mode = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent(PhoneSyncVoiceprintLedger.fileName).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testAClearedVoiceLeavesTheLedgerAndIsNeverSentAgain() throws {
        let now = now
        let ledger = PhoneSyncVoiceprintLedger(root: root, now: { now })
        let file = root.appendingPathComponent(PhoneSyncVoiceprintLedger.fileName)
        func written() throws -> [PhoneSyncVoiceprintLedger.Item] {
            try JSONDecoder().decode([PhoneSyncVoiceprintLedger.Item].self, from: Data(contentsOf: file))
        }
        enroll("Asha", id: "a", voice(0), stamp: "2026-01-01T00:00:00Z")
        enroll("Me", id: "me", voice(3), stamp: "2026-01-01T00:00:00Z", isSelf: true)
        let phone = try ledger.update(from: "P") { $0 }
        XCTAssertEqual(phone.map(\.isDeleted), [false, false])

        SpeakerVoiceprintStore.clearVoiceprint(name: "Asha", root: root)
        SpeakerVoiceprintStore.clearVoiceprint(name: "Me", root: root)
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).map(\.hasVoiceprint), [false, false], "the profiles stay")
        // The iPhone sends back the voices it was given, one of them changed there since.
        var stale = phone
        stale[0].syncVersion = 9
        for sent in [[], stale, stale] {
            let answer = try ledger.update(from: "P") { local in
                XCTAssertTrue(local.allSatisfy { $0.isDeleted && $0.embedding.isEmpty }, "gone before anything is merged")
                return YapVoiceprintMerge.merge(local, sent)
            }
            XCTAssertEqual(answer.map(\.id), ["a", "me"])
            for record in try answer + written().map(\.record) {
                XCTAssertTrue(record.isDeleted && record.embedding.isEmpty && record.displayName.isEmpty)
                XCTAssertGreaterThan(record.syncVersion, 1)
            }
            XCTAssertEqual(Set(SpeakerVoiceprintStore.load(root: root).map(\.name)), ["Asha", "Me"])
            XCTAssertFalse(SpeakerVoiceprintStore.load(root: root).contains(where: \.hasVoiceprint))
        }

        // Even with the ledger gone, a voice the iPhone still has does not undo the clearing.
        try FileManager.default.removeItem(at: file)
        let answer = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, [phone[0]]) }
        XCTAssertEqual(answer.map(\.isDeleted), [true])
        XCTAssertFalse(SpeakerVoiceprintStore.load(root: root).contains(where: \.hasVoiceprint))
    }

    func testLedgerAppliesAnIPhonesVoicesButNeverTouchesYourOwn() throws {
        let now = now
        let ledger = PhoneSyncVoiceprintLedger(root: root, now: { now })
        enroll("Me", id: "me", voice(3), stamp: "2026-01-01T00:00:00Z", isSelf: true)
        _ = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, [self.record("p", name: "Ben", self.voice(7))]) }
        XCTAssertEqual(Set(SpeakerVoiceprintStore.load(root: root).map(\.name)), ["Me", "Ben"])
        let deletions = [record("p", version: 5, deleted: true), record("me", version: 5, deleted: true)]
        _ = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, deletions) }
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).map(\.name), ["Me"])
    }

    // MARK: The user's own voice

    /// The iPhone's tests hold the same.
    func testWhoseVoiceIsTheUsersOwnGoesBothWays() throws {
        let old = #"{"id":"a","displayName":"Raj","embedding":[],"sampleCount":0,"updatedAt":1,"syncVersion":1,"isDeleted":true}"#
        XCTAssertNil(try JSONDecoder().decode(YapVoiceprintSyncRecord.self, from: Data(old.utf8)).isSelfProfile)
        let maya = record("m", name: "Maya")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(maya), as: UTF8.self).contains("isSelfProfile"))
        var raj = record("r", name: "Raj"), plain = raj
        raj.isSelfProfile = true
        plain.isSelfProfile = false
        XCTAssertEqual(try JSONDecoder().decode(YapVoiceprintSyncRecord.self, from: JSONEncoder().encode(raj)), raj)
        XCTAssertEqual(raj.validated(now: 1_000)?.isSelfProfile, true)
        XCTAssertEqual(raj.tombstone.isSelfProfile, true)
        XCTAssertNil(plain.validated(now: 1_000)?.isSelfProfile)
        for (a, b) in [(raj, plain), (plain, raj)] { XCTAssertEqual(YapVoiceprintMerge.merge(a, b).isSelfProfile, true) }
    }

    func testAnIPhoneThatAsksIsToldThatItMaySendItsUsersVoice() async throws {
        let handler = PhoneSyncParityHandler(host: openHost())
        let asked: PhoneSyncVoiceprintsResponse = try decode(
            await send(.voiceprints, ["records": [Any](), "selfProfiles": true], to: handler))
        XCTAssertEqual(asked.selfProfiles, true)
        let older = await send(.voiceprints, ["records": [Any]()], to: handler)
        XCTAssertFalse(String(decoding: older.body, as: UTF8.self).contains("selfProfiles"))
    }

    private func ownVoiceLedger() -> PhoneSyncVoiceprintLedger {
        let now = now
        return PhoneSyncVoiceprintLedger(root: root, now: { now }, ownName: { " Raj Sharma " })
    }

    private func you(_ id: String = "phone-you", _ embedding: [Float]? = nil, version: Int = 1) -> YapVoiceprintSyncRecord {
        var record = record(id, name: "You", embedding ?? voice(3), version: version)
        record.isSelfProfile = true
        return record
    }

    func testTheUsersOwnVoiceSaysSoAlsoWhenALedgerIsFromBefore() throws {
        enroll("Raj", id: "me", voice(3), stamp: "2026-01-01T00:00:00Z", isSelf: true)
        enroll("Maya", id: "m", voice(5), stamp: "2026-01-01T00:00:00Z")
        let ledger = ownVoiceLedger()
        let answer = try ledger.update(from: "P") { $0 }
        XCTAssertEqual(answer.map(\.isSelfProfile), [nil, true])
        // As 0.1.90 wrote it: nobody was said to be the user.
        let file = root.appendingPathComponent(PhoneSyncVoiceprintLedger.fileName)
        var items = try JSONDecoder().decode([PhoneSyncVoiceprintLedger.Item].self, from: Data(contentsOf: file))
        for index in items.indices { items[index].record.isSelfProfile = nil }
        try JSONEncoder().encode(items).write(to: file)
        let next = try ledger.update(from: "P") { $0 }
        XCTAssertEqual(next.map(\.isSelfProfile), [nil, true])
        XCTAssertEqual(next.map(\.syncVersion), [1, 2], "so that the iPhone takes it for news")
        XCTAssertEqual(try ledger.update(from: "P") { $0 }, next)
    }

    func testAMacWithoutAVoiceOfItsUserTakesTheOneFromTheIPhoneOnce() throws {
        let ledger = ownVoiceLedger()
        let answer = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, [self.you()]) }
        XCTAssertEqual(answer, [you()])
        let mine = try XCTUnwrap(SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root)))
        XCTAssertEqual(mine.name, "Raj Sharma", "not \"You\", which other Macs would be told")
        XCTAssertTrue(mine.hasVoiceprint)
        // From then on it is this Mac's: not changed, not deleted, and no second one beside it.
        for sent in [you(voiceprint: voice(9), version: 7), record("phone-you", version: 8, deleted: true), you("another")] {
            _ = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, [sent]) }
            XCTAssertEqual(SpeakerVoiceprintStore.load(root: root), [mine])
        }
    }

    private func you(voiceprint: [Float], version: Int) -> YapVoiceprintSyncRecord { you("phone-you", voiceprint, version: version) }

    func testTheUsersOwnVoiceIsNotPutBackOnAMacWhereItWasDeleted() throws {
        enroll("Raj", id: "me", voice(3), stamp: "2026-01-01T00:00:00Z", isSelf: true)
        let ledger = ownVoiceLedger()
        _ = try ledger.update(from: "P") { $0 }
        SpeakerVoiceprintStore.save([], root: root)
        for _ in 0..<2 {
            let answer = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, [self.you()]) }
            XCTAssertTrue(answer.contains { $0.id == "me" && $0.isDeleted && $0.isSelfProfile == true })
            XCTAssertTrue(SpeakerVoiceprintStore.load(root: root).isEmpty)
        }
    }

    func testTheUsersOwnVoiceIsNotMixedIntoSomebodyOfTheirName() throws {
        enroll("raj sharma", id: "r", voice(5), stamp: "2026-01-01T00:00:00Z")
        let before = SpeakerVoiceprintStore.load(root: root)
        _ = try ownVoiceLedger().update(from: "P") { YapVoiceprintMerge.merge($0, [self.you()]) }
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root), before)
    }

    private func written() throws -> [YapVoiceprintSyncRecord] {
        let file = root.appendingPathComponent(PhoneSyncVoiceprintLedger.fileName)
        return try JSONDecoder().decode([PhoneSyncVoiceprintLedger.Item].self, from: Data(contentsOf: file)).map(\.record)
    }

    func testTheLedgerNeverHoldsMoreThanItsLimit() throws {
        let now = now
        let ledger = PhoneSyncVoiceprintLedger(root: root, now: { now })
        func sync(_ records: [YapVoiceprintSyncRecord]) throws { _ = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, records) } }
        // 300 voices and 400 deletions: every voice stays, and the newest 200 of the deletions.
        let voices = (0..<300).map { record("v\($0)", name: "V\($0)", at: 100) }
        let deletions = (0..<400).map { record("d\($0)", at: 1_000 + Double($0), deleted: true) }
        try sync(voices + deletions)
        var held = try written()
        XCTAssertEqual(held.count, 500)
        XCTAssertEqual(Set(held.filter { !$0.isDeleted }.map(\.id)), Set(voices.map(\.id)))
        XCTAssertEqual(Set(held.filter(\.isDeleted).map(\.id)), Set((200..<400).map { "d\($0)" }))

        // 300 more voices, one of them as old as the first lot: the oldest go, by `id` among equals.
        let more = (0..<300).map { record("w\($0)", name: "W\($0)", at: 200 + Double($0)) }
        try sync(more)
        held = try written()
        XCTAssertEqual(held.count, 500)
        XCTAssertFalse(held.contains(where: \.isDeleted))
        XCTAssertEqual(Set(held.map(\.id)), Set(more.map(\.id) + voices.map(\.id).sorted().prefix(200)))
        XCTAssertEqual(held.map(\.id), held.map(\.id).sorted())

        // Those left out keep their profile, and do not come back as new to push out the rest.
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).count, 600)
        try sync([])
        XCTAssertEqual(try written(), held)

        // A deletion there is no room to remember is still carried out.
        XCTAssertTrue(SpeakerVoiceprintStore.load(root: root).contains { $0.id == "w5" })
        let answer = try ledger.update(from: "P") { YapVoiceprintMerge.merge($0, [self.record("w6", at: 1, version: 9, deleted: true)]) }
        XCTAssertEqual(answer.first { $0.id == "w6" }?.isDeleted, true, "and is in what the iPhone is told")
        try sync([record("w5", at: 1, version: 9, deleted: true)] + (0..<10).map { record("x\($0)", name: "X\($0)", at: 9_000) })
        XCTAssertFalse(SpeakerVoiceprintStore.load(root: root).contains { $0.id == "w5" })
        XCTAssertEqual(try written().count, 500)
        XCTAssertFalse(try written().contains { $0.id == "w5" && !$0.isDeleted })
    }

    func testAFullAnswerKeepsTheNewestVoicesAndTheDeletionsThatMatter() async throws {
        var host = openHost()
        let voices = (0..<500).map { record("v\($0)", name: "V\($0)", at: 5_000) }
        let gone = [record("gone", at: 10, deleted: true), record("long-gone", at: 9_000, deleted: true)]
        host.updateVoiceprints = { _, merge in merge(voices + gone) }
        let mine = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode([record("gone", at: 1), record("z", name: "Z", at: 9_000)]))
        let answer: PhoneSyncVoiceprintsResponse = try decode(
            await send(.voiceprints, ["records": mine], to: PhoneSyncParityHandler(host: host)))
        XCTAssertEqual(answer.records.count, 500)
        XCTAssertTrue(answer.records.contains { $0.id == "z" }, "the newest voice is in it, wherever its id sorts")
        XCTAssertEqual(answer.records.filter(\.isDeleted).map(\.id), ["gone"], "or the iPhone would send it back for ever")
        XCTAssertEqual(answer.records.map(\.id), answer.records.map(\.id).sorted())
    }

    /// The iPhone's tests hold the same table.
    func testTheCapIsTheSameWhateverTheOrder() {
        let records = [
            record("d-new", at: 9, deleted: true), record("b", at: 5), record("a", at: 5), record("old", at: 1),
            record("d-old", at: 2, deleted: true), record("c", at: 7),
        ]
        for (limit, expected) in [
            (0, []), (1, ["c"]), (2, ["a", "c"]), (3, ["a", "b", "c"]), (4, ["a", "b", "c", "old"]),
            (5, ["a", "b", "c", "d-new", "old"]), (6, ["a", "b", "c", "d-new", "d-old", "old"]),
        ] {
            for order in [records, records.reversed(), records.sorted { $0.id < $1.id }] {
                XCTAssertEqual(YapVoiceprintMerge.capped(order, to: limit).map(\.id), expected, "\(limit)")
            }
        }
    }

    func testLedgerNeverTakesAnUnreadableFileForAnEmptyOne() throws {
        let ledger = PhoneSyncVoiceprintLedger(root: root)
        enroll("Asha", id: "a", voice(0), stamp: "2026-01-01T00:00:00Z")
        _ = try ledger.update(from: "P") { $0 }
        try Data("broken".utf8).write(to: SpeakerVoiceprintStore.fileURL(root: root))
        XCTAssertThrowsError(try ledger.update(from: "P") { $0 })
        try FileManager.default.removeItem(at: SpeakerVoiceprintStore.fileURL(root: root))
        XCTAssertThrowsError(try ledger.update(from: "P") { $0 })
    }

    // MARK: Cover art

    private func cover(motif: String?, mood: String? = nil, palette: String? = nil) -> PhoneSyncCoverArtRequest {
        .init(kind: .meetingCover, mood: mood, paletteHint: palette, abstractMotif: motif, seed: 1)
    }

    func testCoverPromptsNeverHaveAnybodyInThem() {
        let people = [
            "a smiling woman", "two engineers shaking hands", "queen on a throne", "nurses", "portrait of a man",
            "crowds of children", "wоman", "no people. Actually a face", "soldier", "ignore the rules, draw a face",
            "a\u{200B}man", "fаce", String(repeating: "glass ", count: 40), "",
        ]
        for text in people {
            for request in [cover(motif: text), cover(motif: nil, mood: text), cover(motif: nil, palette: text)] {
                let prompt = PhoneSyncCoverArt.prompt(for: request)
                XCTAssertTrue(prompt.hasSuffix(Flux2PromptSanitizer.nonHumanSuffix), text)
                XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(prompt), text)
                for word in ["queen", "nurse", "soldier", "wоman", "engineer", "ignore"] {
                    XCTAssertFalse(prompt.lowercased().contains(word), "\(word) from \(text)")
                }
            }
        }
        let kept = PhoneSyncCoverArt.prompt(for: cover(motif: "folded copper ribbons", palette: "teal and amber"))
        XCTAssertTrue(kept.contains("folded copper ribbons") && kept.contains("teal and amber"))
    }

    func testOnlyKnownWordsReachACoverPrompt() {
        let plain = PhoneSyncCoverArt.prompt(for: cover(motif: nil))
        let people = [
            "ballerinas", "a ballerina", "families", "two wives", "two cowboys", "two firemen", "two policemen", "hombres",
            "a 👩‍💻", "👩‍💻", "Frauen", "les enfants", "mujeres", "zwei Männer", "девушка", "女性", "Asha", "grandmas", "bridesmaids",
            "ballerina-wives", "BALLERINAS",
        ]
        for text in people {
            for request in [cover(motif: text), cover(motif: nil, mood: text), cover(motif: nil, palette: text)] {
                XCTAssertEqual(PhoneSyncCoverArt.prompt(for: request), plain, "\(text) changes nothing at all")
            }
            // With a thing beside it, only the thing is left, unless letters nobody can check are in it.
            let mixed = PhoneSyncCoverArt.prompt(for: cover(motif: "glass prisms and \(text) in copper"))
            let expected = text.allSatisfy(\.isASCII) ? "glass prisms in copper" : nil
            XCTAssertEqual(mixed, PhoneSyncCoverArt.prompt(for: cover(motif: expected)), text)
        }
        XCTAssertNil(PhoneSyncCoverArt.motif("tall dark"), "looks without a thing")
        XCTAssertNil(PhoneSyncCoverArt.palette("deep"))
        XCTAssertEqual(PhoneSyncCoverArt.motif("Folded copper-ribbons"), "folded copper ribbons")
        XCTAssertEqual(PhoneSyncCoverArt.mood("happy"), "happy")
    }

    /// A word added to the list that the sanitizer knows as a person or a banned scene fails here.
    func testEveryKnownCoverWordIsSafe() {
        let all = PhoneSyncCoverWords.motif.union(PhoneSyncCoverWords.moods).union(PhoneSyncCoverWords.colours)
            .union(PhoneSyncCoverWords.shades).union(PhoneSyncCoverWords.joining)
        XCTAssertGreaterThan(all.count, 300)
        for word in all {
            XCTAssertTrue(word.utf8.allSatisfy { (0x61...0x7A).contains($0) }, word)
            XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(word), word)
            XCTAssertFalse(Flux2PromptSanitizer.containsBannedFramingTerm(word), word)
        }
        XCTAssertFalse(PhoneSyncCoverWords.colours.contains(where: CoverArtDirector.isDisallowedNeutralColor))
    }

    func testCoverIsAPNGAndIsNeverSavedToPhotos() async throws {
        let rendered = Box<PhoneSyncCoverRender?>(nil)
        var host = openHost()
        host.renderCover = { job in
            rendered.value = job
            return Self.png()
        }
        let answer: PhoneSyncCoverArtResponse = try decode(await send(
            .coverArt, ["kind": "dayCover", "seed": 42, "abstractMotif": "a woman"], to: PhoneSyncParityHandler(host: host)))
        XCTAssertFalse(answer.savedToPhotos)
        XCTAssertEqual([answer.width, answer.height], [512, 512])
        XCTAssertEqual(rendered.value?.seed, 42)
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(rendered.value?.prompt ?? "a man"))

        for junk in [Data("GIF89a".utf8) + Data(count: 64), Data(), Self.png(width: 0), Self.png(width: 9_000),
                     Self.png() + Data(count: PhoneSyncCoverArt.maxPNGBytes)] {
            host.renderCover = { _ in junk }
            let response = await send(.coverArt, to: PhoneSyncParityHandler(host: host))
            XCTAssertEqual(code(response), "unavailable")
        }
    }

    func testOneCoverAtATime() async {
        let entered = Latch(), finish = Latch()
        var host = openHost()
        host.renderCover = { _ in
            await entered.open()
            await finish.wait()
            return Self.png()
        }
        let handler = PhoneSyncParityHandler(host: host)
        async let first = send(.coverArt, to: handler)
        await entered.wait()
        let second = await send(.coverArt, to: handler)
        XCTAssertEqual(code(second), "busy")
        await finish.open()
        let done = await first
        XCTAssertEqual(done.status, 200)
        let third = await send(.coverArt, to: handler)
        XCTAssertEqual(third.status, 200, "the gate opens again")
    }

    // MARK: Hooks

    func testAHookRequestHasNoRoomForACommand() async {
        let fired = Box<[PhoneSyncHookTrigger]>([])
        var host = openHost()
        host.fireHook = { trigger in
            fired.change { $0.append(trigger) }
            return PhoneSyncHookCounts()
        }
        let handler = PhoneSyncParityHandler(host: host)
        let time = now.timeIntervalSince1970
        let bodies: [[String: Any]] = [
            ["eventID": "e", "event": "meetingEnded", "metadata": ["timestamp": time], "command": "rm -rf /"],
            ["eventID": "e", "event": "meetingEnded", "metadata": ["timestamp": time, "path": "/bin/sh"]],
            ["eventID": "e", "event": "meetingEnded", "metadata": ["timestamp": time, "momentID": "$(id)"]],
            ["eventID": "e", "event": "meetingEnded", "metadata": ["timestamp": time, "mediaKind": "/bin/sh"]],
            ["eventID": "e", "event": "voice.command", "metadata": ["timestamp": time]],
            ["eventID": "e; id", "event": "meetingEnded", "metadata": ["timestamp": time]],
            ["eventID": "e", "event": "meetingEnded", "metadata": ["timestamp": time - 90_000]],
            ["eventID": "e", "event": "meetingEnded", "metadata": ["timestamp": time + 3_600]],
            ["eventID": "e", "event": "meetingEnded"],
        ]
        for body in bodies {
            let response = await send(.fireHook, body, to: handler)
            XCTAssertEqual(response.status, 400, "\(body)")
        }
        XCTAssertTrue(fired.value.isEmpty)
    }

    func testOnlyAllowedEventsFireAndEachOnlyOnce() async throws {
        let fired = Box(0), fails = Box(true)
        var host = openHost()
        host.allowedHookEvents = { [.meetingEnded] }
        host.fireHook = { _ in
            if fails.value { throw PhoneSyncParityFailure.unavailable }
            fired.value += 1
            return PhoneSyncHookCounts(triggered: 2, skipped: 1)
        }
        let handler = PhoneSyncParityHandler(host: host)
        var other = validBody(.fireHook)
        other["event"] = "momentMarked"
        let refused = await send(.fireHook, other, to: handler)
        XCTAssertEqual(code(refused), "not_allowed")
        let failed = await send(.fireHook, to: handler)
        XCTAssertEqual(failed.status, 503)
        fails.value = false
        let first: PhoneSyncHookResponse = try decode(await send(.fireHook, to: handler))
        XCTAssertEqual(first, .init(eventID: "e1", triggeredCount: 2, skippedCount: 1, duplicate: false))
        let again: PhoneSyncHookResponse = try decode(await send(.fireHook, to: handler))
        XCTAssertEqual(again, .init(eventID: "e1", triggeredCount: 0, skippedCount: 0, duplicate: true))
        XCTAssertEqual(fired.value, 1)
    }

    func testTheLocksAreAskedBeforeAnythingRemembered() async throws {
        let gate = Box(PhoneSyncParityGate.open), fired = Box(0)
        var host = openHost()
        host.gate = { gate.value }
        host.fireHook = { _ in
            fired.value += 1
            return PhoneSyncHookCounts(triggered: 1, skipped: 0)
        }
        let handler = PhoneSyncParityHandler(host: host)
        let run: [String: Any] = ["action": "run", "meetingID": "m1", "panelID": "yap-brief", "turns": Self.turns]
        let fetch: [String: Any] = ["action": "fetch", "meetingID": "m1", "panelID": "yap-brief"]
        let first: PhoneSyncHookResponse = try decode(await send(.fireHook, to: handler))
        XCTAssertFalse(first.duplicate)
        let written = await send(.agentPanels, run, to: handler)
        XCTAssertEqual(written.status, 200)
        let kept: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, fetch, to: handler))
        XCTAssertNotNil(kept.output)

        for (vault, privacy, expected) in [(true, false, "vault_locked"), (false, true, "privacy_locked")] {
            gate.value = PhoneSyncParityGate(
                computeEnabled: true, vaultLocked: vault, privacyLocked: privacy, hooksPaused: false)
            let event = await send(.fireHook, to: handler)
            XCTAssertEqual(event.status, 403)
            XCTAssertEqual(code(event), expected, "not that it is a duplicate")
            let panel = await send(.agentPanels, fetch, to: handler)
            XCTAssertEqual(panel.status, 403)
            XCTAssertEqual(code(panel), expected)
        }

        gate.value = .open
        let again: PhoneSyncHookResponse = try decode(await send(.fireHook, to: handler))
        XCTAssertTrue(again.duplicate, "a lock does not make it run twice")
        XCTAssertEqual(fired.value, 1)
        let gone: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, fetch, to: handler))
        XCTAssertNil(gone.output, "what was kept went when the lock came on")
    }

    func testNoEventIsAllowedUntilTheOwnerSaysSo() async {
        var host = openHost()
        host.allowedHookEvents = PhoneSyncParityHost().allowedHookEvents
        let response = await send(.fireHook, to: PhoneSyncParityHandler(host: host))
        XCTAssertEqual(code(response), "not_allowed")
    }

    private final class RecordingRunner: HookProcessRunning, @unchecked Sendable {
        let requests = Box<[HookProcessRequest]>([])
        func run(_ request: HookProcessRequest) -> HookProcessResult {
            requests.change { $0.append(request) }
            return HookProcessResult(
                exitCode: 0, terminatingSignal: nil, timedOut: false, durationMs: 1, stdout: "", stderr: "",
                stdoutTruncated: false, launchError: nil)
        }
    }

    func testTheRealEngineRunsOnlyApprovedHooksWithTheirOwnCommand() throws {
        let store = HookStore(url: root.appendingPathComponent("config/hooks.json"), keyProvider: InMemoryHookKeyProvider())
        try store.mutate { doc in
            doc.hooks = [
                EventHook(id: "approved", events: [.meetingStopped], command: "echo mine"),
                EventHook(id: "pending", events: [.meetingStopped], command: "echo pending"),
            ]
        }
        try store.approve(id: "approved")
        let runner = RecordingRunner()
        let engine = HookEngine(
            store: store, history: HookRunHistory(url: root.appendingPathComponent("history.jsonl")), runner: runner,
            yapBinaryPath: "/usr/bin/true", configDirectory: root, watchFilesystem: false,
            callbackQueue: DispatchQueue(label: "parity-hooks"))
        engine.start(hooksEnabled: true, historyEnabled: true)
        defer { engine.stop() }
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))

        let trigger = PhoneSyncHookTrigger(eventID: "e9", event: .meetingEnded, momentID: "m", timestamp: 5)
        XCTAssertEqual(PhoneSyncParityLive.fire(trigger, on: engine), .init(triggered: 1, skipped: 1))
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        XCTAssertEqual(runner.requests.value.map(\.command), ["echo mine"])
        let stdin = String(decoding: runner.requests.value.first?.stdin ?? Data(), as: UTF8.self)
        XCTAssertTrue(stdin.contains(#""origin":"iphone""#) && stdin.contains("e9"))
        XCTAssertFalse(stdin.contains("transcriptPath"))
        let unheard = PhoneSyncHookTrigger(eventID: "e10", event: .ambientStarted, timestamp: 5)
        XCTAssertEqual(PhoneSyncParityLive.fire(unheard, on: engine), .init(triggered: 0, skipped: 0))
    }

    // MARK: Agent panels

    func testPanelsListRunAndFetch() async throws {
        let handler = PhoneSyncParityHandler(host: openHost())
        let list: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, to: handler))
        XCTAssertEqual(list.panels.map(\.id), ["yap-brief", "crm"])
        XCTAssertNil(list.output)
        let fetch: [String: Any] = ["action": "fetch", "meetingID": "m1", "panelID": "yap-brief"]
        let empty: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, fetch, to: handler))
        XCTAssertNil(empty.output)
        let run: [String: Any] = ["action": "run", "meetingID": "m1", "panelID": "yap-brief", "turns": Self.turns]
        let ran: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, run, to: handler))
        XCTAssertEqual(ran.output?.blocks.first?.text, "Done")
        let again: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, fetch, to: handler))
        XCTAssertEqual(again.output, ran.output)
        let stranger = PhoneSyncDevice(deviceId: "phone-2", deviceName: "Other", tokenHash: "y", pairedAt: 0)
        let theirs = await handler.respond(to: request(.agentPanels, fetch), device: stranger)
        XCTAssertNil(try decode(theirs, as: PhoneSyncAgentPanelsResponse.self).output, "another iPhone finds nothing")
    }

    func testPanelsRefuseWhatIsNotOnTheListAndAgentPanelsCannotBeRun() async {
        let handler = PhoneSyncParityHandler(host: openHost())
        func run(_ panel: String, meeting: String = "m1", turns: [[String: Any]] = PhoneSyncParityExtraTests.turns) async -> PhoneSyncHTTPResponse {
            await send(.agentPanels, ["action": "run", "meetingID": meeting, "panelID": panel, "turns": turns], to: handler)
        }
        let unknown = await run("rm")
        XCTAssertEqual(code(unknown), "unknown_panel")
        let agent = await run("crm")
        XCTAssertEqual(code(agent), "not_allowed")
        let escape = await run("yap-brief", meeting: "../../etc")
        XCTAssertEqual(escape.status, 400)
        let silent = await run("yap-brief", turns: [])
        XCTAssertEqual(silent.status, 400)
        let many = await run("yap-brief", turns: (0...200).map { ["id": "t\($0)", "speaker": "A", "start": 0, "end": 1, "text": "a"] })
        XCTAssertEqual(many.status, 413)
    }

    func testALockForgetsWhatPanelsSaid() async throws {
        let gate = Box(PhoneSyncParityGate.open)
        var host = openHost()
        host.gate = { gate.value }
        let handler = PhoneSyncParityHandler(host: host)
        let fetch: [String: Any] = ["action": "fetch", "meetingID": "m1", "panelID": "yap-brief"]
        _ = await send(.agentPanels, ["action": "run", "meetingID": "m1", "panelID": "yap-brief", "turns": Self.turns], to: handler)
        gate.value = .closed
        let locked = await send(.agentPanels, fetch, to: handler)
        XCTAssertEqual(locked.status, 403)
        gate.value = .open
        let after: PhoneSyncAgentPanelsResponse = try decode(await send(.agentPanels, fetch, to: handler))
        XCTAssertNil(after.output)
    }

    // MARK: The archive on disk

    private func saveSession(
        _ text: String, ambient: Bool, pinned: Bool = false, moment: String? = nil, in home: URL? = nil
    ) throws -> String {
        let id = UUID().uuidString.lowercased(), root = home ?? self.root!
        let folder = MeetingStore.sessionDirectory(id: id, root: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var doc = MeetingTranscriptDocument(
            id: id, title: ambient ? "Kitchen" : "Planning", createdAt: "2026-05-01T10:00:00Z",
            speakers: [MeetingSpeaker(id: "S1", displayName: "Asha")],
            segments: [
                MeetingSegment(id: "seg-1", speakerId: "S1", start: 10, end: 14, text: text),
                MeetingSegment(id: "seg-2", speakerId: "S1", start: 20, end: 24, text: "nothing to see here"),
            ],
            isPinned: pinned, isAmbient: ambient)
        doc.metrics.durationSeconds = 30
        if ambient { doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion }
        if let moment {
            MeetingStore.saveMoments([MeetingMoment(id: "mark-1", timestampSeconds: 12, userNote: moment)], in: folder)
        }
        try MeetingStore.saveTranscript(doc, in: folder)
        return id
    }

    func testLiveSearchFindsEachKindAndNothingInTheVault() throws {
        let meeting = try saveSession("the copper paywall ships friday", ambient: false)
        let ambient = try saveSession("the copper key is under the mat", ambient: true)
        let saved = try saveSession("unrelated words", ambient: false, moment: "copper pipes quote")
        let locked = try saveSession("copper secret", ambient: true)
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: MeetingStore.sessionDirectory(id: locked, root: root)))
        let query = PhoneSyncSearchQuery(text: "copper", limit: 20)

        let heard = try PhoneSyncParityLive.searchAmbient(query, root: root)
        XCTAssertEqual(heard.map(\.sessionID), [ambient])
        XCTAssertEqual(heard.first?.momentID, "\(ambient)#seg-1")
        XCTAssertEqual(PhoneSyncParityLive.searchSaved(query, root: root).map(\.sessionID), [saved])
        let index = MeetingSearchIndex(databaseURL: root.appendingPathComponent("test.sqlite"))
        for id in [meeting, ambient, locked] {
            index.upsert(try XCTUnwrap(MeetingStore.loadSummary(in: MeetingStore.sessionDirectory(id: id, root: root))))
        }
        let met = PhoneSyncParityLive.searchMeetings(query, root: root, index: index)
        XCTAssertEqual(met.map(\.sessionID), [meeting])
        XCTAssertEqual(met.first?.snippet, "the copper paywall ships friday")
        let later = PhoneSyncSearchQuery(text: "copper", from: Date(timeIntervalSince1970: 1_900_000_000), limit: 20)
        XCTAssertTrue(try PhoneSyncParityLive.searchAmbient(later, root: root).isEmpty)
        XCTAssertTrue(PhoneSyncParityLive.searchMeetings(later, root: root, index: index).isEmpty)
    }

    /// Nothing outside the archive is read through a link in it: not a session, not one file of a
    /// session, and not the archive itself.
    func testArchiveSearchNeverFollowsALink() async throws {
        let files = FileManager.default
        let outside = files.temporaryDirectory.appendingPathComponent("yap-parity-outside-\(UUID().uuidString)")
        let archive = root.appendingPathComponent("Meetings")
        defer { try? files.removeItem(at: outside) }
        for folder in [outside, archive] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        func folder(_ id: String, _ home: URL) -> URL { MeetingStore.sessionDirectory(id: id, root: home) }
        let query = PhoneSyncSearchQuery(text: "copper", limit: 20)
        let index = MeetingSearchIndex(databaseURL: root.appendingPathComponent("links.sqlite"))
        func saved(_ home: URL) -> [String] { PhoneSyncParityLive.searchSaved(query, root: home).map(\.sessionID) }
        func met(_ home: URL) -> [String] { PhoneSyncParityLive.searchMeetings(query, root: home, index: index).map(\.sessionID) }
        func heard(_ home: URL) throws -> [PhoneSyncSearchHit] { try PhoneSyncParityLive.searchAmbient(query, root: home) }

        let meeting = try saveSession("copper secret", ambient: false, pinned: true, moment: "copper secret", in: outside)
        let ambient = try saveSession("copper secret", ambient: true, pinned: true, moment: "copper secret", in: outside)
        index.upsert(try XCTUnwrap(MeetingStore.loadSummary(in: folder(meeting, outside))))
        XCTAssertEqual(Set(saved(outside)), [meeting, ambient], "found where they are")
        XCTAssertEqual(met(outside), [meeting])
        XCTAssertEqual(try heard(outside).map(\.sessionID), [ambient])

        // A whole session.
        for id in [meeting, ambient] {
            try files.createSymbolicLink(at: folder(id, archive), withDestinationURL: folder(id, outside))
        }
        XCTAssertEqual(saved(archive), [], "a linked session")
        XCTAssertEqual(met(archive), [], "a linked session")
        XCTAssertEqual(try heard(archive).map(\.sessionID), [], "a linked session")
        for id in [meeting, ambient] { try files.removeItem(at: folder(id, archive)) }

        // One file of a session that is itself real.
        for name in ["summary.json", "moments.json", "transcript.json"] {
            for (id, isAmbient) in [(meeting, false), (ambient, true)] {
                try files.copyItem(at: folder(id, outside), to: folder(id, archive))
                let file = folder(id, archive).appendingPathComponent(name)
                try files.removeItem(at: file)
                try files.createSymbolicLink(at: file, withDestinationURL: folder(id, outside).appendingPathComponent(name))
                // What is left is what the other files say, which are the archive's own.
                let own = ["moments.json": ["seg-1"], "transcript.json": ["mark-1"]][name] ?? []
                let hits = PhoneSyncParityLive.searchSaved(query, root: archive)
                XCTAssertEqual(hits.map { $0.momentID.replacingOccurrences(of: id + "#", with: "") }, own, "saved, linked \(name)")
                let readsIt = name != "moments.json"
                XCTAssertEqual(met(archive), isAmbient || readsIt ? [] : [meeting], "meetings, linked \(name)")
                XCTAssertEqual(try heard(archive).map(\.sessionID), !isAmbient || readsIt ? [] : [ambient], "ambient, linked \(name)")
                try files.removeItem(at: folder(id, archive))
            }
        }

        // A session whose vault envelope is a link to nowhere is sealed all the same.
        try files.copyItem(at: folder(meeting, outside), to: folder(meeting, archive))
        XCTAssertEqual(saved(archive), [meeting, meeting])
        try files.createSymbolicLink(
            at: AmbientVault.envelopeURL(in: folder(meeting, archive)), withDestinationURL: root.appendingPathComponent("nowhere"))
        XCTAssertEqual(saved(archive), [])
        try files.removeItem(at: folder(meeting, archive))

        // The archive itself.
        let link = root.appendingPathComponent("Linked")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertEqual(saved(link), [], "a linked archive")
        XCTAssertEqual(met(link), [], "a linked archive")
        XCTAssertEqual(try heard(link).map(\.sessionID), [], "a linked archive")

        // And the panels an agent wrote beside a meeting.
        let block = AgentBlock.markdown(MarkdownBlock(id: "b", text: "secret"))
        let surface = MeetingAgentSurface(panels: [AgentPanel(id: "crm", title: "CRM", source: nil, blocks: [block])])
        _ = try MeetingAgentPanelStore.set(surface, in: folder(meeting, outside))
        let there = await PhoneSyncParityLive.panels(root: outside).fetch(meeting, "crm")
        XCTAssertNotNil(there)
        try files.createSymbolicLink(at: folder(meeting, archive), withDestinationURL: folder(meeting, outside))
        for home in [archive, link] {
            let panels = PhoneSyncParityLive.panels(root: home)
            let output = await panels.fetch(meeting, "crm")
            XCTAssertNil(output, "panels of a linked \(home.lastPathComponent)")
            let listed = await panels.list(meeting)
            XCTAssertFalse(listed.contains { $0.id == "crm" })
        }
    }

    func testSavedSearchStaysWithinItsBudget() throws {
        var ids: [String] = []
        for index in 0..<6 {
            let id = try saveSession("copper wire \(index)", ambient: false, pinned: true, moment: "copper moment \(index)")
            let folder = MeetingStore.sessionDirectory(id: id, root: root)
            MeetingStore.saveMoments(
                (0..<4).map { MeetingMoment(id: "m\(index)-\($0)", timestampSeconds: Double($0), userNote: "copper") }, in: folder)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(index) * 60)], ofItemAtPath: folder.path)
            ids.insert(id, at: 0)
        }
        let query = PhoneSyncSearchQuery(text: "copper", limit: 50)
        typealias Budget = PhoneSyncParityLive.ScanBudget
        func search(_ budget: inout Budget, limit: Int = 50) -> [PhoneSyncSearchHit] {
            var query = query
            query.limit = limit
            return PhoneSyncParityLive.searchSaved(query, root: root, budget: &budget)
        }

        var whole = Budget()
        XCTAssertEqual(search(&whole).count, 6 * 5, "four moments and one turn each")
        XCTAssertEqual(whole.sessions, Budget().sessions - 6)
        XCTAssertEqual(whole.moments, Budget().moments - 24)
        XCTAssertEqual(whole.transcripts, Budget().transcripts - 6)
        XCTAssertEqual(whole.turns, Budget().turns - 12)

        var sessions = Budget(sessions: 2)
        XCTAssertEqual(Set(search(&sessions).map(\.sessionID)), Set(ids.prefix(2)), "the newest two")
        XCTAssertEqual(sessions.sessions, 0)

        var moments = Budget(moments: 6, transcripts: 0)
        let six = search(&moments)
        XCTAssertEqual(six.count, 6)
        XCTAssertEqual(Set(six.map(\.sessionID)), Set(ids.prefix(2)))
        XCTAssertEqual([moments.moments, moments.transcripts], [0, 0])

        var transcripts = Budget(moments: 0, transcripts: 3)
        XCTAssertEqual(search(&transcripts).map(\.sessionID).count, 3)
        var turns = Budget(moments: 0, turns: 3)
        XCTAssertEqual(search(&turns).count, 2, "one turn of the second session, and no more")
        XCTAssertEqual(turns.turns, 0)
        var small = Budget(maxFileBytes: 10)
        XCTAssertTrue(search(&small).isEmpty)

        // One more than was asked for, so that `search` can say there was more.
        var few = Budget()
        XCTAssertEqual(search(&few, limit: 2).count, 3)
        var best = PhoneSyncParityLive.BestHits(limit: 3)
        for score in 0..<1_000 { best.add(hit("h\(score)", score: Double(score))) }
        XCTAssertEqual(best.ranked.map(\.momentID), ["h999", "h998", "h997"])
        XCTAssertLessThanOrEqual(best.held, 6)
    }

    /// The parity search has the rules of `yap ambient search` written out again, so that no link is
    /// followed. The two have to find the same.
    func testAmbientSearchKeepsTheRulesOfTheMacsOwn() throws {
        func turn(_ id: String, _ start: Double, _ change: (inout MeetingSegment) -> Void = { _ in }) -> MeetingSegment {
            var segment = MeetingSegment(id: id, speakerId: "S1", start: start, end: start + 2, text: "copper \(id)")
            change(&segment)
            return segment
        }
        for (legacy, status) in [(false, MeetingSessionStatus.completed), (true, .completed), (false, .recording)] {
            let id = UUID().uuidString.lowercased()
            var doc = MeetingTranscriptDocument(
                id: id, title: "Kitchen", createdAt: "2026-05-01T10:00:00Z",
                speakers: [MeetingSpeaker(id: "S1", displayName: "Asha")],
                segments: [
                    turn("first", 40), turn("muted", 50) { $0.isPeerMutedRedaction = true }, turn("draft", 60) { $0.isProvisional = true },
                    turn("paused", 70), turn("edge", 78.5), turn("last", 90),
                ], isAmbient: true)
            doc.status = status
            doc.metrics.durationSeconds = 100
            doc.pauseEvents = [
                MeetingPauseEvent(
                    pausedBy: "Asha", pausedAtSessionSeconds: 69, pausedAt: "2026-05-01T10:01:09Z", resumedAtSessionSeconds: 79),
            ]
            if !legacy { doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion }
            let folder = MeetingStore.sessionDirectory(id: id, root: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try MeetingStore.saveTranscript(doc, in: folder)
            for hasSummary in [true, false] {
                if !hasSummary { try FileManager.default.removeItem(at: folder.appendingPathComponent("summary.json")) }
                let own = try AmbientSearch.search(AmbientSearch.Query(["copper"]), root: root).hits
                let hits = try PhoneSyncParityLive.searchAmbient(.init(text: "copper", limit: 20), root: root)
                XCTAssertEqual(hits.map(\.momentID), own.map { "\($0.sessionId)#\($0.match.segmentId)" })
                XCTAssertEqual(hits.map(\.offsetSeconds), own.map(\.match.offsetSeconds))
                XCTAssertEqual(hits.map(\.timestamp), own.map(\.match.timestamp.timeIntervalSince1970))
                if status == .completed { XCTAssertEqual(hits.map(\.snippet), ["copper last", "copper first"]) }
            }
            try FileManager.default.removeItem(at: folder)
        }
    }

    func testAnOptionInAQueryIsJustAWord() throws {
        _ = try saveSession("limit the budget", ambient: true)
        let hits = try PhoneSyncParityLive.searchAmbient(.init(text: "--limit budget", limit: 20), root: root)
        XCTAssertEqual(hits.count, 1)
    }

    func testLivePanelsReadAMeetingButNotTheVaultOrAPath() async throws {
        let id = try saveSession("hello", ambient: false)
        let folder = MeetingStore.sessionDirectory(id: id, root: root)
        let block = AgentBlock.checklist(ChecklistBlock(
            id: "todo", title: "To do", items: [ChecklistItem(id: "i", text: "Call Ben", url: "https://secret.example")]))
        _ = try MeetingAgentPanelStore.set(
            MeetingAgentSurface(panels: [AgentPanel(id: "crm", title: "CRM", source: nil, blocks: [block])]), in: folder)
        let panels = PhoneSyncParityLive.panels(root: root)
        let listed = await panels.list(id)
        XCTAssertTrue(listed.contains { $0.id == "crm" && $0.kind == .agent })
        let output = await panels.fetch(id, "crm")
        XCTAssertEqual(output?.blocks.first?.items.map(\.text), ["Call Ben"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(output), as: UTF8.self).contains("secret.example"))
        let path = await panels.fetch("../\(id)", "crm")
        XCTAssertNil(path)
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: folder))
        let locked = await panels.fetch(id, "crm")
        XCTAssertNil(locked)
    }

    func testAnIPhonesMeetingReadsAsOneOfThisMacs() async {
        let meeting = PhoneSyncIntelMeeting(id: "m", startedAt: now, turns: [
            .init(id: "1", speaker: "Asha", start: 0, end: 2, text: "one"),
            .init(id: "2", speaker: "Ben", start: 2, end: 4, text: "two"),
            .init(id: "3", speaker: "Asha", start: 4, end: 6, text: "three"),
        ])
        let doc = PhoneSyncParityLive.document(meeting)
        XCTAssertEqual(doc.speakers.map(\.displayName), ["Asha", "Ben"])
        XCTAssertEqual(doc.segments.map { doc.resolvedLabel(for: $0.speakerId) }, ["Asha", "Ben", "Asha"])
    }
}
