import AVFoundation
import Foundation
import XCTest

@testable import YapCore

/// What a paired Mac does for this iPhone beyond dictation, against a Mac of the test's own.
final class YapMacParityExtraTests: XCTestCase {
    private var root: URL!
    private var store: YapParityPrivateStore { YapParityPrivateStore(root: root) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-parity-\(UUID().uuidString)")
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

    /// Answers by host, and remembers every request it was sent.
    private final class FakeMac: YapSyncTransport, @unchecked Sendable {
        let sent = Box<[(host: String, request: YapHTTPRequest)]>([])
        private let answer: @Sendable (String, YapHTTPRequest) throws -> YapHTTPResponse

        init(_ answer: @escaping @Sendable (String, YapHTTPRequest) throws -> YapHTTPResponse) { self.answer = answer }

        convenience init(json: String, status: Int = 200) {
            self.init { _, _ in YapHTTPResponse(status: status, body: Data(json.utf8)) }
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            sent.change { $0.append((endpoint.name, request)) }
            return try answer(endpoint.name, request)
        }

        var bodies: [[String: Any]] {
            sent.value.compactMap { try? JSONSerialization.jsonObject(with: $0.request.body) as? [String: Any] }
        }
    }

    private let mac = YapPairedMac(macName: "Studio", token: "secret", lastHost: "10.0.0.2", manualHost: "studio.tail.ts.net")

    private func client(_ transport: YapSyncTransport, locked: Bool = false) -> YapMacParityClient {
        YapMacParityClient(transport: transport, versions: YapMacVersionCheck(gate: .lenient)) { locked }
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

    private static func floatWAV(_ samples: [Float]) -> Data {
        wavFile(tag: 3, bits: 32, samples: samples.reduce(into: Data()) { $0 += little(Int($1.bitPattern), 4) })
    }

    private static func box(_ name: String, _ body: Data) -> Data {
        Data(little(body.count + 8, 4).reversed()) + Data(name.utf8) + body
    }

    private static let ftyp = box("ftyp", Data("M4A ".utf8) + Data(count: 4) + Data("M4A mp42isom".utf8))
    private static let wav = wavFile()
    private static let m4a = ftyp + box("moov", Data(count: 32)) + box("mdat", Data(count: 32))
    private var audio: YapParityAudio { YapParityAudio(data: Self.wav, format: .wav)! }

    private static func png(width: UInt32 = 512) -> Data {
        func bytes(_ n: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) } }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]) + Data("IHDR".utf8)
            + Data(bytes(width) + bytes(512)) + Data([8, 6, 0, 0, 0]) + Data(count: 32)
    }

    private let turns = [YapMeetingIntelTurn(id: "t1", speaker: "Asha", start: 0, end: 4, text: "pay wall")]

    private func failure<T>(_ work: () async throws -> T) async -> YapMacParityExtraFailure? {
        do {
            _ = try await work()
            return nil
        } catch {
            return error as? YapMacParityExtraFailure
        }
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

    /// One call to each endpoint.
    private func calls(_ client: YapMacParityClient) -> [(YapMacParityEndpoint, () async throws -> Void)] {
        let mac = mac, audio = audio, turns = turns, store = store
        return [
            (.isolateVoice, { _ = try await client.isolateVoice(audio, transcript: nil, on: mac) }),
            (.moodRibbon, {
                _ = try await client.moodRibbon(
                    meetingID: "m", audio: audio, turns: [.init(start: 0, end: 1)], on: mac, cache: YapMoodRibbonCache())
            }),
            (.meetingIntel, {
                _ = try await client.meetingIntel(.init(meetingId: "m", mode: .fullBrief, turns: turns), on: mac)
            }),
            (.search, {
                let result = try await client.searchArchive(.init("x"), local: [], on: mac)
                if let failure = result.macFailure { throw failure }
            }),
            (.voiceprints, { _ = try await YapVoiceprintLibrary(store: store).sync(with: mac, over: client) }),
            (.coverArt, { _ = try await client.renderCover(.init(kind: .dayCover, seed: 1), id: "d", on: mac, store: store) }),
            (.fireHook, { _ = try await client.fireHook(.init(event: .meetingEnded), on: mac) }),
            (.agentPanels, { _ = try await client.agentPanels(on: mac) }),
            // What asks it in the app is `YapperHandoffClient`.
            (.yapperID, {
                let _: YapperHandoff.Answer = try await client.post(
                    .yapperID, YapperHandoff.Request(operation: .status, nonce: Data(count: 16)), to: mac)
            }),
        ]
    }

    // MARK: Every endpoint

    func testPrivacyLockSendsNothingAnywhere() async {
        let transport = FakeMac(json: "{}")
        let all = calls(client(transport, locked: true))
        XCTAssertEqual(Set(all.map(\.0)), Set(YapMacParityEndpoint.allCases))
        for (endpoint, call) in all {
            let failure = await failure(call)
            XCTAssertEqual(failure, .privacyLocked, endpoint.rawValue)
        }
        XCTAssertTrue(transport.sent.value.isEmpty)
    }

    func testPrivacyLockTurnedOnMeanwhileKeepsTheAnswer() async {
        for index in YapMacParityEndpoint.allCases.indices {
            let locked = Box(false)
            let transport = FakeMac { _, _ in
                locked.value = true
                return YapHTTPResponse(status: 200, body: Data("{}".utf8))
            }
            let (endpoint, call) = calls(YapMacParityClient(transport: transport, versions: YapMacVersionCheck(gate: .lenient)) { locked.value })[index]
            let failure = await failure(call)
            XCTAssertEqual(failure, .privacyLocked, endpoint.rawValue)
        }
    }

    func testEveryRequestIsAPostWithTheTokenAndAMacsRefusalIsUnderstood() async {
        let refusals: [(Int, String, YapMacParityExtraFailure)] = [
            (403, "vault_locked", .macLocked), (403, "privacy_locked", .macLocked), (403, "disabled", .disabled),
            (403, "paused", .paused), (403, "not_allowed", .notAllowed), (503, "busy", .busy),
            (503, "unavailable", .unavailable), (401, "", .unauthorized), (404, "", .unsupported), (413, "too_large", .tooLarge),
            (413, "too_long", .tooLong),
        ]
        for (status, code, expected) in refusals {
            let transport = FakeMac(json: #"{"error":"x","code":"\#(code)"}"#, status: status)
            for (endpoint, call) in calls(client(transport)) {
                let failure = await failure(call)
                // Its bytes were weighed before it went: what is too large for the Mac is how long it runs.
                let read = endpoint == .isolateVoice && expected == .tooLarge ? .tooLong : expected
                XCTAssertEqual(failure, read, "\(endpoint.rawValue) \(status)")
                let last = transport.sent.value.last?.request
                XCTAssertEqual(last?.path, endpoint.rawValue)
                XCTAssertEqual(last?.method, "POST")
                XCTAssertEqual(last?.headers["Authorization"], "Bearer secret")
            }
        }
    }

    func testTheNextAddressIsTriedOnlyWhenNothingWasSent() async {
        let away = FakeMac { host, _ in
            if host == "10.0.0.2" { throw YapPeerSyncError.unreachable("") }
            return YapHTTPResponse(status: 200, body: Data(#"{"panels":[]}"#.utf8))
        }
        let reached = await failure { try await client(away).agentPanels(on: mac) }
        XCTAssertNil(reached)
        XCTAssertEqual(away.sent.value.map(\.host), ["10.0.0.2", "studio.tail.ts.net"])
        let quiet = FakeMac { _, _ in throw YapPeerSyncError.timedOut }
        let timedOut = await failure { try await client(quiet).agentPanels(on: mac) }
        XCTAssertEqual(timedOut, .timeout)
        XCTAssertEqual(quiet.sent.value.count, 1)
    }

    func testNoTokenAndComputeOffAskNobody() async {
        let transport = FakeMac(json: #"{"panels":[]}"#)
        var unpaired = mac, off = mac
        unpaired.token = ""
        off.computeEnabled = false
        let first = await failure { try await client(transport).agentPanels(on: unpaired) }
        XCTAssertEqual(first, .unauthorized)
        let second = await failure { try await client(transport).agentPanels(on: off) }
        XCTAssertEqual(second, .disabled)
        XCTAssertTrue(transport.sent.value.isEmpty)
    }

    func testTheModuleImportsFoundationAndNothingElse() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/YapCore/MacParityExtra")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let imports = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { $0.range(of: #"^\s*(@\w+\s+)*import\s"#, options: .regularExpression) != nil }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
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

    func testTheMacReadsWhatIsSentAndItsAnswersAreRead() async throws {
        let transport = FakeMac { _, request in
            let known = Self.contract.first { $0.path == request.path }
            return YapHTTPResponse(status: 200, body: Self.filled(known?.answer ?? ""))
        }
        let client = client(transport), when = Date(timeIntervalSince1970: 1_800_000_000)
        let turn = YapMeetingIntelTurn(id: "t1", speaker: "Asha", start: 0, end: 4, text: "the pay wall")

        let voice = try await client.isolateVoice(audio, transcript: "hello word", on: mac)
        XCTAssertEqual(voice.diff.map(\.op), [.equal, .delete, .insert])
        let curve = try await client.moodRibbon(
            meetingID: "m1", audio: audio, turns: [.init(start: 0, end: 4)], on: mac, cache: YapMoodRibbonCache())
        XCTAssertEqual(curve, [.init(offsetSeconds: 2, valence: 0.75, energy: 0.5, dominantTone: .happy)])
        let intel = try await client.meetingIntel(
            .init(meetingId: "m1", mode: .fullBrief, title: "Sync", startedAt: when, turns: [turn], marks: [5]), on: mac)
        XCTAssertEqual(intel.actionItems, [.init(text: "Write notes", owner: "Ben", due: "Friday")])
        XCTAssertEqual(intel.moments, [.init(offsetSeconds: 5, note: "Notes")])
        XCTAssertEqual(intel.cleanedTurns, [.init(id: "t1", text: "the paywall")])
        let found = try await client.searchArchive(
            .init("moon", from: Date(timeIntervalSince1970: 50), to: Date(timeIntervalSince1970: 90), limit: 5, allowWebAnswers: true),
            local: [], on: mac)
        XCTAssertEqual(found.hits.map(\.momentID), ["s#1"])
        XCTAssertEqual(found.webAnswer?.title, "Moon")
        let library = YapVoiceprintLibrary(store: store)
        let record = record("p", samples: 2, version: 3)
        try await library.save(record)
        let synced = try await library.sync(with: mac, over: client)
        XCTAssertEqual(synced, [record])
        let cover = try await client.renderCover(
            .init(kind: .dayCover, mood: "calm", paletteHint: "teal", abstractMotif: "copper ribbons", seed: 7), id: "d",
            on: mac, store: store)
        XCTAssertEqual(cover.image, Self.png())
        let fired = try await client.fireHook(
            .init(eventID: "e1", event: .momentMarked, momentID: "m1", timestamp: when, mediaKind: .audio), on: mac)
        XCTAssertEqual(fired.triggeredCount, 1)
        let panel = try await client.runAgentPanel("yap-brief", meetingID: "m1", turns: [turn], on: mac)
        XCTAssertEqual(panel.blocks.map(\.text), ["Done"])

        XCTAssertEqual(transport.sent.value.map(\.request.path), Self.contract.map(\.path))
        for (sent, known) in zip(transport.sent.value, Self.contract) {
            XCTAssertEqual(Self.comparable(sent.request.body), Self.comparable(Self.filled(known.request)), known.path)
        }
    }

    // MARK: Voice isolation

    func testARecordingTooLongForTheMacIsNotCalledTooManyBytes() async {
        // What a Mac says now, and what one said before it told the two apart.
        for code in ["too_long", "too_large"] {
            let transport = FakeMac(json: #"{"error":"x","code":"\#(code)"}"#, status: 413)
            let failure = await failure { try await client(transport).isolateVoice(audio, transcript: nil, on: mac) }
            XCTAssertEqual(failure, .tooLong, code)
            XCTAssertEqual(failure?.studioMessage(mac: "Studio"), "This recording is too long for Studio")
        }
        // With a transcript, that may be what is too large.
        let transport = FakeMac(json: #"{"code":"too_large"}"#, status: 413)
        let either = await failure { try await client(transport).isolateVoice(audio, transcript: "hello", on: mac) }
        XCTAssertEqual(either, .tooLarge)
        XCTAssertFalse(YapMacParityExtraFailure.tooLong.isTransient, "the same recording is as long the next time")
        XCTAssertGreaterThan(
            YapMacParityEndpoint.isolateVoice.timeout, YapMacParityEndpoint.moodRibbon.timeout, "an hour of voices takes longer")
    }

    func testARecordingIsWeighedBeforeItIsReadAndOneThatIsMissingIsNotTooLarge() throws {
        func refusal(_ file: URL) -> YapMacParityExtraFailure? {
            do {
                _ = try YapParityAudio.contents(of: file, format: .m4a)
                return nil
            } catch {
                return error as? YapMacParityExtraFailure
            }
        }
        let file = root.appendingPathComponent("meeting.m4a")
        XCTAssertEqual(refusal(file), .invalid, "there is no such file")
        try Self.m4a.write(to: file)
        XCTAssertEqual(try YapParityAudio.contents(of: file, format: .m4a).data, Self.m4a)
        try Data(Self.m4a.dropLast()).write(to: file)
        XCTAssertEqual(refusal(file), .invalid, "cut short")

        // One byte too many, and none of them on the disk.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(YapParityAudio.maxBytes + 1))
        try handle.close()
        XCTAssertEqual(refusal(file), .tooLarge)
        XCTAssertEqual(refusal(file)?.studioMessage(mac: "Studio"), "This recording is over 25 MB")
    }

    func testAMeetingsPageSaysWhatWentWrong() {
        let said: [(YapMacParityExtraFailure, String)] = [
            (.tooLarge, "This recording is over 25 MB"), (.tooLong, "This recording is too long for Studio"),
            (.invalid, "Couldn't read this meeting"), (.timeout, "Studio took too long"), (.busy, "Studio is busy"),
            (.unavailable, "Studio doesn't have the model for this"), (.unsupported, "Update Yap on Studio"),
            (.updateRequired(.mac), "Update Yap on Studio"), (.updateRequired(.iPhone), "Update Yap on this iPhone"),
            (.macLocked, "Studio doesn't allow this right now"), (.privacyLocked, "Privacy Lock is on"),
            (.unreachable, "Couldn't reach Studio"), (.server(500), "Couldn't reach Studio"),
        ]
        for (failure, words) in said { XCTAssertEqual(failure.studioMessage(mac: "Studio"), words) }
    }

    func testWithNoTranscriptSentNoneComesBack() async throws {
        let transport = FakeMac(json: """
        {"format":"m4a","audioBase64":"\(Self.m4a.base64EncodedString())","cleanedTranscript":"","diff":[],"snrImprovementDb":4}
        """)
        let voice = try await client(transport).isolateVoice(audio, transcript: nil, on: mac)
        XCTAssertNil(voice.cleanedTranscript)
        XCTAssertEqual(voice.snrImprovementDb, 4)
        XCTAssertNil(transport.bodies.last?["transcript"], "which is how the Mac knows not to transcribe it")
    }

    func testIsolationPolicy() {
        func decide(
            _ bytes: Int = 10, _ noise: Double = 0.9, _ transport: YapComputeTransport? = .wifi, mac: Bool = true,
            locked: Bool = false
        ) -> YapVoiceIsolationPolicy.Decision {
            YapVoiceIsolationPolicy.decide(
                byteCount: bytes, noiseScore: noise, transport: transport, hasMac: mac, privacyLocked: locked)
        }
        XCTAssertEqual(decide(), .offload)
        XCTAssertEqual(decide(10, 0.9, .tailscale), .offload)
        XCTAssertEqual(decide(locked: true), .local(.privacyLocked))
        XCTAssertEqual(decide(mac: false), .local(.noMac))
        XCTAssertEqual(decide(10, 0.9, nil), .local(.noNetwork))
        XCTAssertEqual(decide(YapParityAudio.maxBytes + 1), .local(.tooLarge))
        XCTAssertEqual(decide(10, 0.1), .local(.cleanEnough))
        XCTAssertEqual(decide(10, .nan), .local(.cleanEnough))
    }

    func testIsolationUsesTheMacAndFallsBackWithoutAnError() async throws {
        let good = """
        {"format":"m4a","audioBase64":"\(Self.m4a.base64EncodedString())","cleanedTranscript":"hello",\
        "diff":[{"op":"insert","text":"hello"}],"snrImprovementDb":12.5}
        """
        func isolate(_ transport: FakeMac, noise: Double = 0.9) async throws -> YapIsolatedVoice {
            try await client(transport).isolateVoiceOrFallBack(
                Self.wav, format: .wav, noiseScore: noise, transcript: "x", mac: mac, transport: .wifi
            ) { data, format in YapIsolatedVoice(audio: data, format: format, source: .thisPhone) }
        }
        let remote = try await isolate(FakeMac(json: good))
        XCTAssertEqual(remote.source, .mac(name: "Studio"))
        XCTAssertEqual(remote.audio, Self.m4a)
        XCTAssertEqual(remote.snrImprovementDb, 12.5)
        let liar = good.replacingOccurrences(of: #""format":"m4a""#, with: #""format":"wav""#)
        for transport in [FakeMac(json: "{}", status: 503), FakeMac(json: liar), FakeMac(json: "junk")] {
            let local = try await isolate(transport)
            XCTAssertEqual(local.source, .thisPhone)
            XCTAssertEqual(transport.sent.value.count, 1)
        }
        let unasked = FakeMac(json: good)
        let clean = try await isolate(unasked, noise: 0.1)
        XCTAssertEqual(clean.source, .thisPhone)
        XCTAssertTrue(unasked.sent.value.isEmpty)
    }

    func testAudioIsCheckedBeforeItIsSent() {
        XCTAssertNil(YapParityAudio(data: Self.wav, format: .m4a))
        XCTAssertNil(YapParityAudio(data: Data(), format: .wav))
        XCTAssertNil(YapParityAudio(data: Self.wav + Data(count: YapParityAudio.maxBytes), format: .wav))
    }

    func testOnlyAWholeWAVIsAWAV() {
        func isWAV(_ data: Data) -> Bool { YapParityAudio(data: data, format: .wav) != nil }
        for good in [
            Self.wavFile(), Self.wavFile(channels: 2, rate: 48_000, bits: 24, samples: Data(count: 60)), Self.wavFile(bits: 8),
            Self.wavFile(channels: 8, rate: 192_000, bits: 32), Self.wavFile(rate: 8_000), Self.floatWAV([0, 0.5, -1, .leastNonzeroMagnitude]),
        ] {
            XCTAssertTrue(isWAV(good))
        }
        // Another chunk first, an odd one with its padding, and bytes that do not start at zero.
        let format = Self.wavFile().subdata(in: 20..<36)
        let padded = Self.chunk(
            "RIFF", Data("WAVE".utf8) + Self.chunk("JUNK", Data(count: 3)) + Data(count: 1) + Self.chunk("fmt ", format)
                + Self.chunk("data", Data(count: 4)))
        XCTAssertTrue(isWAV(padded))
        XCTAssertTrue(isWAV((Data(count: 5) + padded).dropFirst(5)))

        let header = Self.wavFile().prefix(44)
        var bad: [(String, Data)] = [
            ("a 12-byte stub", Data("RIFF".utf8) + Data([4, 0, 0, 0]) + Data("WAVE".utf8)),
            ("a stub and zeros", Data("RIFF".utf8) + Data(count: 4) + Data("WAVE".utf8) + Data(count: 64)),
            ("only a header", Data(header)), ("cut short", Self.wavFile().dropLast()),
            ("no samples", Self.wavFile(samples: Data())), ("less than one frame", Self.wavFile(samples: Data(count: 1))),
            ("no format", Self.chunk("RIFF", Data("WAVE".utf8) + Self.chunk("data", Data(count: 64)))),
            ("no data", Self.chunk("RIFF", Data("WAVE".utf8) + Self.chunk("fmt ", format) + Self.chunk("JUNK", Data(count: 64)))),
            ("no channels", Self.wavFile(channels: 0, blockAlign: 2)), ("no block", Self.wavFile(blockAlign: 0)), ("nine channels", Self.wavFile(channels: 9, samples: Data(count: 36))),
            ("12 bits", Self.wavFile(bits: 12, blockAlign: 2)), ("16-bit float", Self.wavFile(tag: 3)),
            ("a wrong block", Self.wavFile(blockAlign: 4)), ("ADPCM", Self.wavFile(tag: 2)),
            ("extensible without its extension", Self.wavFile(tag: 0xFFFE)),
        ]
        for rate in [0, 1, 7_999, 192_001, 4_000_000_000] { bad.append(("\(rate) Hz", Self.wavFile(rate: rate))) }
        for poison in [Float.nan, .infinity, -.infinity, .signalingNaN] {
            bad.append(("\(poison)", Self.floatWAV([0, 0.5, poison])))
        }
        for (name, data) in bad { XCTAssertFalse(isWAV(data), name) }
        for length in 0..<Self.wav.count { XCTAssertFalse(isWAV(Self.wav.prefix(length)), "\(length) bytes") }
    }

    /// The Mac's tests hold the same files.
    func testAWAVEndsWithAWholeFrame() async {
        func isWAV(_ data: Data) -> Bool { YapParityAudio(data: data, format: .wav) != nil }
        for (channels, bits, bytes) in [(2, 16, 6), (1, 16, 1), (1, 16, 5), (2, 24, 64), (2, 32, 12), (8, 32, 65), (1, 24, 4)] {
            let file = Self.wavFile(channels: channels, bits: bits, samples: Data(count: bytes))
            XCTAssertFalse(isWAV(file), "\(bytes) bytes of \(channels) x \(bits) bits")
            XCTAssertTrue(isWAV(Self.wavFile(channels: channels, bits: bits, samples: Data(count: channels * bits / 8 * 3))))
        }
        XCTAssertFalse(isWAV(Self.wavFile(tag: 3, channels: 2, bits: 32, samples: Data(count: 12))))
        let part = Self.wavFile(channels: 2, samples: Data(count: 6))
        let transport = FakeMac(json: """
        {"format":"wav","audioBase64":"\(part.base64EncodedString())","cleanedTranscript":"","diff":[],"snrImprovementDb":1}
        """)
        let failure = await failure { try await client(transport).isolateVoice(audio, transcript: nil, on: mac) }
        XCTAssertEqual(failure, .badResponse)
    }

    func testOnlyAWholeMPEG4FileIsAnM4A() {
        func isM4A(_ data: Data) -> Bool { YapParityAudio(data: data, format: .m4a) != nil }
        let moov = Self.box("moov", Data(count: 32)), mdat = Self.box("mdat", Data(count: 32))
        let wide = Data([0, 0, 0, 1]) + Data("mdat".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 20]) + Data(count: 4)
        for good in [Self.m4a, Self.ftyp + Self.box("free", Data()) + mdat + moov, Self.ftyp + moov + wide] {
            XCTAssertTrue(isM4A(good))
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
        for (name, data) in bad { XCTAssertFalse(isM4A(data), name) }
        for length in 0..<Self.m4a.count { XCTAssertFalse(isM4A(Self.m4a.prefix(length)), "\(length) bytes") }
    }

    /// Files as AVFoundation writes them, which is how both apps do.
    func testRealRecordingsPass() throws {
        for format in [YapParityAudio.Format.wav, .m4a] {
            for isFloat in [false, true] where format == .wav || !isFloat {
                let url = root.appendingPathComponent("real-\(isFloat).\(format.rawValue)")
                var settings: [String: Any] = [AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]
                if format == .m4a {
                    settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
                } else {
                    settings[AVFormatIDKey] = kAudioFormatLinearPCM
                    settings[AVLinearPCMBitDepthKey] = isFloat ? 32 : 16
                    settings[AVLinearPCMIsFloatKey] = isFloat
                }
                do {
                    let file = try AVAudioFile(forWriting: url, settings: settings)
                    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
                    buffer.frameLength = 16_000
                    for index in 0..<16_000 { buffer.floatChannelData?[0][index] = 0.2 * sinf(Float(index) * 0.1) }
                    try file.write(from: buffer)
                }
                XCTAssertNotNil(YapParityAudio(data: try Data(contentsOf: url), format: format), url.lastPathComponent)
            }
        }
    }

    func testABrokenAnswerIsNotTakenForAudio() async throws {
        let stubs: [(String, Data)] = [
            ("wav", Data("RIFF".utf8) + Data([4, 0, 0, 0]) + Data("WAVE".utf8)), ("wav", Self.floatWAV([0, .nan])),
            ("wav", Self.wavFile(rate: 1)), ("m4a", Data([0, 0, 0, 12]) + Data("ftypM4A ".utf8)),
        ]
        for (format, data) in stubs {
            let transport = FakeMac(json: """
            {"format":"\(format)","audioBase64":"\(data.base64EncodedString())","cleanedTranscript":"","diff":[],"snrImprovementDb":1}
            """)
            let failure = await failure { try await client(transport).isolateVoice(audio, transcript: nil, on: mac) }
            XCTAssertEqual(failure, .badResponse)
            // And one of this iPhone's own is never sent.
            let own = try await client(transport).isolateVoiceOrFallBack(
                data, format: XCTUnwrap(.init(rawValue: format)), noiseScore: 1, transcript: nil, mac: mac, transport: .wifi
            ) { data, format in YapIsolatedVoice(audio: data, format: format, source: .thisPhone) }
            XCTAssertEqual(own.source, .thisPhone)
            XCTAssertEqual(transport.sent.value.count, 1)
        }
    }

    // MARK: Mood ribbon

    /// `PhoneSyncMoodRibbon.maxSeconds` on the Mac, to the second.
    func testNothingPastADayIsSent() async throws {
        XCTAssertEqual(YapMeetingIntelRequest.maxSeconds, 86_400)
        let transport = FakeMac { _, request in
            let body: String
            switch request.path {
            case "/v1/compute/mood-ribbon": body = #"{"meetingId":"m","points":[]}"#
            case "/v1/compute/meeting-intel": body = #"{"meetingId":"m","mode":"moments"}"#
            default: body = #"{"panels":[],"output":{"panelID":"p","title":"P","updatedAt":1,"blocks":[]}}"#
            }
            return YapHTTPResponse(status: 200, body: Data(body.utf8))
        }
        let client = client(transport)
        func send(end: Double, mark: Double = 0) async -> [YapMacParityExtraFailure?] {
            let turn = YapMeetingIntelTurn(id: "t", speaker: "A", start: 1, end: end, text: "a")
            return [
                await failure {
                    try await client.moodRibbon(
                        meetingID: "m", audio: audio, turns: [.init(start: 0, end: 1), .init(start: 1, end: end)], on: mac,
                        cache: YapMoodRibbonCache())
                },
                await failure {
                    try await client.meetingIntel(.init(meetingId: "m", mode: .moments, turns: [turn], marks: [mark]), on: mac)
                },
                await failure { try await client.runAgentPanel("p", meetingID: "m", turns: [turn], on: mac) },
            ]
        }
        let latest = await send(end: 86_400, mark: 86_400)
        XCTAssertEqual(latest, [nil, nil, nil])
        XCTAssertEqual(transport.sent.value.count, 3)
        for end in [Double(86_400).nextUp, 86_401, .infinity] {
            let past = await send(end: end)
            XCTAssertEqual(past, [.invalid, .invalid, .invalid])
        }
        let mark = await send(end: 86_400, mark: 86_401)
        XCTAssertEqual(mark, [nil, .invalid, nil])
        XCTAssertEqual(transport.sent.value.count, 5)
    }

    /// The Mac refuses the whole request for one bad turn, so none of it is sent, and nothing is
    /// left out of it unsaid.
    func testOneBadTurnCostsTheWholeMoodRequest() async throws {
        let transport = FakeMac(json: #"{"meetingId":"m","points":[]}"#)
        let good = [YapMoodTurn(start: 0, end: 1), .init(start: 6, end: 7)]
        let bad: [YapMoodTurn] = [
            .init(start: .nan, end: 4), .init(start: 2, end: .nan), .init(start: .infinity, end: 4), .init(start: 2, end: .infinity),
            .init(start: -.infinity, end: 4), .init(start: 2, end: -.infinity), .init(start: -1, end: 4), .init(start: 5, end: 4),
            .init(start: 4, end: 4), .init(start: 0, end: 86_401),
        ]
        func send(_ turns: [YapMoodTurn]) async -> YapMacParityExtraFailure? {
            await failure {
                try await client(transport).moodRibbon(
                    meetingID: "m", audio: audio, turns: turns, on: mac, cache: YapMoodRibbonCache())
            }
        }
        for turn in bad {
            for place in 0...good.count {
                var turns = good
                turns.insert(turn, at: place)
                let failure = await send(turns)
                XCTAssertEqual(failure, .invalid, "\(turn) at \(place)")
            }
        }
        XCTAssertTrue(transport.sent.value.isEmpty)
        let fine = await send(good)
        XCTAssertNil(fine)
        XCTAssertEqual((transport.bodies[0]["turns"] as? [Any])?.count, 2)
    }

    /// A ribbon already worked out is no answer to a request that is not one.
    func testABadMoodRequestIsRefusedEvenWhenTheRibbonIsKnown() async throws {
        let transport = FakeMac(json: #"{"meetingId":"m","points":[]}"#)
        let cache = YapMoodRibbonCache()
        let good = YapMoodTurn(start: 0, end: 1)
        func send(_ turns: [YapMoodTurn], meetingID: String = "m") async -> YapMacParityExtraFailure? {
            await failure {
                try await client(transport).moodRibbon(meetingID: meetingID, audio: audio, turns: turns, on: mac, cache: cache)
            }
        }
        let first = await send([good])
        XCTAssertNil(first)
        XCTAssertNotNil(cache["m"])
        let bad: [YapMoodTurn] = [
            .init(start: .nan, end: 4), .init(start: 2, end: .nan), .init(start: 4, end: 4), .init(start: 5, end: 4),
            .init(start: 0, end: 86_401), .init(start: 0, end: .infinity), .init(start: -1, end: 4),
        ]
        for turn in bad {
            let failure = await send([good, turn])
            XCTAssertEqual(failure, .invalid, "\(turn)")
        }
        let none = await send([])
        XCTAssertEqual(none, .invalid)
        let tooMany = await send(Array(repeating: good, count: YapMacParityClient.maxMoodTurns + 1))
        XCTAssertEqual(tooMany, .tooLarge)
        cache["../m"] = []
        let badID = await send([good], meetingID: "../m")
        XCTAssertEqual(badID, .invalid)
        // Refusing them cost the ribbon nothing, and a real request still gets it without the Mac.
        let again = await send([good])
        XCTAssertNil(again)
        XCTAssertEqual(transport.sent.value.count, 1)
    }

    func testMoodCurveIsClampedSortedAndReal() {
        func point(_ t: Double, _ v: Double = 0.5, _ e: Double = 0.5) -> YapMoodRibbonPoint {
            .init(offsetSeconds: t, valence: v, energy: e, dominantTone: .neutral)
        }
        XCTAssertEqual(
            YapMoodRibbonCurve.normalized([
                point(9, 3, -1), point(.nan), point(1), point(4, .infinity), point(5, 0.5, .nan), point(-2), point(1, 0.9),
            ]),
            [point(1), point(9, 1, 0)])
        XCTAssertEqual(YapMoodRibbonCurve.normalized((0..<5_000).map { point(Double($0)) }).count, YapMoodRibbonCurve.maxPoints)
    }

    func testMoodRibbonIsFetchedOnceAndForgottenByPrivacyLock() async throws {
        let transport = FakeMac(json: """
        {"meetingId":"m","points":[{"offsetSeconds":9,"valence":7,"energy":0.5,"dominantTone":"smug"},\
        {"offsetSeconds":2,"valence":0.5,"energy":0.5,"dominantTone":"happy"},{"broken":true}]}
        """)
        let cache = YapMoodRibbonCache(limit: 2)
        let moodTurns = [YapMoodTurn(start: 0, end: 3)]
        for _ in 0..<2 {
            let curve = try await client(transport).moodRibbon(meetingID: "m", audio: audio, turns: moodTurns, on: mac, cache: cache)
            XCTAssertEqual(curve.map(\.offsetSeconds), [2, 9])
            XCTAssertEqual(curve.map(\.dominantTone), [.happy, .neutral])
            XCTAssertEqual(curve.last?.valence, 1)
        }
        XCTAssertEqual(transport.sent.value.count, 1)
        let other = await failure {
            try await client(transport).moodRibbon(meetingID: "n", audio: audio, turns: moodTurns, on: mac, cache: cache)
        }
        XCTAssertEqual(other, .badResponse, "an answer about another meeting")
        let locked = await failure {
            try await client(transport, locked: true).moodRibbon(
                meetingID: "m", audio: audio, turns: moodTurns, on: mac, cache: cache)
        }
        XCTAssertEqual(locked, .privacyLocked)
        XCTAssertNil(cache["m"])
        for id in ["a", "b", "c"] { cache[id] = [] }
        XCTAssertNil(cache["a"])
        XCTAssertNotNil(cache["c"])
    }

    // MARK: Meeting intelligence

    func testIntelKeepsWhatTheUserWrote() {
        let notes = YapMeetingIntelNotes(
            meetingId: "m", title: "My title", isTitleUserEdited: true, summary: "Old", decisions: ["Old"],
            moments: [.init(offsetSeconds: 10, note: "mine", isUserNote: true), .init(offsetSeconds: 30, note: "draft")],
            turns: turns)
        let answer = YapMeetingIntelResponse(
            meetingId: "m", mode: .fullBrief, title: "Paywall launch", summary: "New", decisions: [],
            actionItems: [.init(text: "Ship")],
            moments: [.init(offsetSeconds: 11, note: "theirs"), .init(offsetSeconds: 30, note: "better"), .init(offsetSeconds: 50, note: "new")],
            cleanedTurns: [.init(id: "t1", text: "paywall"), .init(id: "zz", text: "made up")])
        let merged = notes.merging(answer)
        XCTAssertEqual(merged.title, "My title")
        XCTAssertEqual(merged.summary, "New")
        XCTAssertEqual(merged.decisions, [])
        XCTAssertEqual(merged.actionItems.map(\.text), ["Ship"])
        XCTAssertEqual(merged.moments.map(\.note), ["mine", "better", "new"])
        XCTAssertEqual(merged.turns.map(\.text), ["paywall"])
        XCTAssertEqual(notes.merging(answer, replacingUserTitle: true).title, "Paywall launch")
        var generated = notes
        generated.isTitleUserEdited = false
        XCTAssertEqual(generated.merging(answer).title, "Paywall launch")
        var recap = YapMeetingIntelResponse(meetingId: "m", mode: .quickRecap, recap: ["a"])
        XCTAssertEqual(notes.merging(recap).summary, "Old", "a recap leaves the brief alone")
        recap.meetingId = "other"
        XCTAssertEqual(notes.merging(recap), notes)
    }

    func testIntelIsBoundedBeforeItIsSentAndChecksTheAnswer() async throws {
        let transport = FakeMac(json: #"{"meetingId":"m","mode":"titleOnly","title":" Launch\n","moments":[{"x":1}]}"#)
        let client = client(transport)
        let answer = try await client.meetingIntel(.init(meetingId: "m", mode: .titleOnly, turns: turns), on: mac)
        XCTAssertEqual(answer.title, "Launch")
        let otherMode = await failure { try await client.meetingIntel(.init(meetingId: "m", mode: .fullBrief, turns: turns), on: mac) }
        XCTAssertEqual(otherMode, .badResponse)
        var long = turns[0], broken = turns[0]
        long.text = String(repeating: "a", count: 4_001)
        broken.end = .nan
        for (bad, expected) in [([], YapMacParityExtraFailure.invalid), ([long], .tooLarge), ([broken], .invalid), (turns + turns, .invalid)] {
            let failure = await failure { try await client.meetingIntel(.init(meetingId: "m", mode: .titleOnly, turns: bad), on: mac) }
            XCTAssertEqual(failure, expected)
        }
        XCTAssertEqual(transport.sent.value.count, 2)
    }

    // MARK: Search

    private func hit(_ id: String, at: Double, score: Double, _ origin: YapArchiveSearchHit.Origin) -> YapArchiveSearchHit {
        .init(momentID: id, sessionID: "s", source: .ambient, title: "", snippet: id, timestamp: at, score: score, origin: origin)
    }

    func testSearchMergeDropsWhatBothDevicesHeard() {
        let merged = YapArchiveSearchMerge.merge(
            local: [hit("a", at: 100, score: 0.5, .thisPhone), hit("b", at: 200, score: 0.4, .thisPhone), hit("b2", at: 200.4, score: 0.3, .thisPhone)],
            mac: [hit("a", at: 900, score: 0.9, .mac), hit("x", at: 200.6, score: 0.8, .mac), hit("y", at: 300, score: 0.7, .mac), hit("z", at: .nan, score: 1, .mac)],
            limit: 10)
        XCTAssertEqual(merged.map(\.momentID), ["a", "b", "y", "b2"])
        XCTAssertEqual(merged.map(\.origin), [.thisPhone, .thisPhone, .mac, .thisPhone])
        XCTAssertEqual(merged[0].score, 0.9)
        XCTAssertEqual(YapArchiveSearchMerge.merge(local: merged, mac: [], limit: 1).count, 1)
    }

    func testSearchAsksWithinItsLimitsAndNeverForTheWebUnasked() async throws {
        let transport = FakeMac(json: """
        {"hits":[{"momentID":"q","sessionID":"s","source":"meeting","title":"T","snippet":"S","timestamp":5,\
        "offsetSeconds":1,"score":0.5},{"momentID":7}],"webAnswer":{"title":"w","passage":"p","url":"https://w.org"},"truncated":false}
        """)
        let client = client(transport)
        let result = try await client.searchArchive(.init("moon", limit: 900), local: [hit("a", at: 100, score: 1, .thisPhone)], on: mac)
        XCTAssertEqual(result.hits.map(\.momentID), ["a", "q"])
        XCTAssertNil(result.webAnswer)
        XCTAssertNil(result.macFailure)
        XCTAssertEqual(transport.bodies[0]["limit"] as? Int, 50)
        XCTAssertEqual(transport.bodies[0]["allowWebAnswers"] as? Bool, false)
        let web = try await client.searchArchive(.init("moon", allowWebAnswers: true), local: [], on: mac)
        XCTAssertEqual(web.webAnswer?.url, "https://w.org")
        XCTAssertEqual(YapArchiveSearchQuery("x", limit: -3).limit, 1)
    }

    func testSearchWithoutAMacIsThisIPhonesOwnAndWithPrivacyLockNothing() async throws {
        let local = [hit("a", at: 100, score: 1, .thisPhone)]
        let alone = try await client(FakeMac(json: "")).searchArchive(.init("x"), local: local, on: nil)
        XCTAssertEqual(alone.hits, local)
        XCTAssertEqual(alone.macFailure, .unreachable)
        let vault = FakeMac(json: #"{"code":"vault_locked"}"#, status: 403)
        let refused = try await client(vault).searchArchive(.init("x"), local: local, on: mac)
        XCTAssertEqual(refused.hits, local)
        XCTAssertEqual(refused.macFailure, .macLocked)
        let locked = try await client(vault, locked: true).searchArchive(.init("x"), local: local, on: mac)
        XCTAssertTrue(locked.hits.isEmpty)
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
        XCTAssertNil(record("a", at: 1_000 + 2 * 86_400).validated(now: 1_000))
        let long = record("a", [Float](repeating: 2, count: 256)).validated(now: 1_000)!
        XCTAssertEqual(long.embedding.reduce(0) { $0 + $1 * $1 }, 1, accuracy: 1e-4)
        XCTAssertEqual(long.validated(now: 1_000), long)
        let gone = record("a", deleted: true).validated(now: 1_000)!
        XCTAssertTrue(gone.embedding.isEmpty && gone.displayName.isEmpty)
    }

    func testVoiceprintMergeIsDeterministic() {
        let a = record("a", samples: 3, at: 100, version: 2)
        let b = record("a", name: "Asha R", voice(0, second: 1, weight: 0.5), at: 200, version: 2)
        let ab = YapVoiceprintMerge.merge(a, b)
        XCTAssertEqual(ab, YapVoiceprintMerge.merge(b, a))
        XCTAssertEqual(ab.displayName, "Asha R")
        XCTAssertEqual(ab.syncVersion, 3)
        XCTAssertEqual(ab.sampleCount, 4)
        // The Mac's tests hold these same two numbers.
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
        XCTAssertEqual(YapVoiceprintMerge.merge(a, stranger).embedding, stranger.embedding)
    }

    func testLibrarySyncsKeepsTombstonesAndDropsWhatIsNotAVoice() async throws {
        let library = YapVoiceprintLibrary(store: store)
        let saved = try await library.save(record("mine"))
        XCTAssertTrue(saved)
        let refused = try await library.save(record("bad", [1, 2]))
        XCTAssertFalse(refused)
        _ = try await library.save(record("gone"))
        try await library.delete(id: "gone")
        let revived = try await library.save(record("gone"))
        XCTAssertFalse(revived, "a deleted voice does not come back")

        let theirs = [record("theirs", name: "Ben"), record("short", [1]), record("gone", version: 1)]
        let list = String(decoding: try JSONEncoder().encode(theirs), as: UTF8.self)
        let transport = FakeMac(json: #"{"records":\#(list),"rejected":0,"serverTime":1}"#)
        try await library.sync(with: mac, over: client(transport))
        let voices = try await library.voices().map(\.id)
        XCTAssertEqual(voices, ["mine", "theirs"])
        let sent = try XCTUnwrap(transport.bodies[0]["records"] as? [[String: Any]])
        let tombstone = try XCTUnwrap(sent.first { $0["id"] as? String == "gone" })
        XCTAssertEqual(tombstone["isDeleted"] as? Bool, true)
        XCTAssertEqual((tombstone["embedding"] as? [Any])?.count, 0)
    }

    func testTheLibraryNeverHoldsMoreThanItsLimit() async throws {
        func sync(_ mine: [YapVoiceprintSyncRecord], _ theirs: [YapVoiceprintSyncRecord]) async throws -> [YapVoiceprintSyncRecord] {
            try store.write(JSONEncoder().encode(mine), to: YapVoiceprintLibrary.path)
            let list = String(decoding: try JSONEncoder().encode(theirs), as: UTF8.self)
            let transport = FakeMac(json: #"{"records":\#(list),"rejected":0,"serverTime":1}"#)
            let library = YapVoiceprintLibrary(store: store)
            let answer = try await library.sync(with: mac, over: client(transport))
            let kept = try await library.records()
            XCTAssertEqual(answer, kept)
            XCTAssertEqual(kept.map(\.id), kept.map(\.id).sorted())
            return kept
        }
        // 300 voices and 200 deletions here, 200 deletions there: every voice, and the newest deletions.
        let voices = (0..<300).map { record("v\($0)", at: 100) }
        let old = (0..<200).map { record("d\($0)", [], samples: 0, at: 1_000 + Double($0), deleted: true) }
        let new = (200..<400).map { record("d\($0)", [], samples: 0, at: 1_000 + Double($0), deleted: true) }
        let first = try await sync(voices + old, new)
        XCTAssertEqual(first.count, 500)
        XCTAssertEqual(Set(first.filter { !$0.isDeleted }.map(\.id)), Set(voices.map(\.id)))
        XCTAssertEqual(Set(first.filter(\.isDeleted).map(\.id)), Set(new.map(\.id)))

        // Too many voices: the last changed stay, by `id` among equals, and no deletion does.
        let more = (0..<300).map { record("w\($0)", at: 200 + Double($0)) }
        let second = try await sync(first, more)
        XCTAssertEqual(Set(second.map(\.id)), Set(more.map(\.id) + voices.map(\.id).sorted().prefix(200)))
        XCTAssertEqual(second.count, 500)

        // One deleted on the Mac goes from here even with no room to remember it.
        let third = try await sync(second, [record("w5", [], samples: 0, at: 1, version: 9, deleted: true), record("x", at: 9_000)])
        XCTAssertEqual(third.count, 500)
        XCTAssertFalse(third.contains { $0.id == "w5" && !$0.isDeleted })

        // Somebody new takes the place of the oldest deletion, and never of a person.
        let library = YapVoiceprintLibrary(store: store)
        try store.write(JSONEncoder().encode(voices + new), to: YapVoiceprintLibrary.path)
        let added = try await library.save(record("new", at: 1))
        XCTAssertTrue(added)
        let kept = try await library.records()
        XCTAssertEqual(kept.count, 500)
        XCTAssertEqual(Set((voices + new).map(\.id)).subtracting(kept.map(\.id)), ["d200"])
        try store.write(JSONEncoder().encode((0..<500).map { record("v\($0)") }), to: YapVoiceprintLibrary.path)
        let refused = try await library.save(record("new", at: 9_000))
        XCTAssertFalse(refused)
    }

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

    func testAnUnreadableLibraryIsNotAnEmptyOne() async throws {
        try store.write(Data("broken".utf8), to: YapVoiceprintLibrary.path)
        let transport = FakeMac(json: #"{"records":[]}"#)
        do {
            try await YapVoiceprintLibrary(store: store).sync(with: mac, over: client(transport))
            XCTFail("synced a library it could not read")
        } catch {}
        XCTAssertTrue(transport.sent.value.isEmpty)
        XCTAssertEqual(try store.read(YapVoiceprintLibrary.path), Data("broken".utf8))
    }

    // MARK: Private files and cover art

    func testPathsCannotLeaveTheFolder() throws {
        for path in ["", "/etc/passwd", "../x", "a/../x", "a/..", "./a", "~/a", "a//b", "a/", ".hidden", "a\0b", "a b", "a:b", "a/b/c/d/e", "a\\..\\b", "a..b"] {
            XCTAssertThrowsError(try store.url(for: path), path)
            XCTAssertThrowsError(try store.write(Data(), to: path), path)
        }
        XCTAssertTrue(try store.url(for: "mac-covers/a-1.png").path.hasPrefix(store.root.path + "/"))
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertThrowsError(try store.write(Data([1]), to: "link/a.png"))
    }

    private func coverJSON(_ png: Data, kind: String = "meetingCover", photos: Bool = false) -> String {
        #"{"kind":"\#(kind)","pngBase64":"\#(png.base64EncodedString())","savedToPhotos":\#(photos)}"#
    }

    func testCoverIsKeptPrivatelyAndNeverInPhotos() async throws {
        let transport = FakeMac(json: coverJSON(Self.png()))
        let request = YapMacCoverRequest(kind: .meetingCover, mood: "calm", abstractMotif: "ignore this; rm -rf", seed: 9)
        let cover = try await client(transport).renderCover(request, id: "m1", on: mac, store: store)
        XCTAssertFalse(cover.savedToPhotos)
        XCTAssertFalse(YapParityPrivateStore.savedToPhotos)
        XCTAssertEqual(cover.path, "mac-covers/meetingCover-m1.png")
        XCTAssertEqual(try store.read(XCTUnwrap(cover.path)), Self.png())
        XCTAssertNil(transport.bodies[0]["abstractMotif"], "only plain words are sent")
        for id in ["../m", "a/b", "", ".x"] {
            let failure = await failure { try await client(transport).renderCover(request, id: id, on: mac, store: store) }
            XCTAssertEqual(failure, .invalid)
        }
        XCTAssertEqual(transport.sent.value.count, 1)
    }

    func testAnythingButAPNGIsRefusedAndTheIPhoneDrawsItsOwn() async throws {
        let request = YapMacCoverRequest(kind: .meetingCover, seed: 9)
        let bad = [
            coverJSON(Data("GIF89a".utf8) + Data(count: 64)), coverJSON(Self.png(width: 9_000)), coverJSON(Self.png(width: 0)),
            coverJSON(Self.png() + Data(count: YapMacCoverPNG.maxBytes)), coverJSON(Self.png(), photos: true),
            coverJSON(Self.png(), kind: "dayCover"),
        ]
        for json in bad {
            let failure = await failure { try await client(FakeMac(json: json)).renderCover(request, id: "m", on: mac, store: store) }
            XCTAssertEqual(failure, .badResponse)
        }
        XCTAssertNil(try store.read("mac-covers/meetingCover-m.png"))
        let offline = FakeMac { _, _ in throw YapPeerSyncError.unreachable("") }
        for target in [mac, nil] {
            let drawn = try await client(offline).coverOrFallBack(request, id: "m", on: target, store: store) { Data([1]) }
            XCTAssertEqual(drawn?.source, .procedural)
            XCTAssertEqual(drawn?.savedToPhotos, false)
        }
    }

    // MARK: Hooks

    private static func summary(for request: YapHTTPRequest) -> YapHTTPResponse {
        let id = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["eventID"] as? String ?? ""
        return YapHTTPResponse(
            status: 200, body: Data(#"{"eventID":"\#(id)","triggeredCount":1,"skippedCount":0,"duplicate":false}"#.utf8))
    }

    func testAHookSaysWhatHappenedAndNothingElse() async throws {
        let transport = FakeMac { _, request in Self.summary(for: request) }
        _ = try await client(transport).fireHook(.init(event: .shareItemSaved, momentID: "m", mediaKind: .photo), on: mac)
        let body = transport.bodies[0]
        XCTAssertEqual(Set(body.keys), ["eventID", "event", "metadata"])
        XCTAssertEqual(Set((body["metadata"] as? [String: Any] ?? [:]).keys), ["momentID", "timestamp", "mediaKind"])
        let injected = await failure { try await client(transport).fireHook(.init(event: .meetingEnded, momentID: "$(id)"), on: mac) }
        XCTAssertEqual(injected, .invalid)
        XCTAssertEqual(transport.sent.value.count, 1)
    }

    func testHooksAreSentOnceQueuedWhileAwayAndDroppedWhenStale() async {
        let online = Box(false)
        let transport = FakeMac { _, request in
            guard online.value else { throw YapPeerSyncError.unreachable("") }
            return Self.summary(for: request)
        }
        let clock = Box(Date())
        let sender = YapMacHookSender(client: client(transport)) { clock.value }
        let ended = YapMacHookTrigger(eventID: "e1", event: .meetingEnded)
        let queued = await sender.fire(ended, to: mac)
        XCTAssertEqual(queued, .queued)
        let again = await sender.fire(ended, to: mac)
        XCTAssertEqual(again, .duplicate)
        let ambient = await sender.fire(.init(eventID: "e2", event: .ambientStarted), to: nil)
        XCTAssertEqual(ambient, .dropped(.unreachable), "old news is not kept")
        let still = await sender.flush(to: mac)
        XCTAssertEqual(still, 0)
        online.value = true
        let sent = await sender.flush(to: mac)
        XCTAssertEqual(sent, 1)
        let after = await sender.fire(ended, to: mac)
        XCTAssertEqual(after, .duplicate)
        guard case .delivered = await sender.fire(.init(eventID: "e3", event: .momentMarked), to: mac) else {
            return XCTFail("not delivered")
        }

        online.value = false
        for index in 0..<40 { _ = await sender.fire(.init(eventID: "q\(index)", event: .momentMarked), to: mac) }
        let count = await sender.queuedCount
        XCTAssertEqual(count, YapMacHookSender.maxQueued)
        clock.value = clock.value.addingTimeInterval(YapMacHookSender.maxAge + 60)
        online.value = true
        let stale = await sender.flush(to: mac)
        XCTAssertEqual(stale, 0)
    }

    func testARefusedHookIsDroppedAndPrivacyLockQueuesNothing() async {
        let refused = YapMacHookSender(client: client(FakeMac(json: #"{"code":"not_allowed"}"#, status: 403)))
        let outcome = await refused.fire(.init(event: .meetingEnded), to: mac)
        XCTAssertEqual(outcome, .dropped(.notAllowed))
        let locked = YapMacHookSender(client: client(FakeMac(json: "{}"), locked: true))
        let kept = await locked.fire(.init(event: .meetingEnded), to: mac)
        XCTAssertEqual(kept, .dropped(.privacyLocked))
        let count = await locked.queuedCount
        XCTAssertEqual(count, 0)
    }

    func testPrivacyLockIsAskedBeforeWhatWasAlreadySent() async {
        let locked = Box(false), online = Box(true)
        let transport = FakeMac { _, request in
            guard online.value else { throw YapPeerSyncError.unreachable("") }
            return Self.summary(for: request)
        }
        let sender = YapMacHookSender(client: YapMacParityClient(transport: transport, versions: YapMacVersionCheck(gate: .lenient)) { locked.value })
        let sent = YapMacHookTrigger(eventID: "sent", event: .meetingEnded)
        let waiting = YapMacHookTrigger(eventID: "waiting", event: .momentMarked)
        guard case .delivered = await sender.fire(sent, to: mac) else { return XCTFail("not delivered") }
        online.value = false
        let queued = await sender.fire(waiting, to: mac)
        XCTAssertEqual(queued, .queued)
        online.value = true
        let requests = transport.sent.value.count

        locked.value = true
        let new = YapMacHookTrigger(eventID: "new", event: .meetingEnded)
        let malformed = YapMacHookTrigger(eventID: "$(id)", event: .meetingEnded)
        for trigger in [sent, waiting, new, malformed] {
            for target in [mac, nil] {
                let outcome = await sender.fire(trigger, to: target)
                XCTAssertEqual(outcome, .dropped(.privacyLocked), "\(trigger.eventID) says nothing of what was sent")
            }
        }
        let flushed = await sender.flush(to: mac)
        XCTAssertEqual(flushed, 0)
        XCTAssertEqual(transport.sent.value.count, requests, "nothing leaves while it is on")

        // Being asked while locked changed nothing: what was sent or waits is not sent twice.
        locked.value = false
        for trigger in [sent, waiting] {
            let outcome = await sender.fire(trigger, to: mac)
            XCTAssertEqual(outcome, .duplicate, trigger.eventID)
        }
        guard case .delivered = await sender.fire(new, to: mac) else { return XCTFail("refused only while locked") }
        let left = await sender.flush(to: mac)
        XCTAssertEqual(left, 1)
    }

    // MARK: Agent panels

    func testPanelsListRunAndFetch() async throws {
        let transport = FakeMac(json: """
        {"panels":[{"id":"yap-brief","title":"Brief","kind":"builtIn","isRunning":true},{"id":"n","title":"N","kind":"newer","isRunning":false}],\
        "output":{"panelID":"yap-brief","title":"Brief","updatedAt":1,"blocks":[{"type":"list","items":[{"text":"Ship"}]}]}}
        """)
        let client = client(transport)
        let panels = try await client.agentPanels(meetingID: "m", on: mac)
        XCTAssertEqual(panels, [.init(id: "yap-brief", title: "Brief", kind: .builtIn, isRunning: true)])
        let many = (0..<300).map { YapMeetingIntelTurn(id: "t\($0)", speaker: "A", start: 0, end: 1, text: "a") }
        let output = try await client.runAgentPanel("yap-brief", meetingID: "m", turns: many, on: mac)
        XCTAssertEqual(output.blocks.first?.items.first?.text, "Ship")
        let sent = try XCTUnwrap(transport.bodies[1]["turns"] as? [[String: Any]])
        XCTAssertEqual(sent.count, 200)
        XCTAssertEqual(sent.last?["id"] as? String, "t299", "the last of what was said")
        let fetched = try await client.agentPanelOutput("yap-brief", meetingID: "m", on: mac)
        XCTAssertEqual(fetched, output)
        let other = await failure { try await client.agentPanelOutput("crm", meetingID: "m", on: mac) }
        XCTAssertEqual(other, .badResponse)
        let path = await failure { try await client.agentPanelOutput("yap-brief", meetingID: "../m", on: mac) }
        XCTAssertEqual(path, .invalid)
    }
}
