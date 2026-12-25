import XCTest
@testable import YapCore
@testable import YapMesh

/// Whether this device may be noticed: one function, and nobody else who starts a radio.
final class YapMeshPresenceTests: XCTestCase {
    private let now = YapMeshBench.start

    func testTheWholeTable() {
        let choices: [Bool?] = [true, false, nil]
        let visibilities: [(YapperVisibility, YapMeshPresence)] = [
            (YapperVisibility(.ghost, at: now), .silent), (YapperVisibility(.contactsOnly, at: now), .contacts),
            (YapperVisibility(.everyone, at: now), .everyone), (YapperVisibility(.everyone, at: now - 599), .everyone),
            (YapperVisibility(.everyone, at: now - 601), .everyone),
        ]
        var count = 0
        for locked in choices {
            for nearby in choices {
                for ghost in choices {
                    for (visibility, open) in visibilities {
                        for hasIdentity in [true, false] {
                            let result = YapMeshPresence.presence(
                                isPrivacyLocked: locked, visibility: visibility, isGhostModeOn: ghost, isNearbyOn: nearby,
                                hasIdentity: hasIdentity, now: now)
                            // Only when every single thing is known and allows it.
                            let isAllowed = locked == false && nearby == true && ghost == false && hasIdentity
                            XCTAssertEqual(result, isAllowed ? open : .silent, "\(locked as Any) \(nearby as Any) \(ghost as Any) \(visibility)")
                            count += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(count, 270)
    }

    func testAFreshInstallIsSilent() throws {
        let transport = YapMeshLoopbackTransport(room: .init())
        let yap = try YapMeshBench.Yap(self, .init("Ada"), [], transport)
        yap.conditions.set { $0.isNearbyOn = nil }
        yap.engine.unlock()
        yap.engine.refresh()
        yap.engine.refresh()
        XCTAssertFalse(transport.isRunning)
        XCTAssertEqual(yap.status.presence, .silent)
    }

    func testEachReasonFallsSilentBeforeTheCallReturns() async throws {
        let changes: [(String, (YapMeshBench.Yap) -> Void)] = [
            ("Nearby", { $0.conditions.set { $0.isNearbyOn = false } }), ("Ghost Mode", { $0.conditions.set { $0.isGhostModeOn = true } }),
            ("an unknown Ghost Mode", { $0.conditions.set { $0.isGhostModeOn = nil } }),
            ("Ghost", { $0.conditions.set { $0.visibility = YapperVisibility(.ghost) } }),
            ("an unknown lock", { $0.conditions.set { $0.isPrivacyLocked = nil } }), ("a saved lock", { $0.isSavedLocked.isOn = true }),
        ]
        for (name, change) in changes {
            let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
            let transport = YapMeshLoopbackTransport(room: room)
            let a = try YapMeshBench.Yap(self, ada, [ben], transport)
            let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
            a.engine.unlock()
            b.engine.unlock()
            await eventually("linked before \(name)") { !a.status.linked.isEmpty && !b.status.linked.isEmpty }
            change(a)
            a.engine.refresh()
            XCTAssertFalse(transport.isRunning, name)
            XCTAssertEqual(room.advertisements.count, 1, name)
            XCTAssertEqual(a.engine.holdings.links, 0, name)
            await eventually("the other side notices \(name)") { b.status.linked.isEmpty }
            XCTAssertThrowsError(try transport.connect(), name)
        }
    }

    /// Nobody tells the engine. It finds out by itself before it does anything else.
    func testAGhostThatNobodySpokeOfIsNoticedAtTheNextStep() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let transport = YapMeshLoopbackTransport(room: room)
        let a = try YapMeshBench.Yap(self, ada, [ben], transport)
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
        a.engine.unlock()
        b.engine.unlock()
        await eventually("linked") { !a.status.linked.isEmpty && !b.status.linked.isEmpty }
        a.conditions.set { $0.isGhostModeOn = true }
        try await b.engine.send("are you there?", to: ada.card)
        await eventually("silent") { !transport.isRunning }
        let texts = try await a.texts(ben)
        XCTAssertEqual(texts, [])
        let state = try await b.messages(ada)[0].state
        XCTAssertEqual(state, .waiting(on: .here))
        a.conditions.set { $0.isGhostModeOn = false }
        a.engine.refresh()
        try await eventually("it arrives once the Ghost is off") { try await a.texts(ben) == ["are you there?"] }
    }

    func testOnlyPublicSaysAName() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada")
        let a = try YapMeshBench.Yap(self, ada, [.init("Ben")], YapMeshLoopbackTransport(room: room))
        a.conditions.set { $0.visibility = YapperVisibility(.contactsOnly) }
        a.engine.unlock()
        await eventually("shown") { room.advertisements.count == 1 }
        let shown = room.advertisements[0]
        XCTAssertNil(shown.name)
        XCTAssertEqual(shown.tags.count, 16, "as many as with sixteen contacts")
        let record = shown.record.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        for secret in ["Ada", ada.card.yapperID, a.keys.deviceID.hex, ada.card.identityKey.hex, ada.card.identityKey.base64EncodedString()] {
            XCTAssertFalse(record.contains(secret))
        }
        XCTAssertEqual(YapMeshAdvertisement(record: shown.record), shown)
        a.conditions.set { $0.visibility = YapperVisibility(.everyone) }
        a.engine.refresh()
        XCTAssertEqual(room.advertisements.first?.name, "Ada")
        a.conditions.set { $0.visibility = YapperVisibility(.everyone, at: Date() - 601) }
        a.engine.tickNow()
        XCTAssertEqual(room.advertisements.first?.name, "Ada")
    }

    func testARecordFitsWithAThousandContacts() throws {
        let tags = (0..<128).map { _ in YapMesh.randomBytes(4) }
        let shown = YapMeshAdvertisement(token: YapMesh.randomBytes(8), ownTag: YapMesh.randomBytes(4), tags: tags, name: nil)
        XCTAssertEqual(YapMeshAdvertisement(record: shown.record), shown)
        let bytes = shown.record.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 2 }
        XCTAssertLessThan(bytes, 800)
        XCTAssertTrue(shown.record.allSatisfy { $0.key.utf8.count + $0.value.utf8.count + 1 <= 255 })
        for broken in [[:], ["id": "zz", "o": "00000000"], ["id": String(repeating: "0", count: 16)]] as [[String: String]] {
            XCTAssertNil(YapMeshAdvertisement(record: broken))
        }
    }

    // MARK: The source

    func testNothingElseStartsATransport() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var starts: [String] = [], decides: [String] = [], radios: [String] = []
        for folder in ["ios/Yap", "ios/Shared", "ios/YapCore/Sources", "native/Sources"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.appendingPathComponent(folder).path))
            for case let file as String in files where file.hasSuffix(".swift") {
                let source = try String(contentsOf: root.appendingPathComponent("\(folder)/\(file)"), encoding: .utf8)
                let name = (file as NSString).lastPathComponent
                starts += Array(repeating: name, count: source.components(separatedBy: "transport.start(advertising").count - 1)
                decides += Array(repeating: name, count: source.components(separatedBy: "YapMeshPresence.presence(").count - 1)
                if source.contains("\"_yap-mesh._tcp\"") { radios.append(name) }
            }
        }
        // Once on each side.
        XCTAssertEqual(starts, ["YapMeshEngine.swift", "YapMeshEngine.swift"])
        XCTAssertEqual(decides, ["YapMeshEngine.swift", "YapMeshEngine.swift"])
        XCTAssertEqual(radios, ["YapMeshNetworkTransport.swift", "YapMeshNetworkTransport.swift"])
        let engine = try String(contentsOf: root.appendingPathComponent("ios/YapCore/Sources/YapMesh/YapMeshEngine.swift"), encoding: .utf8)
        let function = try XCTUnwrap(engine.components(separatedBy: "private func settlePresence() {").last?.components(separatedBy: "\n    }\n").first)
        let guarded = try XCTUnwrap(function.range(of: "guard presence != .silent else {"))
        XCTAssertLessThan(guarded.lowerBound, try XCTUnwrap(function.range(of: "transport.start(advertising")).lowerBound)
    }
}
