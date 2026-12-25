import CryptoKit
import Foundation
import XCTest
@testable import YapCore

final class YapMacParityClientTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let unlocked: YapMacParityPrivacyCheck = { .unlocked }
    private let locked: YapMacParityPrivacyCheck = { YapMacParityPrivacy(isLocked: true) }
    /// What is asked of a Mac before it is sent anything is in `YapSyncVersionGateTests`.
    private let lenient = YapMacVersionCheck(gate: .lenient)
    private var container = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent("yap-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: container)
    }

    // MARK: - Helpers

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private final class FakeMac: YapSyncTransport, @unchecked Sendable {
        /// Everything but the pings.
        let sent = Box<[(host: String, request: YapHTTPRequest)]>([])
        let pinged = Box<[String]>([])
        private let respond: @Sendable (String, YapHTTPRequest) async throws -> YapHTTPResponse
        private let ping: @Sendable (String) async throws -> Void

        init(
            _ respond: @escaping @Sendable (String, YapHTTPRequest) async throws -> YapHTTPResponse,
            ping: @escaping @Sendable (String) async throws -> Void = { _ in }
        ) {
            self.respond = respond
            self.ping = ping
        }

        var hosts: [String] { sent.value.map(\.host) }
        func body(_ index: Int) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: sent.value[index].request.body) as? [String: Any])
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            if request.path == "/v1/ping" {
                pinged.mutate { $0.append(endpoint.name) }
                try await ping(endpoint.name)
                return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapSyncPing(macName: "Mac", pairingActive: false)))
            }
            sent.mutate { $0.append((endpoint.name, request)) }
            return try await respond(endpoint.name, request)
        }
    }

    private static func reply(_ status: Int = 200, _ object: [String: Any]) -> YapHTTPResponse {
        YapHTTPResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    private func mac(_ host: String = "studio.local", token: String = "token") -> YapPairedMac {
        YapPairedMac(macName: "Mac Studio", token: token, lastHost: host)
    }

    private let everything = YapMacParityCapabilities(
        neuralTTS: true, ttsEngines: ["phonon", "caramel"], fluxImageGen: true, mlxEnrich: true, memoryAsk: true,
        __KEEP_MAKIMA_REMOTE__: true, openLoopClosure: true
    )

    private func fleet(
        _ macs: [YapPairedMac], _ capabilities: YapMacParityCapabilities? = nil, reachable: Bool = true, checkedAt: Date? = nil
    ) -> YapMacParityFleet {
        YapMacParityFleet(route: YapComputeRoute(macs: macs), statuses: macs.map {
            YapMacParityStatus(
                macID: $0.id, macName: $0.macName, capabilities: capabilities ?? everything,
                isReachable: reachable, checkedAt: checkedAt ?? now
            )
        })
    }

    private func files(in directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: container.appendingPathComponent(directory).path)) ?? [])
            .filter { !$0.hasPrefix("index.json") }
    }

    private static func png(width: UInt8 = 64, bytes: Int = 200) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + Array("IHDR".utf8))
        data.append(contentsOf: [0, 0, 0, width, 0, 0, 0, 64])
        data.append(Data(count: max(0, bytes - data.count)))
        return data
    }

    private static let wav = Data(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAVEfmt ".utf8) + [UInt8](repeating: 0, count: 84))

    // MARK: - Capabilities

    func testCapabilitiesReadFlagsObjectsAndOldMacs() throws {
        let nested = #"{"enabled":true,"parity":{"neuralTTS":{"available":true},"ttsEngines":["Phonon",{"id":"caramel","available":false}],"fluxImageGen":{"available":false,"reason":"not_installed"},"mlxEnrich":true,"memoryAsk":"yes"}}"#
        let read = try XCTUnwrap(YapMacParityCapabilities.read(from: Data(nested.utf8)))
        XCTAssertEqual(read, YapMacParityCapabilities(neuralTTS: true, ttsEngines: ["phonon"], mlxEnrich: true, reasons: ["fluxImageGen": "not_installed"]))

        let flat = try XCTUnwrap(YapMacParityCapabilities.read(from: Data(#"{"enabled":true,"neuralTTS":true,"ttsEngines":["caramel"]}"#.utf8)))
        XCTAssertEqual(flat.ttsEngines, ["caramel"])
        XCTAssertNil(YapMacParityCapabilities.read(from: Data(#"{"enabled":true,"macName":"Old"}"#.utf8)))

        let again = try JSONDecoder().decode(YapMacParityCapabilities.self, from: JSONEncoder().encode(everything))
        XCTAssertEqual(again, everything)
    }

    func testEveryFeatureIsReadFromItsOwnFlag() throws {
        for feature in YapMacParityFeature.allCases {
            let read = try XCTUnwrap(YapMacParityCapabilities.read(from: Data("{\"parity\":{\"\(feature.rawValue)\":true}}".utf8)))
            XCTAssertEqual(YapMacParityFeature.allCases.filter(read.supports), [feature])
        }
    }

    func testReadinessNeedsAFreshCheckAReachableMacAndTheFeature() {
        var status = YapMacParityStatus(macID: UUID(), macName: "Mac", capabilities: everything, checkedAt: now)
        XCTAssertTrue(status.isMacReady(for: .neuralTTS, now: now.addingTimeInterval(YapMacParityStatus.freshness)))
        XCTAssertFalse(status.isMacReady(for: .neuralTTS, now: now.addingTimeInterval(YapMacParityStatus.freshness + 1)))
        XCTAssertEqual(status.unavailability(for: .neuralTTS, now: now.addingTimeInterval(-60)), .notChecked)
        XCTAssertEqual(status.unavailability(for: .hooksTrigger, now: now), .featureMissing)
        status.isReachable = false
        XCTAssertEqual(status.unavailability(for: .neuralTTS, now: now), .offline)
        status.isReachable = true
        status.capabilities = nil
        XCTAssertEqual(status.unavailability(for: .neuralTTS, now: now), .updateMac)
        status.capabilities = YapMacParityCapabilities(reasons: ["memoryAsk": "vault_locked", "__KEEP_MAKIMA_REMOTE__": "screen_locked", "fluxImageGen": "not_installed"])
        XCTAssertEqual(status.unavailability(for: .memoryAsk, now: now), .vaultLocked)
        XCTAssertEqual(status.unavailability(for: .__KEEP_MAKIMA_REMOTE__, now: now), .screenLocked)
        XCTAssertEqual(status.unavailability(for: .fluxImageGen, now: now), .featureMissing)
        status.capabilities = everything
        status.refusal = .disabled
        XCTAssertEqual(status.unavailability(for: .mlxEnrich, now: now), .disabled)
        XCTAssertTrue(status.isMacReady(for: .__KEEP_MAKIMA_REMOTE__, now: now), "Makima has its own switch")
    }

    func testStatusCheckReadsTheMacsAnswer() async {
        let mac = mac()
        let answers = Box(Self.reply(200, ["enabled": true, "parity": ["neuralTTS": true]]))
        let api = YapMacParityAPI(transport: FakeMac { _, _ in answers.value }, versions: lenient)
        let good = await api.status(of: mac)
        XCTAssertTrue(good.isMacReady(for: .neuralTTS))
        XCTAssertEqual(good.endpoint?.name, "studio.local")
        answers.value = Self.reply(200, ["enabled": false, "parity": ["neuralTTS": true]])
        let off = await api.status(of: mac)
        XCTAssertEqual(off.unavailability(for: .neuralTTS), .disabled)
        let away = await YapMacParityAPI(transport: FakeMac { _, _ in throw YapPeerSyncError.unreachable("") }, versions: lenient).status(of: mac)
        XCTAssertEqual(away.unavailability(for: .neuralTTS), .offline)
    }

    // MARK: - Speech

    private func speech(_ transport: FakeMac, privacy: YapMacParityPrivacyCheck? = nil) -> YapRemoteSpeechRouter {
        YapRemoteSpeechRouter(
            api: YapMacParityAPI(transport: transport, versions: lenient), cache: YapAudioBriefingCache(containerURL: container),
            privacy: privacy ?? unlocked
        )
    }

    func testEachPurposeGetsItsEngine() {
        let router = speech(FakeMac { _, _ in Self.reply(200, [:]) })
        let mac = mac()
        for (purpose, engine) in [(YapSpeechPurpose.whisper, "phonon"), (.hearIt, "phonon"), (.readAloud, "caramel")] {
            XCTAssertEqual(
                router.route(YapSpeechRequest(text: "Hello", purpose: purpose), fleet: fleet([mac]), now: now),
                .mac(macID: mac.id, engine: engine)
            )
        }
        let caramelOnly = YapMacParityCapabilities(neuralTTS: true, ttsEngines: ["caramel"])
        XCTAssertEqual(
            router.route(YapSpeechRequest(text: "Hi", purpose: .whisper), fleet: fleet([mac], caramelOnly), now: now),
            .onDeviceVoice(.featureMissing)
        )
        XCTAssertEqual(
            router.route(YapSpeechRequest(text: "Hallo", purpose: .readAloud, language: "de-DE"), fleet: fleet([mac]), now: now),
            .onDeviceVoice(.featureMissing)
        )
    }

    func testAMacSpeaksWhenItCan() async throws {
        let transport = FakeMac { _, _ in
            Self.reply(200, ["audioBase64": Self.wav.base64EncodedString(), "sampleRate": 24_000, "durationSeconds": 1.5, "engine": "phonon", "playbackRate": 2])
        }
        let outcome = await speech(transport).speak(YapSpeechRequest(text: " Hello ", purpose: .whisper, speed: 9), fleet: fleet([mac()]), now: now)
        guard case .mac(let spoken) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(spoken.audio, Self.wav)
        XCTAssertEqual(spoken.format, .wav)
        XCTAssertEqual(spoken.playbackRate, 2, "Phonon has one speed")
        let body = try transport.body(0)
        XCTAssertEqual(transport.sent.value[0].request.path, "/v1/compute/speak")
        XCTAssertEqual(transport.sent.value[0].request.headers["Authorization"], "Bearer token")
        XCTAssertEqual(body["text"] as? String, "Hello")
        XCTAssertEqual(body["engine"] as? String, "phonon")
        XCTAssertEqual(body["speed"] as? Double, 2)
        XCTAssertEqual(body["language"] as? String, "en")
        XCTAssertTrue(files(in: YapAudioBriefingCache.directoryName).isEmpty, "a whisper is not kept")
    }

    func testEveryTroubleFallsBackToTheVoiceHere() async {
        let request = YapSpeechRequest(text: "Hello", purpose: .hearIt)
        let cases: [(YapMacParityFailure, @Sendable () throws -> YapHTTPResponse)] = [
            (.offline, { throw YapPeerSyncError.unreachable("") }),
            (.timeout, { throw YapPeerSyncError.timedOut }),
            (.busy, { Self.reply(503, ["code": "busy"]) }),
            (.featureMissing, { Self.reply(503, ["code": "unavailable"]) }),
            (.updateMac, { Self.reply(404, [:]) }),
            (.server(500), { Self.reply(500, [:]) }),
            (.badResponse, { Self.reply(200, ["audioBase64": Data("not audio at all".utf8).base64EncodedString()]) }),
            (.badResponse, { YapHTTPResponse(status: 200, body: Data("<html>".utf8)) })
        ]
        for (reason, answer) in cases {
            let outcome = await speech(FakeMac { _, _ in try answer() }).speak(request, fleet: fleet([mac()]), now: now)
            XCTAssertEqual(outcome, .onDeviceVoice(text: "Hello", reason: reason))
        }
    }

    func testNothingIsSentToAMacThatIsNotThere() async {
        let transport = FakeMac { _, _ in Self.reply(200, [:]) }
        let router = speech(transport)
        let request = YapSpeechRequest(text: "Hello", purpose: .hearIt)
        let away = await router.speak(request, fleet: fleet([mac()], reachable: false), now: now)
        XCTAssertEqual(away, .onDeviceVoice(text: "Hello", reason: .offline))
        let stale = await router.speak(request, fleet: fleet([mac()], checkedAt: now.addingTimeInterval(-600)), now: now)
        XCTAssertEqual(stale, .onDeviceVoice(text: "Hello", reason: .notChecked))
        let none = await router.speak(request, fleet: .none, now: now)
        XCTAssertEqual(none, .onDeviceVoice(text: "Hello", reason: .noMac))
        let empty = await router.speak(YapSpeechRequest(text: "  ", purpose: .hearIt), fleet: fleet([mac()]), now: now)
        XCTAssertEqual(empty, .silent)
        XCTAssertTrue(transport.sent.value.isEmpty)
    }

    func testAQuietMacIsNotWaitedForPastTheDeadline() async {
        // Pays no attention to the timeout it is given.
        let transport = FakeMac { _, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return Self.reply(200, [:])
        }
        let started = Date()
        let outcome = await speech(transport).speak(YapSpeechRequest(text: "Hello", purpose: .whisper), fleet: fleet([mac()]), now: now)
        XCTAssertEqual(outcome, .onDeviceVoice(text: "Hello", reason: .timeout))
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
    }

    func testTheNextMacIsAskedBeforeFallingBack() async {
        let transport = FakeMac { host, _ in
            if host == "one.local" { return Self.reply(503, ["code": "busy"]) }
            return Self.reply(200, ["audioBase64": Self.wav.base64EncodedString()])
        }
        let outcome = await speech(transport).speak(
            YapSpeechRequest(text: "Hello", purpose: .hearIt), fleet: fleet([mac("one.local"), mac("two.local")]), now: now
        )
        guard case .mac = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(transport.hosts, ["one.local", "two.local"])
    }

    func testPrivacyLockKeepsSpeechHereUnlessAllowed() async {
        let transport = FakeMac { _, _ in Self.reply(200, ["audioBase64": Self.wav.base64EncodedString()]) }
        let request = YapSpeechRequest(text: "Secret", purpose: .hearIt)
        let blocked = await speech(transport, privacy: locked).speak(request, fleet: fleet([mac()]), now: now)
        XCTAssertEqual(blocked, .onDeviceVoice(text: "Secret", reason: .privacyLocked))
        XCTAssertTrue(transport.sent.value.isEmpty)
        let allowed = await speech(transport, privacy: { YapMacParityPrivacy(isLocked: true, allowsOffloadWhileLocked: true) })
            .speak(request, fleet: fleet([mac()]), now: now)
        guard case .mac = allowed else { return XCTFail("\(allowed)") }
    }

    func testPrivacyLockComingOnMeanwhileDropsTheAnswer() async {
        let isLocked = Box(false)
        let transport = FakeMac { _, _ in
            isLocked.value = true
            return Self.reply(200, ["audioBase64": Self.wav.base64EncodedString()])
        }
        let outcome = await speech(transport, privacy: { YapMacParityPrivacy(isLocked: isLocked.value) })
            .speak(YapSpeechRequest(text: "Article", purpose: .readAloud), fleet: fleet([mac()]), now: now)
        XCTAssertEqual(outcome, .onDeviceVoice(text: "Article", reason: .privacyLocked))
        XCTAssertTrue(files(in: YapAudioBriefingCache.directoryName).isEmpty)
    }

    func testAReadAloudIsKeptPrivatelyAndHeardAgainWithoutAMac() async throws {
        let transport = FakeMac { _, _ in Self.reply(200, ["audioBase64": Self.wav.base64EncodedString(), "engine": "caramel"]) }
        let request = YapSpeechRequest(text: "A long article", purpose: .readAloud, title: "The Title")
        _ = await speech(transport).speak(request, fleet: fleet([mac()]), now: now)
        let again = await speech(transport).speak(request, fleet: .none, now: now.addingTimeInterval(60))
        guard case .cached(let briefing, let url) = again else { return XCTFail("\(again)") }
        XCTAssertEqual(transport.sent.value.count, 1)
        XCTAssertEqual(try Data(contentsOf: url), Self.wav)
        XCTAssertFalse(briefing.savedToPhotos)
        XCTAssertNotNil(YapPrivateRelativePath.validated(briefing.relativePath))
        XCTAssertEqual(briefing.shownTitle(.unlocked), "The Title")
        XCTAssertEqual(briefing.shownTitle(locked()), YapMacParityPrivacy.redactedText)
        XCTAssertNil(YapAudioBriefingCache(containerURL: container).store.url(for: briefing, privacy: locked()))
    }

    func testTheBriefingCacheStaysInItsBudget() throws {
        let cache = YapAudioBriefingCache(containerURL: container, maxEntries: 10, maxBytes: Self.wav.count * 2)
        let speech = YapMacSpeech(audio: Self.wav, format: .wav, engine: "caramel", macName: "Mac")
        let requests = (0..<3).map { YapSpeechRequest(text: "Piece \($0)", purpose: .readAloud) }
        for (index, request) in requests.enumerated() {
            if index == 2 { XCTAssertNotNil(cache.find(requests[0], privacy: .unlocked, now: now.addingTimeInterval(10))) }
            _ = try cache.save(speech, for: request, now: now.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(cache.store.index().totalBytes, Self.wav.count * 2)
        XCTAssertEqual(files(in: YapAudioBriefingCache.directoryName).count, 2)
        XCTAssertNotNil(cache.find(requests[0], privacy: .unlocked, now: now), "heard last, so it stays")
        XCTAssertNil(cache.find(requests[1], privacy: .unlocked, now: now))
        cache.store.removeAll()
        XCTAssertTrue(files(in: YapAudioBriefingCache.directoryName).isEmpty)
    }

    func testLongTextsAreCutAtSentencesAndLoseNothing() {
        let text = (1...200).map { "Sentence number \($0) has a few words in it." }.joined(separator: " ")
        let pieces = YapRemoteSpeechRouter.pieces(of: text, limit: 500)
        XCTAssertTrue(pieces.allSatisfy { $0.utf16.count <= 500 && $0.hasSuffix(".") })
        XCTAssertEqual(pieces.joined(separator: " "), text)
        let emoji = String(repeating: "👩‍👩‍👧‍👦", count: 40)
        XCTAssertEqual(YapRemoteSpeechRouter.pieces(of: emoji, limit: 100).joined(), emoji)
        XCTAssertEqual(YapRemoteSpeechRouter.pieces(of: "  "), [])
    }

    // MARK: - Private Paths

    func testPathsThatLeaveTheContainerAreRefused() throws {
        for path in ["", "/etc/passwd", "../a", "a/../b", "a/..", "./a", "a//b", "a/", "~/a", "a\\b", "file:a", "%2e%2e/a", "a\0b", "a\nb"] {
            XCTAssertNil(YapPrivateRelativePath.validated(path), path)
        }
        XCTAssertEqual(YapPrivateRelativePath.validated("mac-stickers/a..b.png"), "mac-stickers/a..b.png")
        let outside = container.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: container.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertNil(YapPrivateRelativePath.resolve("link/a.png", in: container))
        XCTAssertNotNil(YapPrivateRelativePath.resolve("mac-stickers/a.png", in: container))
    }

    func testAnIndexThatNamesAPathOutsideIsNotFollowed() throws {
        func sticker(_ path: String) -> YapSticker {
            YapSticker(id: UUID(), style: .sticker, prompt: "p", relativePath: path, byteCount: 1, width: 1, height: 1, createdAt: now, lastUsedAt: now)
        }
        let index = YapPrivateMediaIndex(entries: [sticker("../secret"), sticker("/etc/hosts"), sticker("mac-stickers/a.png")])
        XCTAssertEqual(index.entries.map(\.relativePath), ["mac-stickers/a.png"])
        let store = stickers(FakeMac { _, _ in Self.reply(200, [:]) }).store
        try Data([1]).write(to: container.appendingPathComponent("other.json"))
        XCTAssertNil(store.url(for: sticker("other.json"), privacy: .unlocked))
        XCTAssertThrowsError(try store.add(sticker("elsewhere/a.png"), data: Data([1])))
    }

    /// A folder outside the container with an index in it, so that a store that followed a
    /// link there would find everything else to be a stray.
    private func decoy() throws -> (url: URL, contents: () -> [String: Data]) {
        let url = container.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(#"{"entries":[]}"#.utf8).write(to: url.appendingPathComponent("index.json"))
        try Data("keep".utf8).write(to: url.appendingPathComponent("holiday.png"))
        return (url, {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            return Dictionary(uniqueKeysWithValues: names.map { ($0, (try? Data(contentsOf: url.appendingPathComponent($0))) ?? Data()) })
        })
    }

    private func sticker(_ name: String = "holiday.png") -> YapSticker {
        YapSticker(
            id: UUID(), style: .sticker, prompt: "p", relativePath: "\(YapRemoteStickerClient.directoryName)/\(name)",
            byteCount: 1, width: 1, height: 1, createdAt: now, lastUsedAt: now
        )
    }

    func testAStoreWhoseFolderIsALinkTouchesNothing() throws {
        let decoy = try decoy(), before = decoy.contents()
        XCTAssertEqual(before.count, 2)
        try FileManager.default.createSymbolicLink(
            at: container.appendingPathComponent(YapRemoteStickerClient.directoryName), withDestinationURL: decoy.url
        )
        let store = stickers(FakeMac { _, _ in Self.reply(200, [:]) }).store
        store.removeStrays()
        XCTAssertEqual(decoy.contents(), before)
        for name in ["holiday.png", "new.png"] {
            XCTAssertThrowsError(try store.add(sticker(name), data: Data([1])))
            XCTAssertNil(store.url(for: sticker(name), privacy: .unlocked))
        }
        store.touch(UUID(), at: now)
        store.remove(UUID())
        store.removeAll()
        XCTAssertEqual(decoy.contents(), before)
    }

    func testAFolderThatIsALinkToNowhereIsNotMade() throws {
        let nowhere = container.appendingPathComponent("nowhere")
        try FileManager.default.createSymbolicLink(
            at: container.appendingPathComponent(YapRemoteStickerClient.directoryName), withDestinationURL: nowhere
        )
        let store = stickers(FakeMac { _, _ in Self.reply(200, [:]) }).store
        XCTAssertThrowsError(try store.add(sticker(), data: Data([1])))
        store.removeStrays()
        XCTAssertFalse(FileManager.default.fileExists(atPath: nowhere.path))
    }

    func testLinksInsideAStoreAreNotFollowed() throws {
        let decoy = try decoy(), before = decoy.contents()
        let store = stickers(FakeMac { _, _ in Self.reply(200, [:]) }).store
        let kept = sticker("kept.png")
        try store.add(kept, data: Data([1]))
        let folder = container.appendingPathComponent(YapRemoteStickerClient.directoryName)
        try Data([2]).write(to: folder.appendingPathComponent("stray.png"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("folder"), withDestinationURL: decoy.url)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.png"), withDestinationURL: decoy.url.appendingPathComponent("holiday.png")
        )
        XCTAssertThrowsError(try store.add(sticker("link.png"), data: Data([1])))
        store.removeStrays()
        XCTAssertEqual(Set(files(in: YapRemoteStickerClient.directoryName)), ["kept.png", "folder", "link.png"])
        XCTAssertEqual(decoy.contents(), before)

        // The index, and then its lock, lead out.
        for name in ["index.json", "index.json.lock"] {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: decoy.url.appendingPathComponent(name))
            XCTAssertThrowsError(try store.add(sticker("new.png"), data: Data([1])), name)
            store.removeAll()
            XCTAssertEqual(decoy.contents(), before, name)
            XCTAssertEqual(Set(files(in: YapRemoteStickerClient.directoryName)), ["kept.png", "folder", "link.png"], name)
            try FileManager.default.removeItem(at: url)
        }
    }

    func testTheQueueAndThePromisesDoNotFollowALinkEither() throws {
        let decoy = try decoy(), before = decoy.contents()
        try FileManager.default.createSymbolicLink(at: container.appendingPathComponent("mac-parity"), withDestinationURL: decoy.url)
        XCTAssertThrowsError(try YapEnrichmentQueueStore(containerURL: container).enqueue(pending("a")))
        XCTAssertThrowsError(try tracker(FakeMac { _, _ in Self.reply(200, [:]) }).merge([loop()]))
        XCTAssertEqual(decoy.contents(), before)
    }

    // MARK: - Stickers

    private func stickers(_ transport: FakeMac, privacy: YapMacParityPrivacyCheck? = nil) -> YapRemoteStickerClient {
        YapRemoteStickerClient(api: YapMacParityAPI(transport: transport, versions: lenient), containerURL: container, privacy: privacy ?? unlocked)
    }

    func testAStickerIsMadeAndKeptOutOfPhotos() async throws {
        let transport = FakeMac { _, _ in Self.reply(200, ["pngBase64": Self.png().base64EncodedString(), "seed": 7]) }
        let client = stickers(transport)
        let sticker = try await client.make("  a red fox  ", style: .sticker, fleet: fleet([mac()]), now: now).get()
        XCTAssertFalse(sticker.savedToPhotos)
        XCTAssertEqual([sticker.width, sticker.height], [64, 64])
        XCTAssertEqual(sticker.seed, 7)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(client.store.url(for: sticker, privacy: .unlocked))), Self.png())
        XCTAssertNil(client.store.url(for: sticker, privacy: locked()))
        XCTAssertEqual(sticker.shownPrompt(locked()), YapMacParityPrivacy.redactedText)
        XCTAssertEqual(client.store.index().entries, [sticker])
        XCTAssertEqual(try transport.body(0)["prompt"] as? String, "a red fox")
        XCTAssertEqual(transport.sent.value[0].request.path, "/v1/compute/image")
    }

    func testPromptsAreCheckedBeforeAnythingIsSent() async {
        let transport = FakeMac { _, _ in Self.reply(200, [:]) }
        let client = stickers(transport)
        for (prompt, error) in [(" \n ", YapStickerError.emptyPrompt), (String(repeating: "a", count: 501), .promptTooLong)] {
            let result = await client.make(prompt, style: .sticker, fleet: fleet([mac()]), now: now)
            XCTAssertEqual(result, .failure(error))
        }
        XCTAssertEqual(YapRemoteStickerClient.validatedPrompt(String(repeating: "a", count: 500)), .success(String(repeating: "a", count: 500)))
        XCTAssertTrue(transport.sent.value.isEmpty)
    }

    func testOnlyARealPNGOfASensibleSizeIsTaken() async {
        XCTAssertNotNil(YapPNG.size(of: Self.png(bytes: YapPNG.maxBytes)))
        var jpeg = Self.png()
        jpeg.replaceSubrange(0..<4, with: [0xFF, 0xD8, 0xFF, 0xE0])
        var huge = Self.png()
        huge.replaceSubrange(16..<20, with: [0x7F, 0xFF, 0xFF, 0xFF])
        for bad in [Data(), Data([0x89, 0x50, 0x4E, 0x47]), jpeg, huge, Self.png(width: 0), Self.png(bytes: YapPNG.maxBytes + 1)] {
            XCTAssertNil(YapPNG.size(of: bad))
            let transport = FakeMac { _, _ in Self.reply(200, ["pngBase64": bad.base64EncodedString()]) }
            let result = await stickers(transport).make("a fox", style: .ambientCard, fleet: fleet([mac()]), now: now)
            XCTAssertEqual(result, .failure(.invalidImage))
        }
        let traversal = FakeMac { _, _ in Self.reply(200, ["pngBase64": Self.png().base64EncodedString(), "filename": "../../a.png"]) }
        let result = await stickers(traversal).make("a fox", style: .sticker, fleet: fleet([mac()]), now: now)
        XCTAssertEqual(result, .failure(.invalidImage))
        XCTAssertTrue(files(in: YapRemoteStickerClient.directoryName).isEmpty)
    }

    func testStickersSayWhyThereAreNone() {
        let client = stickers(FakeMac { _, _ in Self.reply(200, [:]) })
        XCTAssertNil(client.unavailability(in: fleet([mac()]), now: now))
        let away = client.unavailability(in: fleet([mac()], reachable: false), now: now)
        XCTAssertEqual(away, .unavailable(.offline))
        XCTAssertEqual(away?.message(macName: "Mac Studio")?.hasPrefix("Can’t reach Mac Studio."), true)
        let missing = client.unavailability(in: fleet([mac()], YapMacParityCapabilities()), now: now)
        XCTAssertEqual(missing?.message(macName: "Mac Studio")?.contains("FLUX.2 isn’t installed on Mac Studio"), true)
        XCTAssertEqual(client.unavailability(in: .none, now: now), .unavailable(.noMac))
        XCTAssertEqual(stickers(FakeMac { _, _ in Self.reply(200, [:]) }, privacy: locked).unavailability(in: fleet([mac()]), now: now), .unavailable(.privacyLocked))
    }

    // MARK: - Enrichment

    private func enrichment(
        _ transport: FakeMac, privacy: YapMacParityPrivacyCheck? = nil, clock: Box<Date>? = nil
    ) -> YapRemoteEnrichmentClient {
        let clock = clock ?? Box(now)
        return YapRemoteEnrichmentClient(
            api: YapMacParityAPI(transport: transport, versions: lenient), queue: YapEnrichmentQueueStore(containerURL: container),
            privacy: privacy ?? unlocked, now: { clock.value }
        )
    }

    private func pending(_ id: String, text: String = "The best ramen in town is at Kiku.") -> YapPendingEnrichment {
        YapPendingEnrichment(id: id, kind: .reel, title: "Ramen", text: text, enqueuedAt: now)
    }

    func testTheQueueOutlivesTheAppAndIsBounded() throws {
        let store = YapEnrichmentQueueStore(containerURL: container, maxItems: 3)
        for id in ["a", "b", "c"] { XCTAssertEqual(try store.enqueue(pending(id)), []) }
        try store.enqueue(pending("b", text: "Another text"))
        XCTAssertEqual(YapEnrichmentQueueStore(containerURL: container).items().map(\.id), ["a", "c", "b"])
        XCTAssertEqual(try store.enqueue(pending("d")), ["a"])
        XCTAssertEqual(try store.enqueue(pending("e", text: " ")), [])
        XCTAssertEqual(store.items().map(\.id), ["c", "b", "d"])
        let small = YapEnrichmentQueueStore(containerURL: container, maxBytes: 280)
        XCTAssertEqual(try small.enqueue(pending("f", text: String(repeating: "x", count: 250))), ["c", "b", "d"])
        XCTAssertEqual(pending("g", text: String(repeating: "x", count: 40_000)).text.count, 32_000)
    }

    func testSavingFromSeveralPlacesAtOnceLosesNothing() throws {
        let container = container, now = now
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            let store = YapEnrichmentQueueStore(containerURL: container)
            _ = try? store.enqueue(YapPendingEnrichment(id: "\(index)", kind: .link, title: "", text: "words", enqueuedAt: now))
        }
        XCTAssertEqual(Set(YapEnrichmentQueueStore(containerURL: container).items().map(\.id)).count, 40)
    }

    func testOneUnreadableItemDoesNotCostTheQueue() throws {
        let store = YapEnrichmentQueueStore(containerURL: container)
        try store.enqueue(pending("a"))
        let url = container.appendingPathComponent("mac-parity/\(YapEnrichmentQueueStore.fileName)")
        var list = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any])
        list.insert(["id": 4], at: 0)
        try JSONSerialization.data(withJSONObject: list).write(to: url)
        try store.enqueue(pending("b"))
        XCTAssertEqual(store.items().map(\.id), ["a", "b"])
    }

    func testTheQueueWaitsForAMacAndThenDrains() async throws {
        let transport = FakeMac { _, _ in
            Self.reply(200, [
                "takeaway": " Kiku has the\nbest ramen. ", "quotes": ["the best ramen in town", "I love it here"],
                "entities": ["Kiku", "kiku", ""], "suggestedShelf": "Places", "actionItems": ["Book Kiku", 4]
            ])
        }
        let client = enrichment(transport)
        try client.queue.enqueue(pending("a"))
        let fleets = Box(fleet([mac()], reachable: false))
        let saved = Box<[String: YapEnrichment]>([:])
        let away = await client.drain(fleet: { fleets.value }, save: { _, _ in true })
        XCTAssertEqual(away.stoppedBy, .offline)
        XCTAssertEqual(client.queue.items().first?.attempts, 0, "a Mac that is away is not the item's fault")
        XCTAssertTrue(transport.sent.value.isEmpty)

        fleets.value = fleet([mac()])
        let report = await client.drain(fleet: { fleets.value }, save: { id, answer in saved.mutate { $0[id] = answer }; return true })
        XCTAssertEqual(report, YapEnrichmentDrainReport(enriched: ["a"]))
        XCTAssertTrue(client.queue.items().isEmpty)
        let answer = try XCTUnwrap(saved.value["a"])
        XCTAssertEqual(answer.takeaway, "Kiku has the best ramen.")
        XCTAssertEqual(answer.quotes, ["the best ramen in town"], "a quote that is not in the text is made up")
        XCTAssertEqual(answer.entities, ["Kiku"])
        XCTAssertEqual(answer.suggestedShelf, .places)
        XCTAssertEqual(answer.actionItems, ["Book Kiku"])
        XCTAssertEqual(try transport.body(0)["kind"] as? String, "reel")
    }

    func testAFailingItemBacksOffThenIsGivenUpWithoutHoldingUpOthers() async throws {
        let transport = FakeMac { _, request in
            String(decoding: request.body, as: UTF8.self).contains("poison")
                ? Self.reply(500, [:]) : Self.reply(200, ["takeaway": "Fine."])
        }
        let clock = Box(now)
        let client = enrichment(transport, clock: clock)
        try client.queue.enqueue(pending("bad", text: "poison"))
        try client.queue.enqueue(pending("good"))
        let mac = mac()
        let fresh: @Sendable () async -> YapMacParityFleet = { [everything] in
            YapMacParityFleet(route: YapComputeRoute(macs: [mac]), statuses: [
                YapMacParityStatus(macID: mac.id, macName: "Mac", capabilities: everything, checkedAt: clock.value)
            ])
        }
        let first = await client.drain(fleet: fresh, save: { _, _ in true })
        XCTAssertEqual(first, YapEnrichmentDrainReport(enriched: ["good"]))
        let sent = transport.sent.value.count
        _ = await client.drain(fleet: fresh, save: { _, _ in true })
        XCTAssertEqual(transport.sent.value.count, sent, "not due yet")
        for attempt in 2...YapEnrichmentQueueStore.maxAttempts {
            clock.mutate { $0.addTimeInterval(YapEnrichmentQueueStore.retryDelay(after: attempt - 1)) }
            let report = await client.drain(fleet: fresh, save: { _, _ in true })
            XCTAssertEqual(report.gaveUp, attempt == YapEnrichmentQueueStore.maxAttempts ? ["bad"] : [])
        }
        XCTAssertTrue(client.queue.items().isEmpty)
        XCTAssertEqual((1...6).map(YapEnrichmentQueueStore.retryDelay), [60, 300, 1_800, 7_200, 21_600, 21_600])
    }

    func testAnAnswerThatCouldNotBeSavedIsAskedForAgain() async throws {
        let client = enrichment(FakeMac { _, _ in Self.reply(200, ["takeaway": "Fine."]) })
        try client.queue.enqueue(pending("a"))
        let fleet = fleet([mac()])
        let report = await client.drain(fleet: { fleet }, save: { _, _ in false })
        XCTAssertEqual(report.enriched, [])
        XCTAssertEqual(client.queue.items().map(\.attempts), [1])
    }

    func testAnItemChangedMeanwhileDropsTheOldAnswer() async throws {
        let queue = YapEnrichmentQueueStore(containerURL: container)
        let newer = pending("a", text: "A newer text")
        let calls = Box(0)
        let client = enrichment(FakeMac { _, _ in
            calls.mutate { $0 += 1 }
            if calls.value == 1 { try queue.enqueue(newer) }
            return Self.reply(200, ["takeaway": "Answer \(calls.value)"])
        })
        try queue.enqueue(pending("a"))
        let fleet = fleet([mac()])
        let saved = Box<[String?]>([])
        _ = await client.drain(fleet: { fleet }, save: { _, answer in saved.mutate { $0.append(answer.takeaway) }; return true })
        XCTAssertEqual(saved.value, ["Answer 2"])
    }

    func testPrivacyLockHaltsTheQueueAndQuestions() async throws {
        let transport = FakeMac { _, _ in Self.reply(200, ["takeaway": "x", "answer": "x"]) }
        let client = enrichment(transport, privacy: locked)
        try client.queue.enqueue(pending("a"))
        let fleet = fleet([mac()])
        let report = await client.drain(fleet: { fleet }, save: { _, _ in true })
        XCTAssertEqual(report.stoppedBy, .privacyLocked)
        let asked = await client.ask("What did I say?", fleet: fleet)
        XCTAssertEqual(asked, .failure(.privacyLocked))
        XCTAssertTrue(transport.sent.value.isEmpty)
        XCTAssertEqual(client.queue.items().map(\.attempts), [0])
        XCTAssertEqual(pending("a").shownTitle(locked()), YapMacParityPrivacy.redactedText)
    }

    func testMergingKeepsWhatANewAnswerLeavesOut() {
        let earlier = YapEnrichment(takeaway: "Old", quotes: ["q"], entities: ["Kiku"], suggestedShelf: .places)
        let merged = YapEnrichment(takeaway: "New", actionItems: ["Book"]).merged(over: earlier)
        XCTAssertEqual(merged.takeaway, "New")
        XCTAssertEqual(merged.quotes, ["q"])
        XCTAssertEqual(merged.entities, ["Kiku"])
        XCTAssertEqual(merged.suggestedShelf, .places)
        XCTAssertEqual(merged.actionItems, ["Book"])
        XCTAssertEqual(merged.merged(over: merged), merged)
        let hidden = merged.shown(locked())
        XCTAssertEqual(hidden.takeaway, YapMacParityPrivacy.redactedText)
        XCTAssertTrue(hidden.quotes.isEmpty && hidden.entities.isEmpty && hidden.actionItems.isEmpty)
    }

    func testMemoryAnswersPointToWhatIsHere() async throws {
        let meeting = UUID()
        let session = "iphone-\(meeting.uuidString.lowercased())"
        let transport = FakeMac { _, _ in
            Self.reply(200, ["answered": true, "answer": " On Tuesday. ", "citations": [
                ["id": "\(session)#4", "sessionId": session, "source": "meeting", "offsetSeconds": 12.5],
                ["id": "mac-only", "title": "Standup"], ["id": "saved-0", "source": "saved"], ["title": "no id"], ["id": "saved-0"]
            ]])
        }
        let excerpt = YapSavedExcerpt(id: "https://example.com/reel?a=1", title: "Reel", text: String(repeating: "x", count: 3_000), savedAt: now)
        let answer = try await enrichment(transport).ask(" When is it? ", saved: [excerpt], fleet: fleet([mac()])).get()
        let sent = try XCTUnwrap(transport.body(0)["savedItems"] as? [[String: Any]]).first
        XCTAssertEqual(sent?["id"] as? String, "saved-0")
        XCTAssertEqual((sent?["text"] as? String)?.count, 2_000)
        XCTAssertEqual(answer.answer, "On Tuesday.")
        XCTAssertEqual(answer.citations.count, 3)
        let here = YapMemorySource(id: meeting.uuidString, kind: .meeting, title: "Planning", date: now)
        let saved = YapMemorySource(id: excerpt.id, kind: .saved, title: "Reel", date: now)
        let resolved = YapMemoryCitationResolver.resolve(answer.citations, among: [saved, here], privacy: .unlocked)
        XCTAssertEqual(resolved, [.here(here), .onMac(YapMemoryCitation(id: "mac-only", title: "Standup")), .here(saved)])
        XCTAssertEqual(YapMemoryCitationResolver.resolve(answer.citations, among: [here], privacy: locked()), [])
        let hidden = answer.shown(locked())
        XCTAssertEqual([hidden.question, hidden.answer], [YapMacParityPrivacy.redactedText, YapMacParityPrivacy.redactedText])
        XCTAssertTrue(hidden.citations.isEmpty)
    }

    func testAnAnswerFromNowhereIsNoAnswer() async throws {
        let replies: [[String: Any]] = [["answered": false, "citations": []], ["answered": true, "answer": "Tuesday, probably.", "citations": []]]
        for reply in replies {
            let body = Self.reply(200, reply)
            let answer = try await enrichment(FakeMac { _, _ in body }).ask("When?", fleet: fleet([mac()])).get()
            XCTAssertNil(answer.answer)
        }
        let broken = await enrichment(FakeMac { _, _ in Self.reply(200, [:]) }).ask("When?", fleet: fleet([mac()]))
        XCTAssertEqual(broken, .failure(.badResponse))
    }

    func testQuestionsAreBoundedAndALockedVaultSaysSo() async {
        let transport = FakeMac { _, _ in Self.reply(423, ["code": "vault_locked"]) }
        let client = enrichment(transport)
        for question in [" ", String(repeating: "a", count: 501)] {
            let result = await client.ask(question, fleet: fleet([mac()]))
            XCTAssertEqual(result, .failure(.invalidRequest))
        }
        let result = await client.ask("When?", fleet: fleet([mac()]))
        XCTAssertEqual(result, .failure(.vaultLocked))
    }

    // MARK: - Makima

    private func makima(_ transport: FakeMac, privacy: YapMacParityPrivacyCheck? = nil, clock: Box<Date>? = nil) -> YapRemoteMakimaClient {
        let clock = clock ?? Box(now)
        return YapRemoteMakimaClient(api: YapMacParityAPI(transport: transport, versions: lenient), privacy: privacy ?? unlocked, now: { clock.value })
    }

    /// Asks before it acts, and acts when it is given the token.
    private func carefulMac() -> FakeMac {
        FakeMac { _, request in
            String(decoding: request.body, as: UTF8.self).contains("tok-1")
                ? Self.reply(200, ["status": "done", "summary": "Sent."])
                : Self.reply(200, ["status": "needs_confirmation", "summary": "Send to Sarah?", "requiresConfirmation": true, "confirmationToken": "tok-1"])
        }
    }

    func testASafeCommandIsDoneInOneStep() async throws {
        let transport = FakeMac { _, _ in Self.reply(200, ["status": "done", "summary": "Opened Safari."]) }
        let mac = mac()
        let state = await makima(transport).send(" open Safari ", to: mac, fleet: fleet([mac]))
        XCTAssertEqual(state, .done(summary: "Opened Safari."))
        XCTAssertEqual(try transport.body(0)["command"] as? String, "open Safari")
        XCTAssertNil(try transport.body(0)["confirmationToken"])
        XCTAssertEqual(transport.sent.value[0].request.path, "/v1/remote/lyla")
    }

    func testASensitiveCommandTakesTwoStepsAndTheTokenIsUsedOnce() async throws {
        let transport = carefulMac()
        let mac = mac(), clock = Box(now)
        let client = makima(transport, clock: clock)
        let asked = await client.send("send it", to: mac, fleet: fleet([mac]))
        guard case .needsConfirmation(let pending) = asked else { return XCTFail("\(asked)") }
        XCTAssertEqual(pending.summary, "Send to Sarah?")
        clock.mutate { $0.addTimeInterval(29) }
        let done = await client.confirm(on: mac)
        XCTAssertEqual(done, .done(summary: "Sent."))
        XCTAssertEqual(try transport.body(1)["confirmationToken"] as? String, "tok-1")
        XCTAssertEqual(try transport.body(1)["command"] as? String, "send it")
        _ = await client.confirm(on: mac)
        XCTAssertEqual(transport.sent.value.count, 2)
    }

    func testAConfirmationExpiresAfterThirtySeconds() async {
        for elapsed in [30.0, -60] {
            let transport = carefulMac()
            let mac = mac(), clock = Box(now)
            let client = makima(transport, clock: clock)
            await client.send("send it", to: mac, fleet: fleet([mac]))
            clock.mutate { $0.addTimeInterval(elapsed) }
            let late = await client.confirm(on: mac)
            XCTAssertEqual(late, .expired)
            XCTAssertEqual(transport.sent.value.count, 1, "the token never left")
        }
    }

    func testAMacThatGivesLessTimeIsKeptTo() async {
        let transport = FakeMac { _, _ in
            Self.reply(200, ["status": "needs_confirmation", "summary": "Send?", "requiresConfirmation": true, "confirmationToken": "t", "expiresInSeconds": 10])
        }
        let mac = mac(), clock = Box(now)
        let client = makima(transport, clock: clock)
        await client.send("send it", to: mac, fleet: fleet([mac]))
        clock.mutate { $0.addTimeInterval(10) }
        let late = await client.confirm(on: mac)
        XCTAssertEqual(late, .expired)
        XCTAssertEqual(transport.sent.value.count, 1)
    }

    func testAConfirmationIsForTheMacThatAskedAndCanBeCalledOff() async {
        let transport = carefulMac()
        let mac = mac(), other = self.mac("other.local")
        let client = makima(transport)
        await client.send("send it", to: mac, fleet: fleet([mac, other]))
        let wrong = await client.confirm(on: other)
        XCTAssertEqual(wrong, .failed(.invalidRequest))
        await client.send("send it", to: mac, fleet: fleet([mac]))
        await client.cancel()
        let after = await client.confirm(on: mac)
        XCTAssertEqual(after, .idle)
        XCTAssertEqual(transport.sent.value.count, 2)
    }

    func testLocksOnTheMacAndUnclearAnswersAreToldApart() async {
        let cases: [(YapHTTPResponse, YapMakimaState)] = [
            (Self.reply(423, ["code": "screen_locked"]), .failed(.screenLocked)),
            (Self.reply(403, ["error": "On.", "code": "vault_locked"]), .failed(.vaultLocked)),
            (Self.reply(403, ["code": "privacy_locked"]), .failed(.macMuted)),
            (Self.reply(409, ["code": "confirmation_invalid"]), .expired),
            (Self.reply(200, ["status": "refused", "summary": "No."]), .refused(summary: "No.")),
            (Self.reply(200, ["status": "not_understood", "summary": "What?"]), .refused(summary: "What?")),
            (Self.reply(200, ["status": "sparkling"]), .unknown),
            (Self.reply(500, [:]), .unknown),
            (Self.reply(200, ["status": "needs_confirmation", "summary": "Sure?", "requiresConfirmation": true]), .failed(.badResponse))
        ]
        for (answer, expected) in cases {
            let mac = mac()
            let state = await makima(FakeMac { _, _ in answer }).send("do it", to: mac, fleet: fleet([mac]))
            XCTAssertEqual(state, expected)
        }
    }

    func testACommandThatWentUnansweredIsNotSentAgain() async {
        let transport = FakeMac { _, _ in throw YapPeerSyncError.timedOut }
        var mac = mac()
        mac.manualHost = "studio.tail.ts.net"
        let state = await makima(transport).send("send it", to: mac, fleet: fleet([mac, self.mac("other.local")]))
        XCTAssertEqual(state, .unknown)
        XCTAssertEqual(transport.hosts, ["studio.local"])
    }

    private func macWithTwoAddresses() -> YapPairedMac {
        var mac = mac()
        mac.manualHost = "studio.tail.ts.net"
        return mac
    }

    /// The transport says `.unreachable` for a connection that broke after it took the
    /// command as well. Makima may have acted on it by then.
    func testACommandIsNeverSentAgainOnceItMayHaveArrived() async {
        let troubles: [any Error] = [
            YapPeerSyncError.unreachable("Connection reset by peer"), YapPeerSyncError.timedOut, YapPeerSyncError.badResponse,
            CancellationError(), URLError(.networkConnectionLost)
        ]
        for trouble in troubles {
            let transport = FakeMac { _, _ in throw trouble }
            let mac = macWithTwoAddresses()
            let state = await makima(transport).send("send it", to: mac, fleet: fleet([mac, self.mac("other.local")]))
            XCTAssertEqual(state, .unknown, "\(trouble)")
            XCTAssertEqual(state.message(macName: "Mac", privacy: .unlocked), "Mac didn’t answer. Check there before asking again.")
            XCTAssertEqual(transport.hosts, ["studio.local"], "\(trouble)")
        }
    }

    func testAConfirmedCommandIsNotSentAgainEither() async {
        let transport = FakeMac { _, request in
            if String(decoding: request.body, as: UTF8.self).contains("tok-1") { throw YapPeerSyncError.unreachable("reset") }
            return Self.reply(200, ["status": "needs_confirmation", "summary": "Send?", "requiresConfirmation": true, "confirmationToken": "tok-1"])
        }
        let mac = macWithTwoAddresses()
        let client = makima(transport)
        await client.send("send it", to: mac, fleet: fleet([mac]))
        let state = await client.confirm(on: mac)
        XCTAssertEqual(state, .unknown)
        _ = await client.confirm(on: mac)
        XCTAssertEqual(transport.hosts, ["studio.local", "studio.local"], "one to ask, one to confirm")
    }

    func testAnAddressOutOfReachIsPassedOverBeforeTheCommandGoesOut() async {
        let transport = FakeMac({ _, _ in Self.reply(200, ["status": "done", "summary": "Sent."]) }, ping: { host in
            if host == "studio.local" { throw YapPeerSyncError.unreachable("No route to host") }
        })
        let mac = macWithTwoAddresses()
        let state = await makima(transport).send("send it", to: mac, fleet: fleet([mac]))
        XCTAssertEqual(state, .done(summary: "Sent."))
        XCTAssertEqual(transport.pinged.value, ["studio.local", "studio.tail.ts.net"])
        XCTAssertEqual(transport.hosts, ["studio.tail.ts.net"])

        let away = FakeMac({ _, _ in Self.reply(200, ["status": "done"]) }, ping: { _ in throw YapPeerSyncError.unreachable("") })
        let failed = await makima(away).send("send it", to: mac, fleet: fleet([mac]))
        XCTAssertEqual(failed, .failed(.offline))
        XCTAssertTrue(away.sent.value.isEmpty)
    }

    func testWhatChangesWhileTheMacIsLookedForStopsTheCommand() async {
        let mac = mac(), clock = Box(now), isLocked = Box(false)
        let duringPing = Box<@Sendable () async -> Void>({})
        let transport = FakeMac({ _, _ in
            Self.reply(200, ["status": "needs_confirmation", "summary": "Send?", "requiresConfirmation": true, "confirmationToken": "t"])
        }, ping: { _ in await duringPing.value() })
        let client = makima(transport, privacy: { YapMacParityPrivacy(isLocked: isLocked.value) }, clock: clock)

        duringPing.value = { await client.cancel() }
        let cancelled = await client.send("send it", to: mac, fleet: fleet([mac]))
        XCTAssertEqual(cancelled, .idle)
        duringPing.value = { isLocked.value = true }
        let locked = await client.send("send it", to: mac, fleet: fleet([mac]))
        XCTAssertEqual(locked, .failed(.privacyLocked))
        XCTAssertTrue(transport.sent.value.isEmpty)

        isLocked.value = false
        duringPing.value = {}
        await client.send("send it", to: mac, fleet: fleet([mac]))
        duringPing.value = { clock.mutate { $0.addTimeInterval(31) } }
        let late = await client.confirm(on: mac)
        XCTAssertEqual(late, .expired)
        XCTAssertEqual(transport.sent.value.count, 1, "the token never left")
    }

    func testMakimaIsNotAskedUnderPrivacyLock() async {
        let transport = carefulMac()
        let mac = mac(), isLocked = Box(false)
        let client = makima(transport, privacy: { YapMacParityPrivacy(isLocked: isLocked.value) })
        await client.send("send it", to: mac, fleet: fleet([mac]))
        isLocked.value = true
        let confirmed = await client.confirm(on: mac)
        XCTAssertEqual(confirmed, .failed(.privacyLocked))
        let sent = await client.send("again", to: mac, fleet: fleet([mac]))
        XCTAssertEqual(sent, .failed(.privacyLocked))
        XCTAssertEqual(transport.sent.value.count, 1)
        XCTAssertEqual(YapMakimaState.done(summary: "Sent.").message(macName: "Mac", privacy: locked()), YapMacParityPrivacy.redactedText)
    }

    // MARK: - Open Loops

    private func loop(
        _ id: String = "deck", _ summary: String = "Send Sarah the Q4 benchmark deck", to recipient: String? = "Sarah Chen",
        about topic: [String] = ["Q4", "benchmark deck"]
    ) -> YapOpenLoop {
        YapOpenLoop(id: id, summary: summary, recipientHint: recipient, topicKeywords: topic, createdAt: now)
    }

    private func closes(_ text: String, to recipient: String? = nil, _ loops: [YapOpenLoop]? = nil, after: TimeInterval = 60) -> [String] {
        YapOpenLoopMatcher.fulfilled(
            by: YapOutgoingMessage(text: text, recipient: recipient, sentAt: now.addingTimeInterval(after)), among: loops ?? [loop()]
        ).map(\.id)
    }

    func testKeptPromisesAreClosed() {
        let kept: [(String, String?)] = [
            ("Here's the Q4 benchmark deck", "Sarah"),
            ("Here’s the updated benchmark deck, let me know if you can open it.", "Sarah Chen"),
            ("Hey Sarah, just sent you the Q4 benchmark deck.", nil),
            ("The Q4 benchmark deck is attached.", "sarah"),
            ("Q4 benchmark decks: https://example.com/d.pdf", "Sarah"),
            ("I sent the Q4 benchmark deck to Sarah this morning", "Tom"),
            ("I've sent Sarah the Q4 benchmark deck", nil)
        ]
        for (text, recipient) in kept { XCTAssertEqual(closes(text, to: recipient), ["deck"], text) }
    }

    func testAnythingLessLeavesThemOpen() {
        let open: [(String, String?)] = [
            ("Here's the Q4 benchmark deck", "Tom"),
            ("Here's the Q4 benchmark deck", "Sarah Miller"),
            ("Here's the Q4 benchmark deck", nil),
            ("Here's the lunch menu", "Sarah"),
            ("Here's the deck", "Sarah"),
            ("Here's the Q3 benchmark deck", "Sarah"),
            ("I'll send the Q4 benchmark deck tomorrow", "Sarah"),
            ("I haven't sent the Q4 benchmark deck yet", "Sarah"),
            ("I haven't, as you know, sent the Q4 benchmark deck", "Sarah"),
            ("Have I sent you the Q4 benchmark deck?", "Sarah"),
            ("The Q4 benchmark deck looks great", "Sarah"),
            ("Sent the invoice. The Q4 benchmark deck is next.", "Sarah"),
            ("Sarah sent the Q4 benchmark deck", nil),
            ("Tom sent the Q4 benchmark deck to Sarah", nil),
            ("Tom, as usual, sent the Q4 benchmark deck to Sarah", nil),
            ("Hey Sarah, Tom just sent the Q4 benchmark deck", nil),
            ("Thanks, you sent the Q4 benchmark deck twice", "Sarah"),
            ("Here's why the Q4 benchmark deck is late", "Sarah"),
            ("I sent you notes on the Q4 benchmark deck", "Sarah"),
            ("Here's the Q4 benchmark deck from Sarah", nil),
            ("", "Sarah")
        ]
        for (text, recipient) in open { XCTAssertEqual(closes(text, to: recipient), [], text) }
        XCTAssertEqual(closes("Here's the Q4 benchmark deck", to: "Sarah", after: -60), [], "said before the promise")
        XCTAssertEqual(closes("Here's the Q4 benchmark deck", to: "Sarah", [loop(to: nil)]), [], "to nobody known")
        XCTAssertEqual(closes("Here's the thing", to: "Sarah", [loop("x", "Send it to Sarah", about: [])]), [], "about nothing known")
    }

    func testOnlyTheRightPromiseOfSeveralIsClosed() {
        let budget = loop("budget", "Send Sarah the marketing budget", about: ["marketing budget"])
        XCTAssertEqual(closes("I've sent the Q4 benchmark deck but not the marketing budget", to: "Sarah", [loop(), budget]), ["deck"])
        let either = [loop("q3", about: ["Q3", "benchmark deck"]), loop("q4")]
        XCTAssertEqual(closes("Here's the benchmark deck", to: "Sarah", either), [], "it could be either")
        XCTAssertEqual(closes("Here's the Q4 benchmark deck", to: "Sarah", either), ["q4"])
        XCTAssertEqual(closes("Here's the Q4 benchmark deck", to: "Sarah", [loop("mac"), loop("phone")]), ["mac", "phone"], "one promise, heard twice")
        let review = loop("review", "Review the vendor contract for Sarah", about: ["vendor contract"])
        XCTAssertEqual(closes("Here's the vendor contract", to: "Sarah", [review]), [])
        XCTAssertEqual(closes("I reviewed the vendor contract", to: "Sarah", [review]), ["review"])
    }

    private func tracker(_ transport: FakeMac, privacy: YapMacParityPrivacyCheck? = nil) -> YapCrossDeviceOpenLoopTracker {
        YapCrossDeviceOpenLoopTracker(containerURL: container, api: YapMacParityAPI(transport: transport, versions: lenient), privacy: privacy ?? unlocked)
    }

    func testTheTrackerClosesHereFirstAndRemembers() async throws {
        let transport = FakeMac { _, _ in Self.reply(200, ["closed": []]) }
        let tracker = tracker(transport)
        try tracker.merge([loop()])
        let closed = try await tracker.resolve(
            YapOutgoingMessage(text: "Here's the Q4 benchmark deck", recipient: "Sarah", sentAt: now.addingTimeInterval(60)),
            fleet: fleet([mac()]), now: now
        )
        XCTAssertEqual(closed.map(\.id), ["deck"])
        XCTAssertTrue(transport.sent.value.isEmpty, "no Mac was needed")
        XCTAssertEqual(self.tracker(transport).loops().map(\.status), [.done])
        try tracker.merge([loop()])
        XCTAssertEqual(tracker.loops().map(\.status), [.done], "an older copy does not open it again")
        try tracker.setStatus(.open, of: "deck", now: now.addingTimeInterval(120))
        XCTAssertEqual(try tracker.noteSent(YapOutgoingMessage(text: "Here's the Q4 benchmark deck", recipient: "Sarah", sentAt: now.addingTimeInterval(60))), [])
        XCTAssertEqual(tracker.loops().first?.shownSummary(locked()), YapMacParityPrivacy.redactedText)
    }

    func testAMacIsAskedOnlyWhenItMayMatterAndIsHeldToWhatItWasAsked() async throws {
        let confidence = Box(0.95)
        let transport = FakeMac { _, request in
            let body = try JSONDecoder().decode(YapOpenLoopResolveRequest.self, from: request.body)
            let hash = body.messages[0].hash
            return Self.reply(200, ["closed": [
                ["loopId": "deck", "confidence": confidence.value, "evidenceHash": hash, "evidenceAt": 1],
                ["loopId": "other", "confidence": 1.0, "evidenceHash": hash, "evidenceAt": 1]
            ]])
        }
        let tracker = tracker(transport)
        try tracker.merge([loop(), loop("other", "Send Sarah the lease", about: ["lease"])])
        let message = YapOutgoingMessage(text: "Here's the deck", recipient: "Sarah", sentAt: now.addingTimeInterval(60))

        let lunch = YapOutgoingMessage(text: "Lunch at noon", recipient: "Sarah", sentAt: message.sentAt)
        _ = try await tracker.resolve(lunch, fleet: fleet([mac()]), now: now)
        var toTom = message
        toTom.recipient = "Tom"
        _ = try await tracker.resolve(toTom, fleet: fleet([mac()]), now: now)
        _ = try await self.tracker(transport, privacy: locked).resolve(message, fleet: fleet([mac()]), now: now)
        XCTAssertTrue(transport.sent.value.isEmpty)

        confidence.value = 0.5
        let unsure = try await tracker.resolve(message, fleet: fleet([mac()]), now: now)
        XCTAssertEqual(unsure, [])
        confidence.value = 0.95
        let sure = try await tracker.resolve(message, fleet: fleet([mac()]), now: now)
        XCTAssertEqual(sure.map(\.id), ["deck"])
        let asked = try XCTUnwrap((transport.body(0)["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(asked["summary"] as? String, "To Sarah: Here's the deck")
        XCTAssertEqual(asked["sentAt"] as? Double, message.sentAt.timeIntervalSince1970)
        XCTAssertEqual(asked["source"] as? String, "dictation")
        XCTAssertEqual(tracker.loops().first { $0.id == "other" }?.status, .open)
    }

    /// A Mac that is sure of everything it is asked about, and of `ids` besides.
    private func certainMac(_ ids: [String]) -> FakeMac {
        FakeMac { _, request in
            let hash = try JSONDecoder().decode(YapOpenLoopResolveRequest.self, from: request.body).messages[0].hash
            return Self.reply(200, ["closed": ids.map { ["loopId": $0, "confidence": 1.0, "evidenceHash": hash] as [String: Any] }])
        }
    }

    func testAMacCannotCloseWhatTheMessageSaysIsNotDone() async throws {
        let transport = certainMac(["deck"])
        let tracker = tracker(transport)
        try tracker.merge([loop()])
        for text in [
            "I haven't sent the Q4 deck", "I haven’t sent the Q4 deck", "I haven\u{02BC}t sent the Q4 deck", "I have not sent the Q4 deck",
            "The Q4 deck wasn't sent", "I sent the Q4 deck, or rather I did not", "I sent the deck but not the benchmark part", "Sent the Q4 numbers. Haven't sent the deck.",
            "I cannot say I sent the Q4 deck",
            "I'll send the Q4 deck", "Did I send the Q4 deck?", "I sent the Q4 deck?", "Tom sent the Q4 deck",
            "The Q4 deck looks great", "Here's the Q3 deck"
        ] {
            let message = YapOutgoingMessage(text: text, recipient: "Sarah", sentAt: now.addingTimeInterval(60))
            let closed = try await tracker.resolve(message, fleet: fleet([mac()]), now: now)
            XCTAssertEqual(closed, [], text)
            XCTAssertEqual(tracker.loops().map(\.status), [.open], text)
        }
        XCTAssertTrue(transport.sent.value.isEmpty, "there was nothing to ask")
    }

    /// The Mac is asked about the lease, and answers about the deck as well.
    func testAMacsAnswerIsHeldAgainstTheWordsOfTheMessage() async throws {
        let transport = certainMac(["deck", "lease"])
        let tracker = tracker(transport)
        try tracker.merge([loop(), loop("lease", "Send Sarah the office lease renewal", about: ["office lease", "renewal"])])
        let closed = try await tracker.resolve(
            YapOutgoingMessage(text: "I haven't sent the Q4 deck. Here's the lease.", recipient: "Sarah", sentAt: now.addingTimeInterval(60)),
            fleet: fleet([mac()]), now: now
        )
        XCTAssertEqual(transport.sent.value.count, 1)
        XCTAssertEqual(closed.map(\.id), ["lease"])
        XCTAssertEqual(tracker.loops().first { $0.id == "deck" }?.status, .open)
    }

    func testAPromiseThatChangedWhileTheMacThoughtIsReadAgain() async throws {
        let container = container
        let changed = loop("deck", "Review the deck for Sarah", about: ["Q4", "benchmark deck"])
        let transport = FakeMac { _, request in
            var newer = changed
            newer.statusChangedAt = newer.createdAt.addingTimeInterval(30)
            try YapCrossDeviceOpenLoopTracker(
                containerURL: container, api: YapMacParityAPI(transport: FakeMac { _, _ in Self.reply(500, [:]) }, versions: self.lenient), privacy: { .unlocked }
            ).merge([newer])
            let hash = try JSONDecoder().decode(YapOpenLoopResolveRequest.self, from: request.body).messages[0].hash
            return Self.reply(200, ["closed": [["loopId": "deck", "confidence": 1.0, "evidenceHash": hash]]])
        }
        let tracker = tracker(transport)
        try tracker.merge([loop()])
        let closed = try await tracker.resolve(
            YapOutgoingMessage(text: "Here's the deck", recipient: "Sarah", sentAt: now.addingTimeInterval(60)), fleet: fleet([mac()]), now: now
        )
        XCTAssertEqual(transport.sent.value.count, 1)
        XCTAssertEqual(closed, [], "handing it over is not having reviewed it")
    }

    func testMessagesAreNamedByTheirSHA256() {
        for text in ["", "abc", String(repeating: "a", count: 55), String(repeating: "é", count: 500)] {
            let expected = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(YapSHA256.hex(of: Data(text.utf8)), expected)
        }
    }

    func testTheTrackerIsBoundedAndKeepsOpenPromises() throws {
        let tracker = tracker(FakeMac { _, _ in Self.reply(200, [:]) })
        var many = (0..<YapCrossDeviceOpenLoopTracker.maxLoops + 5).map { index in
            var loop = loop("\(index)")
            loop.createdAt = now.addingTimeInterval(Double(index))
            loop.status = .done
            return loop
        }
        many[0].status = .open
        try tracker.merge(many)
        XCTAssertEqual(tracker.loops().count, YapCrossDeviceOpenLoopTracker.maxLoops)
        XCTAssertTrue(tracker.loops().contains { $0.id == "0" })
    }

    // MARK: - The Folder

    func testTheFolderImportsOnlyFoundationAndNeverLogsOrTouchesPhotos() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/YapCore/MacParity").standardizedFileURL
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(names.count, 6)
        for name in names {
            let source = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            let imports = source.split(separator: "\n").filter { $0.contains("import ") && !$0.hasPrefix("//") && $0.hasPrefix("import") }
            XCTAssertEqual(imports, ["import Foundation"], name)
            for call in ["print(", "NSLog(", "os_log", "Logger(", "YapDiagnosticLog", "PHPhotoLibrary", "UIImageWriteToSavedPhotosAlbum"] {
                XCTAssertFalse(source.contains(call), "\(name) has \(call)")
            }
        }
    }
}
