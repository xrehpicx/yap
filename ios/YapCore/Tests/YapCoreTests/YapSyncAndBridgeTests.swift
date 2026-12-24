import XCTest
import Network
@testable import YapCore

final class YapSyncAndBridgeTests: XCTestCase {

    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, URL, () -> Void) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapSyncTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.sync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: tempDir,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        let cleanup = {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: suiteName)
        }
        return (store, tempDir, cleanup)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private let idA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let idB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let idC = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

    // MARK: - Wire Encoding / Decoding

    func testSyncPayloadEncodesExactProtocolKeys() throws {
        let item = YapDictationItem(
            id: idA,
            rawText: "um ship it at four",
            formattedText: "Ship it at four.",
            createdAt: Date(timeIntervalSince1970: 1_734_600_000),
            source: .actionButton
        )
        let vocab = YapVocabularyEntry(
            id: idB,
            spokenForm: "tail scale",
            replacement: "Tailscale",
            updatedAt: Date(timeIntervalSince1970: 1_734_600_100),
            isDeleted: true
        )
        let snippet = YapSnippet(
            id: idC,
            label: "On my way",
            trigger: "on my way note",
            expansion: "On my way now.",
            updatedAt: Date(timeIntervalSince1970: 1_734_600_200)
        )
        let turn = YapTranscriptTurn(
            id: idA,
            speaker: "Maya",
            text: "Lock the scope.",
            timestamp: Date(timeIntervalSince1970: 1_734_600_300),
            source: .meeting
        )

        let payload = YapSyncMerger.makePayload(
            deviceId: "device-1",
            deviceName: "Raj's iPhone",
            since: 1_734_500_000,
            snapshot: YapSyncSnapshot(history: [item], vocabulary: [vocab], snippets: [snippet], turns: [turn])
        )
        let root = try jsonObject(try JSONEncoder().encode(payload))

        XCTAssertEqual(
            Set(root.keys),
            ["deviceId", "deviceName", "since", "dictations", "vocabulary", "snippets", "ambientTurns", "learnedCorrections"]
        )
        XCTAssertEqual(root["deviceId"] as? String, "device-1")
        XCTAssertEqual(root["since"] as? Double, 1_734_500_000)

        let dictation = try XCTUnwrap((root["dictations"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(dictation.keys), ["id", "text", "rawText", "createdAt", "source", "wordCount"])
        XCTAssertEqual(dictation["id"] as? String, idA.uuidString)
        XCTAssertEqual(dictation["text"] as? String, "Ship it at four.")
        XCTAssertEqual(dictation["rawText"] as? String, "um ship it at four")
        XCTAssertEqual(dictation["createdAt"] as? Double, 1_734_600_000)
        XCTAssertEqual(dictation["source"] as? String, "actionButton")
        XCTAssertEqual(dictation["wordCount"] as? Int, 4)

        let vocabulary = try XCTUnwrap((root["vocabulary"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(vocabulary.keys), ["id", "spoken", "replacement", "updatedAt", "deleted"])
        XCTAssertEqual(vocabulary["spoken"] as? String, "tail scale")
        XCTAssertEqual(vocabulary["deleted"] as? Bool, true)

        let wireSnippet = try XCTUnwrap((root["snippets"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(wireSnippet.keys), ["id", "trigger", "expansion", "updatedAt", "deleted"])
        XCTAssertEqual(wireSnippet["deleted"] as? Bool, false)

        // The key every Mac has been sent stays. What was heard here does not go with it.
        XCTAssertEqual((root["ambientTurns"] as? [Any])?.count, 0)
        let body = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        XCTAssertFalse(body.contains("Lock the scope."))
        XCTAssertFalse(body.contains("Maya"))

        // A turn as it is on the wire, which is how the Mac's come.
        let wireTurn = try jsonObject(try JSONEncoder().encode(YapSyncAmbientTurn(turn)))
        XCTAssertEqual(Set(wireTurn.keys), ["id", "speaker", "text", "timestamp", "source"])
        XCTAssertEqual(wireTurn["source"] as? String, "meeting")
        XCTAssertEqual(wireTurn["timestamp"] as? Double, 1_734_600_300)
    }

    func testDictationSourcesMapToWireValues() {
        XCTAssertEqual(YapDictationSource.keyboard.syncValue, "keyboard")
        XCTAssertEqual(YapDictationSource.app.syncValue, "app")
        XCTAssertEqual(YapDictationSource.simulatorDemo.syncValue, "app")
        XCTAssertEqual(YapDictationSource.actionButton.syncValue, "actionButton")
        XCTAssertEqual(YapDictationSource.mac.syncValue, "mac")
        XCTAssertEqual(YapDictationSource(syncValue: "mac"), .mac)
        XCTAssertEqual(YapDictationSource(syncValue: "something-new"), .mac)
        XCTAssertEqual(YapDictationSource(syncValue: "actionButton"), .actionButton)
    }

    func testSyncResponseDecodesServerJSON() throws {
        let json = """
        {
          "deviceId": "mac-1",
          "deviceName": "Mac Studio",
          "since": 1734600000,
          "dictations": [{ "id": "\(idA.uuidString.lowercased())", "text": "From the Mac.", "rawText": "from the mac", "createdAt": 1734600000.5, "source": "mac", "wordCount": 3 }],
          "vocabulary": [{ "id": "\(idB.uuidString)", "spoken": "yap os", "replacement": "YapOS", "updatedAt": 1734600001, "deleted": false }],
          "snippets": [{ "id": "\(idC.uuidString)", "trigger": "sign off", "expansion": "Thanks, Raj", "updatedAt": 1734600002.0, "deleted": true }],
          "ambientTurns": [{ "id": "not-a-uuid", "speaker": "Alex", "text": "Ship it.", "timestamp": 1734600003.0, "source": "ambient" }],
          "serverTime": 1734600010.25,
          "macName": "Mac Studio",
          "somethingNew": { "ignored": true }
        }
        """
        let response = try JSONDecoder().decode(YapSyncResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.serverTime, 1_734_600_010.25)
        XCTAssertEqual(response.macName, "Mac Studio")
        XCTAssertEqual(response.dictations.first?.localItem.id, idA)
        XCTAssertEqual(response.dictations.first?.localItem.source, .mac)
        XCTAssertEqual(response.dictations.first?.localItem.formattedText, "From the Mac.")
        XCTAssertEqual(response.vocabulary.first?.localEntry.replacement, "YapOS")
        XCTAssertEqual(response.snippets.first?.deleted, true)
        XCTAssertEqual(response.snippets.first?.localSnippet().label, "Sign off")

        // A non-UUID id still maps to the same local id every time.
        let first = try XCTUnwrap(response.ambientTurns.first).localTurn.id
        XCTAssertEqual(first, YapSyncID.uuid(from: "not-a-uuid"))
        XCTAssertNotEqual(first, YapSyncID.uuid(from: "not-a-uuid-2"))

        // A sparse response is still readable.
        let sparse = try JSONDecoder().decode(YapSyncResponse.self, from: Data(#"{"serverTime": 5, "macName": "M"}"#.utf8))
        XCTAssertTrue(sparse.dictations.isEmpty)
        XCTAssertEqual(sparse.serverTime, 5)
    }

    /// Shapes produced by the Mac's `PhoneSyncEngine`: sorted keys, no `deviceId` / `since` echo,
    /// `{ "error": … }` bodies, and 403 for a wrong or expired PIN.
    func testDecodesMacServerShapes() async throws {
        let sync = try JSONDecoder().decode(
            YapSyncResponse.self,
            from: Data(#"{"ambientTurns":[],"dictations":[],"macName":"Mac Studio","serverTime":1734600010,"snippets":[],"vocabulary":[{"deleted":false,"id":"0F6E3C1A-0000-4000-8000-000000000001","replacement":"YapOS","spoken":"yap os","updatedAt":1734600001}]}"#.utf8)
        )
        XCTAssertEqual(sync.serverTime, 1_734_600_010)
        XCTAssertEqual(sync.vocabulary.first?.localEntry.replacement, "YapOS")

        let paired = try JSONDecoder().decode(
            YapSyncPairResponse.self,
            from: Data(#"{"host":"192.168.1.20","macName":"Mac Studio","port":48391,"token":"abc"}"#.utf8)
        )
        XCTAssertEqual(paired.host, "192.168.1.20")

        let transport = MockTransport { _ in
            YapHTTPResponse(status: 403, body: Data(#"{"error":"Invalid or expired pairing code"}"#.utf8))
        }
        do {
            _ = try await YapPeerSyncClient(transport: transport).pair(
                YapSyncEndpoint(host: "mac.local"), pin: "000000", deviceName: "iPhone", deviceId: "dev"
            )
            XCTFail("expected the pairing to be refused")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .unauthorized)
        }
    }

    func testPingAndPairDecoding() throws {
        let ping = try JSONDecoder().decode(
            YapSyncPing.self,
            from: Data(#"{ "app": "yap", "version": "1", "macName": "Mac Studio", "pairingActive": true }"#.utf8)
        )
        XCTAssertTrue(ping.isYap)
        XCTAssertTrue(ping.pairingActive)
        XCTAssertEqual(ping.version, "1")

        let numericVersion = try JSONDecoder().decode(
            YapSyncPing.self,
            from: Data(#"{ "app": "yap", "version": 1, "macName": "Mac", "pairingActive": false }"#.utf8)
        )
        XCTAssertEqual(numericVersion.version, "1")

        let paired = try JSONDecoder().decode(
            YapSyncPairResponse.self,
            from: Data(#"{ "token": "tok-123", "macName": "Mac Studio", "host": "mac-studio.tail.ts.net", "port": 48391 }"#.utf8)
        )
        XCTAssertEqual(paired.token, "tok-123")
        XCTAssertEqual(paired.host, "mac-studio.tail.ts.net")
        XCTAssertEqual(paired.port, 48391)

        let minimal = try JSONDecoder().decode(
            YapSyncPairResponse.self,
            from: Data(#"{ "token": "tok", "macName": "Mac" }"#.utf8)
        )
        XCTAssertNil(minimal.host)
        XCTAssertNil(minimal.port)

        let request = try jsonObject(try JSONEncoder().encode(
            YapSyncPairRequest(pin: "123456", deviceName: "iPhone", deviceId: "dev")
        ))
        XCTAssertEqual(Set(request.keys), ["pin", "deviceName", "deviceId"])
        XCTAssertEqual(request["pin"] as? String, "123456")
    }

    // MARK: - Idempotent Merge

    func testMergeUnionsDictationsAndTurnsIdempotently() {
        let local = YapSyncSnapshot(
            history: [
                YapDictationItem(id: idA, rawText: "a", formattedText: "Local A.", createdAt: Date(timeIntervalSince1970: 100), durationSeconds: 3, source: .keyboard)
            ],
            turns: [
                YapTranscriptTurn(id: idA, speaker: "You", text: "Local turn.", timestamp: Date(timeIntervalSince1970: 50), soundTags: [.decision])
            ]
        )
        let remote = YapSyncResponse(
            dictations: [
                // Same id as local: the local copy must survive untouched.
                YapSyncDictation(id: idA.uuidString, text: "Remote A.", rawText: "a", createdAt: 100, source: "mac", wordCount: 2),
                YapSyncDictation(id: idB.uuidString, text: "Remote B.", rawText: "b", createdAt: 200, source: "mac", wordCount: 2),
                YapSyncDictation(id: idC.uuidString, text: "Deleted here.", rawText: "c", createdAt: 300, source: "mac", wordCount: 2)
            ],
            ambientTurns: [
                YapSyncAmbientTurn(id: idA.uuidString, speaker: "Mac", text: "Remote turn.", timestamp: 50, source: "ambient"),
                YapSyncAmbientTurn(id: idB.uuidString, speaker: "Maya", text: "Earlier.", timestamp: 10, source: "meeting")
            ],
            serverTime: 1000,
            macName: "Mac"
        )

        let once = YapSyncMerger.merge(local: local, remote: remote, deletedDictationIds: [idC])
        XCTAssertEqual(once.history.map(\.id), [idB, idA], "newest first, locally deleted item not resurrected")
        XCTAssertEqual(once.history.last?.formattedText, "Local A.")
        XCTAssertEqual(once.history.last?.durationSeconds, 3)
        XCTAssertEqual(once.history.first?.source, .mac)

        XCTAssertEqual(once.turns.map(\.id), [idB, idA], "oldest first")
        XCTAssertEqual(once.turns.last?.text, "Local turn.")
        XCTAssertEqual(once.turns.last?.soundTags, [.decision])
        XCTAssertEqual(once.turns.first?.source, .meeting)

        let twice = YapSyncMerger.merge(local: once, remote: remote, deletedDictationIds: [idC])
        XCTAssertEqual(once, twice, "applying the same response again changes nothing")
    }

    func testMergeCapsHistory() {
        let remote = (0..<260).map { i in
            YapSyncDictation(id: UUID().uuidString, text: "Item \(i).", rawText: "item", createdAt: Double(i), source: "mac", wordCount: 2)
        }
        let merged = YapSyncMerger.mergeHistory([], remote)
        XCTAssertEqual(merged.count, YapSyncMerger.historyLimit)
        XCTAssertEqual(merged.first?.formattedText, "Item 259.")
    }

    func testVocabularyLastWriteWinsWithTombstones() {
        let local = [
            YapVocabularyEntry(id: idA, spokenForm: "fluid audio", replacement: "FluidAudio", updatedAt: Date(timeIntervalSince1970: 100)),
            YapVocabularyEntry(id: idB, spokenForm: "parakeet", replacement: "Parakeet", updatedAt: Date(timeIntervalSince1970: 200)),
            YapVocabularyEntry(id: idC, spokenForm: "xcode", replacement: "Xcode", updatedAt: Date(timeIntervalSince1970: 300))
        ]
        let newId = UUID()
        let remote = [
            // Newer edit on the Mac wins.
            YapSyncVocabularyEntry(id: idA.uuidString, spoken: "fluid audio", replacement: "Fluid Audio", updatedAt: 150),
            // Older Mac copy loses.
            YapSyncVocabularyEntry(id: idB.uuidString, spoken: "parakeet", replacement: "PARAKEET", updatedAt: 199),
            // Same second: the tombstone wins.
            YapSyncVocabularyEntry(id: idC.uuidString, spoken: "xcode", replacement: "Xcode", updatedAt: 300, deleted: true),
            // New on the Mac.
            YapSyncVocabularyEntry(id: newId.uuidString, spoken: "yap os", replacement: "YapOS", updatedAt: 400)
        ]

        let merged = YapSyncMerger.mergeVocabulary(local, remote)
        XCTAssertEqual(merged.map(\.id), [idA, idB, idC, newId], "local order kept, new entries appended")
        XCTAssertEqual(merged[0].replacement, "Fluid Audio")
        XCTAssertEqual(merged[0].updatedAt, Date(timeIntervalSince1970: 150))
        XCTAssertEqual(merged[1].replacement, "Parakeet")
        XCTAssertTrue(merged[2].isDeleted)
        XCTAssertEqual(merged[3].replacement, "YapOS")

        XCTAssertEqual(YapSyncMerger.mergeVocabulary(merged, remote), merged, "idempotent")

        // A local tombstone is not undone by an older remote copy, and is sent back to the Mac.
        let deletedLocally = [
            YapVocabularyEntry(id: idA, spokenForm: "fluid audio", replacement: "FluidAudio", updatedAt: Date(timeIntervalSince1970: 500), isDeleted: true)
        ]
        let stale = [YapSyncVocabularyEntry(id: idA.uuidString, spoken: "fluid audio", replacement: "FluidAudio", updatedAt: 100)]
        let kept = YapSyncMerger.mergeVocabulary(deletedLocally, stale)
        XCTAssertEqual(kept.count, 1)
        XCTAssertTrue(kept[0].isDeleted)
        XCTAssertEqual(YapSyncVocabularyEntry(kept[0]).deleted, true)

        // A newer remote edit brings a deleted entry back.
        let revived = YapSyncMerger.mergeVocabulary(
            deletedLocally,
            [YapSyncVocabularyEntry(id: idA.uuidString, spoken: "fluid audio", replacement: "FluidAudio", updatedAt: 600)]
        )
        XCTAssertFalse(revived[0].isDeleted)
    }

    func testSnippetMergeKeepsLocalLabelAndHonoursTombstones() {
        let local = [
            YapSnippet(id: idA, label: "On my way", trigger: "on my way note", expansion: "Old text.", updatedAt: Date(timeIntervalSince1970: 100)),
            YapSnippet(id: idB, label: "Follow-up", trigger: "quick follow up", expansion: "Thanks!", updatedAt: Date(timeIntervalSince1970: 100))
        ]
        let remote = [
            YapSyncSnippet(id: idA.uuidString, trigger: "on my way note", expansion: "New text from the Mac.", updatedAt: 200),
            YapSyncSnippet(id: idB.uuidString, trigger: "quick follow up", expansion: "Thanks!", updatedAt: 300, deleted: true),
            YapSyncSnippet(id: idC.uuidString, trigger: "sign off", expansion: "Cheers, Raj", updatedAt: 250)
        ]
        let merged = YapSyncMerger.mergeSnippets(local, remote)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged[0].label, "On my way", "the wire has no label, so the local one is kept")
        XCTAssertEqual(merged[0].expansion, "New text from the Mac.")
        XCTAssertTrue(merged[1].isDeleted)
        XCTAssertEqual(merged[2].label, "Sign off")
        XCTAssertEqual(YapSyncMerger.mergeSnippets(merged, remote), merged)

        var settings = YapSettings(vocabulary: [], snippets: merged)
        XCTAssertEqual(settings.activeSnippets.map(\.id), [idA, idC])
        settings.snippets = []
        XCTAssertTrue(settings.activeSnippets.isEmpty)
    }

    func testIncrementalPayloadSendsOnlyNewDictationsAndNeverTurns() {
        let snapshot = YapSyncSnapshot(
            history: [
                YapDictationItem(id: idA, rawText: "old", formattedText: "Old.", createdAt: Date(timeIntervalSince1970: 100)),
                YapDictationItem(id: idB, rawText: "new", formattedText: "New.", createdAt: Date(timeIntervalSince1970: 300))
            ],
            vocabulary: YapSettings.defaultVocabulary,
            snippets: YapSettings.defaultSnippets,
            turns: [
                YapTranscriptTurn(id: idA, speaker: "You", text: "Old.", timestamp: Date(timeIntervalSince1970: 100)),
                YapTranscriptTurn(id: idB, speaker: "You", text: "New.", timestamp: Date(timeIntervalSince1970: 300))
            ]
        )
        let full = YapSyncMerger.makePayload(deviceId: "d", deviceName: "n", since: 0, snapshot: snapshot)
        XCTAssertEqual(full.dictations.count, 2)
        XCTAssertEqual(full.ambientTurns, [], "a Mac keeps no turns of an iPhone's")

        let incremental = YapSyncMerger.makePayload(
            deviceId: "d",
            deviceName: "n",
            since: 250,
            snapshot: snapshot,
            changedAfter: Date(timeIntervalSince1970: 200)
        )
        XCTAssertEqual(incremental.dictations.map(\.id), [idB.uuidString])
        XCTAssertEqual(incremental.ambientTurns, [])
        XCTAssertEqual(incremental.vocabulary.count, YapSettings.defaultVocabulary.count, "vocabulary always goes in full")
        XCTAssertEqual(incremental.since, 250)
    }

    func testDefaultVocabularyHasStableIdentifiers() {
        XCTAssertEqual(YapSettings.defaultVocabulary.map(\.id), YapSettings().vocabulary.map(\.id))
        XCTAssertEqual(Set(YapSettings.defaultVocabulary.map(\.id)).count, YapSettings.defaultVocabulary.count)
        XCTAssertEqual(Set(YapSettings.defaultSnippets.map(\.id)).count, YapSettings.defaultSnippets.count)
    }

    func testFormatterIgnoresDeletedVocabularyAndSnippets() {
        let formatter = YapTextFormatter()
        let vocabulary = [
            YapVocabularyEntry(spokenForm: "tail scale", replacement: "Tailscale", isDeleted: true),
            YapVocabularyEntry(spokenForm: "fluid audio", replacement: "FluidAudio")
        ]
        let snippets = [
            YapSnippet(label: "Sign off", trigger: "sign off", expansion: "Cheers, Raj", isDeleted: true)
        ]
        let output = formatter.format("tail scale and fluid audio", vocabulary: vocabulary, snippets: snippets)
        XCTAssertTrue(output.contains("FluidAudio"))
        XCTAssertFalse(output.contains("Tailscale"))
        XCTAssertNotEqual(formatter.format("sign off", vocabulary: [], snippets: snippets), "Cheers, Raj")
    }

    // MARK: - Endpoint Parsing & Status

    func testEndpointParsing() {
        XCTAssertEqual(YapSyncEndpoint.parse("mac-studio.tailnet.ts.net"), YapSyncEndpoint(host: "mac-studio.tailnet.ts.net", port: 48391))
        XCTAssertEqual(YapSyncEndpoint.parse("  100.64.0.7:5000 "), YapSyncEndpoint(host: "100.64.0.7", port: 5000))
        XCTAssertEqual(YapSyncEndpoint.parse("http://mac.local:48391/v1/ping"), YapSyncEndpoint(host: "mac.local", port: 48391))
        XCTAssertEqual(YapSyncEndpoint.parse("[fe80::1]:6000"), YapSyncEndpoint(host: "fe80::1", port: 6000))
        XCTAssertEqual(YapSyncEndpoint.parse("fd7a:115c:a1e0::1"), YapSyncEndpoint(host: "fd7a:115c:a1e0::1", port: 48391))
        XCTAssertNil(YapSyncEndpoint.parse(""))
        XCTAssertNil(YapSyncEndpoint.parse("   "))
        XCTAssertNil(YapSyncEndpoint.parse("mac studio"))
        XCTAssertNil(YapSyncEndpoint.parse("mac:notaport"))
        XCTAssertNil(YapSyncEndpoint.parse("mac:99999"))

        XCTAssertEqual(YapSyncEndpoint(host: "mac.local").displayName, "mac.local")
        XCTAssertEqual(YapSyncEndpoint(host: "mac.local", port: 5000).displayName, "mac.local:5000")
        XCTAssertEqual(YapSyncEndpoint(host: "fe80::1", port: 6000).hostHeader, "[fe80::1]:6000")
        XCTAssertEqual(YapSyncEndpoint(bonjourName: "Raj's Mac Studio").displayName, "Raj's Mac Studio")
    }

    func testSyncedStatusLabel() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(YapSyncStatusFormatter.syncedLabel(lastSyncedAt: nil, now: now), "Not synced yet")
        XCTAssertEqual(YapSyncStatusFormatter.syncedLabel(lastSyncedAt: 9_990, now: now), "Synced · just now")
        XCTAssertEqual(YapSyncStatusFormatter.syncedLabel(lastSyncedAt: 10_000 - 4 * 60, now: now), "Synced · 4 min ago")
        XCTAssertEqual(YapSyncStatusFormatter.syncedLabel(lastSyncedAt: 10_000 - 2 * 3600, now: now), "Synced · 2 hr ago")
        XCTAssertEqual(YapSyncStatusFormatter.relative(seconds: 86_400), "1 day ago")
        XCTAssertEqual(YapSyncStatusFormatter.relative(seconds: 3 * 86_400), "3 days ago")
        XCTAssertEqual(YapSyncStatusFormatter.relative(seconds: -5), "just now")
    }

    // MARK: - HTTP

    func testHTTPRequestSerialization() throws {
        let request = YapHTTPRequest(
            method: "POST",
            path: "/v1/sync",
            headers: ["Authorization": "Bearer tok"],
            body: Data(#"{"a":1}"#.utf8)
        )
        let text = try XCTUnwrap(String(data: request.serialized(hostHeader: "mac.local:48391"), encoding: .utf8))
        XCTAssertTrue(text.hasPrefix("POST /v1/sync HTTP/1.1\r\n"))
        XCTAssertTrue(text.contains("\r\nHost: mac.local:48391\r\n"))
        XCTAssertTrue(text.contains("\r\nAuthorization: Bearer tok\r\n"))
        XCTAssertTrue(text.contains("\r\nContent-Length: 7\r\n"))
        XCTAssertTrue(text.contains("\r\nConnection: close\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n{\"a\":1}"))

        let get = try XCTUnwrap(String(data: YapHTTPRequest(method: "GET", path: "/v1/ping").serialized(hostHeader: "h"), encoding: .utf8))
        XCTAssertTrue(get.hasPrefix("GET /v1/ping HTTP/1.1\r\n"))
        XCTAssertFalse(get.contains("Content-Length"))
    }

    func testHTTPResponseParsing() throws {
        let complete = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let parsed = try XCTUnwrap(YapHTTPResponseParser.parse(complete, isComplete: false))
        XCTAssertEqual(parsed.status, 200)
        XCTAssertEqual(parsed.headers["content-type"], "application/json")
        XCTAssertEqual(parsed.body, Data("{}".utf8))

        // Still waiting for the body.
        let partial = Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n{\"a\"".utf8)
        XCTAssertNil(YapHTTPResponseParser.parse(partial, isComplete: false))
        // Still waiting for the headers.
        XCTAssertNil(YapHTTPResponseParser.parse(Data("HTTP/1.1 200 OK\r\nContent-Le".utf8), isComplete: false))

        let chunked = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3\r\n:1}\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(YapHTTPResponseParser.parse(chunked, isComplete: false)?.body, Data(#"{"a":1}"#.utf8))
        let chunkedPartial = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n".utf8)
        XCTAssertNil(YapHTTPResponseParser.parse(chunkedPartial, isComplete: false))

        // No length: the body ends when the peer closes.
        let untilClose = Data("HTTP/1.0 401 Unauthorized\r\n\r\n{\"error\":\"nope\"}".utf8)
        XCTAssertNil(YapHTTPResponseParser.parse(untilClose, isComplete: false))
        XCTAssertEqual(YapHTTPResponseParser.parse(untilClose, isComplete: true)?.status, 401)

        XCTAssertNil(YapHTTPResponseParser.parse(Data("garbage\r\n\r\n".utf8), isComplete: true))
    }

    // MARK: - Client

    private final class MockTransport: YapSyncTransport, @unchecked Sendable {
        var requests: [(YapHTTPRequest, YapSyncEndpoint)] = []
        var responder: (YapHTTPRequest) throws -> YapHTTPResponse

        init(responder: @escaping (YapHTTPRequest) throws -> YapHTTPResponse) {
            self.responder = responder
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            requests.append((request, endpoint))
            return try responder(request)
        }
    }

    func testClientRequestsAndErrorMapping() async throws {
        let endpoint = YapSyncEndpoint(host: "mac.local")
        let transport = MockTransport { request in
            switch (request.method, request.path) {
            case ("GET", "/v1/ping"):
                return YapHTTPResponse(status: 200, body: Data(#"{"app":"yap","version":"1","macName":"Mac Studio","pairingActive":true}"#.utf8))
            case ("POST", "/v1/pair"):
                return YapHTTPResponse(status: 200, body: Data(#"{"token":"tok-9","macName":"Mac Studio","port":48391}"#.utf8))
            case ("POST", "/v1/sync"):
                guard request.headers["Authorization"] == "Bearer tok-9" else {
                    return YapHTTPResponse(status: 401, body: Data(#"{"error":"bad token"}"#.utf8))
                }
                return YapHTTPResponse(status: 200, body: Data(#"{"dictations":[],"serverTime":42.5,"macName":"Mac Studio"}"#.utf8))
            default:
                return YapHTTPResponse(status: 404)
            }
        }
        let client = YapPeerSyncClient(transport: transport)

        let ping = try await client.ping(endpoint)
        XCTAssertEqual(ping.macName, "Mac Studio")

        let paired = try await client.pair(endpoint, pin: "123456", deviceName: "iPhone", deviceId: "dev-1")
        XCTAssertEqual(paired.token, "tok-9")
        // Pairing v2 was asked for first, without the PIN; this Mac is from before it.
        XCTAssertEqual(transport.requests[1].0.path, YapPhoneSyncPairV2.challengePath)
        XCTAssertNil(transport.requests[1].0.body.range(of: Data("123456".utf8)))
        let pairBody = try jsonObject(transport.requests[2].0.body)
        XCTAssertEqual(pairBody["pin"] as? String, "123456")
        XCTAssertEqual(pairBody["deviceId"] as? String, "dev-1")

        let payload = YapSyncPayload(deviceId: "dev-1", deviceName: "iPhone", since: 0)
        let synced = try await client.sync(endpoint, token: "tok-9", payload: payload)
        XCTAssertEqual(synced.serverTime, 42.5)
        XCTAssertEqual(try JSONDecoder().decode(YapSyncPayload.self, from: transport.requests[3].0.body), payload)

        do {
            _ = try await client.sync(endpoint, token: "wrong", payload: payload)
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .unauthorized)
        }

        transport.responder = { _ in YapHTTPResponse(status: 200, body: Data(#"{"app":"other","version":"1","macName":"X","pairingActive":false}"#.utf8)) }
        do {
            _ = try await client.ping(endpoint)
            XCTFail("expected notYap")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .notYap)
        }

        transport.responder = { _ in YapHTTPResponse(status: 409, body: Data(#"{"error":"pairing not active"}"#.utf8)) }
        do {
            _ = try await client.pair(endpoint, pin: "000000", deviceName: "iPhone", deviceId: "dev-1")
            XCTFail("expected pairingNotActive")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .pairingNotActive)
        }

        transport.responder = { _ in YapHTTPResponse(status: 500, body: Data(#"{"error":"boom"}"#.utf8)) }
        do {
            _ = try await client.ping(endpoint)
            XCTFail("expected server error")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .server(status: 500, message: "boom"))
            XCTAssertEqual((error as? YapPeerSyncError)?.errorDescription, "boom")
        }
    }

    /// Minimal HTTP/1.1 server on loopback that records each request and answers with JSON.
    private final class LoopbackServer: @unchecked Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "yap.tests.loopback")
        private let lock = NSLock()
        private var received: [String] = []
        var respond: @Sendable (String) -> (Int, String) = { _ in (200, "{}") }

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
        }

        var requests: [String] {
            lock.lock()
            defer { lock.unlock() }
            return received
        }

        func start() async throws -> Int {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                var resumed = false
                listener.stateUpdateHandler = { [listener] state in
                    guard !resumed else { return }
                    switch state {
                    case .ready:
                        resumed = true
                        continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                    case .failed(let error):
                        resumed = true
                        continuation.resume(throwing: error)
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.serve(connection)
                }
                listener.start(queue: queue)
            }
        }

        private func serve(_ connection: NWConnection) {
            connection.start(queue: queue)
            read(connection, buffer: Data())
        }

        private func read(_ connection: NWConnection, buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if let text = String(data: buffer, encoding: .utf8), let headerEnd = text.range(of: "\r\n\r\n") {
                    let head = text[..<headerEnd.lowerBound]
                    var expected = 0
                    for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                        expected = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                    let body = text[headerEnd.upperBound...]
                    if body.utf8.count >= expected {
                        self.lock.lock()
                        self.received.append(text)
                        self.lock.unlock()
                        let (status, json) = self.respond(text)
                        let payload = Data(json.utf8)
                        var response = Data("HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8)
                        response.append(payload)
                        connection.send(content: response, completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                        return
                    }
                }
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection, buffer: buffer)
                }
            }
        }
    }

    func testNetworkTransportOverLoopbackTCP() async throws {
        let server = try LoopbackServer()
        server.respond = { request in
            if request.hasPrefix("GET /v1/ping ") {
                return (200, #"{"app":"yap","version":"1","macName":"Loopback Mac","pairingActive":false}"#)
            }
            if request.hasPrefix("POST /v1/sync "), request.contains("Authorization: Bearer live-token") {
                return (200, #"{"dictations":[{"id":"44444444-4444-4444-8444-444444444444","text":"Hello from the Mac.","rawText":"hello from the mac","createdAt":1734600000,"source":"mac","wordCount":4}],"vocabulary":[],"snippets":[],"ambientTurns":[],"serverTime":1734600050.5,"macName":"Loopback Mac"}"#)
            }
            return (401, #"{"error":"unauthorized"}"#)
        }
        let port = try await server.start()
        defer { server.listener.cancel() }
        XCTAssertGreaterThan(port, 0)

        let endpoint = YapSyncEndpoint(host: "127.0.0.1", port: port)
        let client = YapPeerSyncClient(timeout: 5)

        let ping = try await client.ping(endpoint)
        XCTAssertEqual(ping.macName, "Loopback Mac")

        let payload = YapSyncMerger.makePayload(
            deviceId: "dev",
            deviceName: "iPhone",
            since: 0,
            snapshot: YapSyncSnapshot(history: [
                YapDictationItem(id: idA, rawText: "hi", formattedText: "Hi.", createdAt: Date(timeIntervalSince1970: 10), source: .keyboard)
            ])
        )
        let response = try await client.sync(endpoint, token: "live-token", payload: payload)
        XCTAssertEqual(response.serverTime, 1_734_600_050.5)
        XCTAssertEqual(response.dictations.first?.text, "Hello from the Mac.")

        let syncRequest = try XCTUnwrap(server.requests.last)
        XCTAssertTrue(syncRequest.contains("\"source\":\"keyboard\""))
        XCTAssertTrue(syncRequest.contains(idA.uuidString))

        do {
            _ = try await client.sync(endpoint, token: "stale-token", payload: payload)
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .unauthorized)
        }
    }

    func testNetworkTransportFailsFastWhenNothingListens() async {
        // Port 1 on loopback is closed, so the connection is refused rather than left hanging.
        let client = YapPeerSyncClient(timeout: 3)
        do {
            _ = try await client.ping(YapSyncEndpoint(host: "127.0.0.1", port: 1))
            XCTFail("expected a connection error")
        } catch let error as YapPeerSyncError {
            switch error {
            case .unreachable, .timedOut:
                break
            default:
                XCTFail("unexpected error \(error)")
            }
        } catch {
            XCTFail("unexpected error \(error)")
        }

        do {
            _ = try await client.ping(YapSyncEndpoint(host: "", port: 48391))
            XCTFail("expected invalidEndpoint")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .invalidEndpoint)
        }
    }

    func testTokenStoreRoundTrip() {
        let tokens = YapInMemoryTokenStore()
        XCTAssertNil(tokens.loadToken())
        XCTAssertTrue(tokens.saveToken("abc"))
        XCTAssertEqual(tokens.loadToken(), "abc")
        tokens.deleteToken()
        XCTAssertNil(tokens.loadToken())
    }

    // MARK: - Warm Bridge Heartbeat & Timeouts

    func testBridgeHeartbeatFreshness() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let warmUntil = now.addingTimeInterval(15 * 60)

        XCTAssertFalse(YapBridgeLogic.isWarm(nil, now: now))

        let fresh = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-1.5), warmUntil: warmUntil)
        XCTAssertTrue(YapBridgeLogic.isWarm(fresh, now: now))

        let almostStale = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-4.9), warmUntil: warmUntil)
        XCTAssertTrue(YapBridgeLogic.isWarm(almostStale, now: now))

        let stale = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-5.0), warmUntil: warmUntil)
        XCTAssertFalse(YapBridgeLogic.isWarm(stale, now: now), "5 s without a heartbeat means the app is suspended")

        let windowOver = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-1), warmUntil: now.addingTimeInterval(-0.1))
        XCTAssertFalse(YapBridgeLogic.isWarm(windowOver, now: now), "the keep-warm window has ended")

        let fromTheFuture = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(60), warmUntil: warmUntil)
        XCTAssertFalse(YapBridgeLogic.isWarm(fromTheFuture, now: now))
    }

    func testBridgeStartDecision() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let warm = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-1), warmUntil: now.addingTimeInterval(600))
        let cold = YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-40), warmUntil: now.addingTimeInterval(600))

        XCTAssertEqual(YapBridgeLogic.decideStart(hasFullAccess: false, status: warm, now: now), .needsFullAccess)
        XCTAssertEqual(YapBridgeLogic.decideStart(hasFullAccess: true, status: warm, now: now), .startWarm)
        XCTAssertEqual(YapBridgeLogic.decideStart(hasFullAccess: true, status: cold, now: now), .wakeHost)
        XCTAssertEqual(YapBridgeLogic.decideStart(hasFullAccess: true, status: nil, now: now), .wakeHost)
    }

    func testBridgeWakeTimeoutNeverHangs() {
        let requestedAt = Date(timeIntervalSince1970: 3_000_000)

        XCTAssertFalse(YapBridgeLogic.hasTimedOut(requestedAt: requestedAt, now: requestedAt.addingTimeInterval(1.0), acknowledged: false))
        XCTAssertFalse(YapBridgeLogic.hasTimedOut(requestedAt: requestedAt, now: requestedAt.addingTimeInterval(2.49), acknowledged: false))
        XCTAssertTrue(YapBridgeLogic.hasTimedOut(requestedAt: requestedAt, now: requestedAt.addingTimeInterval(2.5), acknowledged: false))
        XCTAssertTrue(YapBridgeLogic.hasTimedOut(requestedAt: requestedAt, now: requestedAt.addingTimeInterval(60), acknowledged: false))
        // Once the host app answered there is nothing to time out.
        XCTAssertFalse(YapBridgeLogic.hasTimedOut(requestedAt: requestedAt, now: requestedAt.addingTimeInterval(60), acknowledged: true))

        XCTAssertEqual(YapBridgeTiming.wakeAckTimeout, 2.5)
        XCTAssertEqual(YapBridgeTiming.heartbeatInterval, 2.0)
        XCTAssertEqual(YapBridgeTiming.heartbeatFreshness, 5.0)
        XCTAssertEqual(YapBridgeTiming.autoListenDelay, 0.22, accuracy: 0.0001)
        XCTAssertEqual(YapBridgeTiming.holdThreshold, 0.2, accuracy: 0.0001)
    }

    func testAutoListenGate() {
        XCTAssertTrue(YapBridgeLogic.shouldAutoListen(hasFullAccess: true, autoListenEnabled: true, isWarm: true, isBusy: false))
        XCTAssertFalse(YapBridgeLogic.shouldAutoListen(hasFullAccess: false, autoListenEnabled: true, isWarm: true, isBusy: false))
        XCTAssertFalse(YapBridgeLogic.shouldAutoListen(hasFullAccess: true, autoListenEnabled: false, isWarm: true, isBusy: false))
        XCTAssertFalse(YapBridgeLogic.shouldAutoListen(hasFullAccess: true, autoListenEnabled: true, isWarm: false, isBusy: false), "a cold bridge never pulls the user into Yap on its own")
        XCTAssertFalse(YapBridgeLogic.shouldAutoListen(hasFullAccess: true, autoListenEnabled: true, isWarm: true, isBusy: true))
    }

    func testStaleStartCommandIsIgnored() {
        let now = Date(timeIntervalSince1970: 4_000_000)
        let recent = YapKeyboardCommand(action: .startDictation, timestamp: now.addingTimeInterval(-2))
        let old = YapKeyboardCommand(action: .startDictation, timestamp: now.addingTimeInterval(-30))
        XCTAssertFalse(YapBridgeLogic.isStale(recent, now: now))
        XCTAssertTrue(YapBridgeLogic.isStale(old, now: now))
    }

    func testStoreBridgeHeartbeatRoundTrip() {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }

        let now = Date()
        XCTAssertNil(store.bridgeHeartbeatAt)
        XCTAssertFalse(store.isBridgeWarm(now: now))

        store.writeBridgeHeartbeat(now: now, warmUntil: now.addingTimeInterval(900), isCapturing: true)
        XCTAssertTrue(store.isBridgeWarm(now: now.addingTimeInterval(1)))
        XCTAssertEqual(store.loadBridgeStatus()?.isCapturing, true)
        XCTAssertEqual(try XCTUnwrap(store.bridgeHeartbeatAt).timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 0.001)

        // No further heartbeat: 5 s later the bridge reads as cold.
        XCTAssertFalse(store.isBridgeWarm(now: now.addingTimeInterval(5.1)))

        // A new heartbeat makes it warm again.
        let later = now.addingTimeInterval(6)
        store.writeBridgeHeartbeat(now: later, warmUntil: now.addingTimeInterval(900))
        XCTAssertTrue(store.isBridgeWarm(now: later.addingTimeInterval(2)))

        store.clearBridgeStatus()
        XCTAssertNil(store.loadBridgeStatus())
        XCTAssertFalse(store.isBridgeWarm(now: later))
    }

    func testKeyboardRequestAndCommandPersistence() {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }

        XCTAssertNil(store.loadPendingKeyboardRequest())
        let request = YapKeyboardPendingRequest(trigger: .hold)
        store.savePendingKeyboardRequest(request)
        XCTAssertEqual(store.loadPendingKeyboardRequest(), request)
        store.clearPendingKeyboardRequest()
        XCTAssertNil(store.loadPendingKeyboardRequest())

        let command = YapKeyboardCommand(action: .startDictation, requestId: request.id, trigger: .autoListen)
        store.postKeyboardCommand(command)
        let loaded = store.loadPendingKeyboardCommand()
        XCTAssertEqual(loaded?.requestId, request.id)
        XCTAssertEqual(loaded?.trigger, .autoListen)
        store.clearPendingKeyboardCommand()
        XCTAssertNil(store.consumePendingKeyboardCommand())

        // The request id travels back on the session so the keyboard only inserts what it asked for.
        store.saveKeyboardSession(YapKeyboardSessionState(status: .completed, finalText: "Hi.", finalTextId: UUID(), requestId: request.id))
        XCTAssertEqual(store.loadKeyboardSession().requestId, request.id)
    }

    // MARK: - Settings Persistence

    func testKeyboardBehaviourSettingsPersist() {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }

        let defaults = store.loadSettings()
        XCTAssertTrue(defaults.autoListenOnKeyboardAppear, "auto-listen is on by default")
        XCTAssertFalse(defaults.autoCopyDictations)
        XCTAssertEqual(defaults.bridgeKeepWarmMinutes, 5)
        XCTAssertTrue(defaults.autoSyncEnabled)
        XCTAssertEqual(defaults.macCompanionPort, 48391)

        var changed = defaults
        changed.autoListenOnKeyboardAppear = false
        changed.autoCopyDictations = true
        changed.bridgeKeepWarmMinutes = 30
        changed.macCompanionHost = "mac-studio.tail.ts.net"
        store.saveSettings(changed)

        let reloaded = store.loadSettings()
        XCTAssertFalse(reloaded.autoListenOnKeyboardAppear)
        XCTAssertTrue(reloaded.autoCopyDictations)
        XCTAssertEqual(reloaded.bridgeKeepWarmMinutes, 30)
        XCTAssertEqual(reloaded.macCompanionHost, "mac-studio.tail.ts.net")
        XCTAssertEqual(reloaded, changed)
    }

    func testSettingsFromAnOlderBuildKeepVocabulary() throws {
        let (store, dir, cleanup) = makeStore()
        defer { cleanup() }

        // Shape written by the first iOS build: no sync or keyboard-behaviour keys,
        // and vocabulary without `updatedAt` / `isDeleted`.
        let legacy = """
        {
          "speechEngine": "apple_on_device",
          "formatting": { "removeFillerWords": true, "smartPunctuation": false, "autoCapitalize": true, "cleanSelfRepairs": true },
          "defaultCatchUpWindow": 15,
          "privacyLockEnabled": true,
          "ambientListeningEnabled": false,
          "macCompanionHost": "mac-studio.tailnet.ts.net",
          "macCompanionConnected": false,
          "vocabulary": [{ "id": "\(idA.uuidString)", "spokenForm": "yap os", "replacement": "YapOS" }],
          "snippets": [{ "id": "\(idB.uuidString)", "label": "Hi", "trigger": "say hi", "expansion": "Hello there!" }]
        }
        """
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: dir.appendingPathComponent("yap.shared.settings.v1.json"))

        let settings = store.loadSettings()
        XCTAssertEqual(settings.speechEngine, .appleOnDevice)
        XCTAssertEqual(settings.defaultCatchUpWindow, .fifteenMinutes)
        XCTAssertTrue(settings.privacyLockEnabled)
        XCTAssertFalse(settings.formatting.smartPunctuation)
        XCTAssertEqual(settings.vocabulary.map(\.replacement), ["YapOS"], "the user's own vocabulary survives the upgrade")
        XCTAssertEqual(settings.vocabulary.first?.updatedAt, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(settings.vocabulary.first?.isDeleted, false)
        XCTAssertEqual(settings.snippets.first?.expansion, "Hello there!")
        XCTAssertTrue(settings.autoListenOnKeyboardAppear)
        XCTAssertFalse(settings.autoCopyDictations)
        XCTAssertEqual(settings.macCompanionHost, "", "the placeholder host from the first build is dropped")
    }

    func testSyncStatePersistenceAndDeletedDictations() {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }

        let first = store.loadSyncState()
        XCTAssertFalse(first.isPaired)
        XCTAssertFalse(first.deviceId.isEmpty)
        XCTAssertEqual(store.loadSyncState().deviceId, first.deviceId, "the device id is created once and kept")

        var state = first
        state.isPaired = true
        state.macName = "Mac Studio"
        state.endpoint = YapSyncEndpoint(bonjourName: "Mac Studio")
        state.lastServerTime = 1_734_600_050.5
        state.lastSyncedAt = 1_734_600_060
        store.saveSyncState(state)
        XCTAssertEqual(store.loadSyncState(), state)

        let item = YapDictationItem(id: idA, rawText: "x", formattedText: "X.")
        store.appendDictation(item)
        store.deleteDictation(id: idA)
        XCTAssertTrue(store.loadHistory().isEmpty)
        XCTAssertEqual(store.loadSyncState().deletedDictationIds, [idA])
        XCTAssertTrue(store.loadSyncState().isPaired, "deleting a dictation leaves the pairing alone")

        // Addresses are tried in order: last working, paired, reported by the Mac, then an extra host.
        var routed = store.loadSyncState()
        let reported = YapSyncEndpoint(host: "192.168.1.20")
        let tailscale = YapSyncEndpoint(host: "mac-studio.tail.ts.net")
        routed.fallbackEndpoint = reported
        XCTAssertEqual(routed.endpointCandidates(extra: tailscale), [YapSyncEndpoint(bonjourName: "Mac Studio"), reported, tailscale])
        routed.lastWorkingEndpoint = tailscale
        XCTAssertEqual(routed.endpointCandidates(extra: tailscale), [tailscale, YapSyncEndpoint(bonjourName: "Mac Studio"), reported])
        XCTAssertEqual(YapSyncState().endpointCandidates(), [])
        store.saveSyncState(routed)
        XCTAssertEqual(store.loadSyncState(), routed)

        var reset = store.loadSyncState()
        reset.resetPairing()
        XCTAssertFalse(reset.isPaired)
        XCTAssertNil(reset.endpoint)
        XCTAssertNil(reset.fallbackEndpoint)
        XCTAssertNil(reset.lastWorkingEndpoint)
        XCTAssertEqual(reset.deviceId, first.deviceId)
        XCTAssertEqual(reset.deletedDictationIds, [idA])

        var capped = YapSyncState()
        for _ in 0..<(YapSyncState.deletedLimit + 20) {
            capped.rememberDeletedDictation(UUID())
        }
        XCTAssertEqual(capped.deletedDictationIds.count, YapSyncState.deletedLimit)
    }

    func testDictationSourceDecodingIsForwardCompatible() throws {
        let decoded = try JSONDecoder().decode([YapDictationSource].self, from: Data(#"["keyboard","actionButton","mac","fromTheFuture"]"#.utf8))
        XCTAssertEqual(decoded, [.keyboard, .actionButton, .mac, .app])
    }
}
