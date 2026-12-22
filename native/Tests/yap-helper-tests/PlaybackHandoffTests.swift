import Foundation
import XCTest

@testable import yap_helper

/// Same Place: what an iPhone hands over, and what opens here for it. The iPhone's half is
/// `ios/YapCore/Tests/YapCoreTests/YapPlaybackHandoffTests.swift`.
final class PlaybackHandoffTests: XCTestCase {
    private static let id = UUID(uuidString: "8F14E45F-CEEA-467F-A0E6-3B1C2D4E5F60")!
    private static let name = "8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60"

    /// What crosses between the devices, as a property list: the same text as in the iPhone's tests.
    private static let golden = #"<plist version="1.0"><dict><key>meetingID</key><string>8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60</string><key>offsetSeconds</key><real>754.25</real><key>v</key><integer>1</integer></dict></plist>"#

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-handoff-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func decode(_ info: [AnyHashable: Any]?, type: String = PlaybackHandoff.activityType) -> PlaybackHandoff? {
        PlaybackHandoff(activityType: type, userInfo: info)
    }

    private func info(_ changes: [String: Any] = [:]) -> [AnyHashable: Any] {
        PlaybackHandoff(meetingID: Self.id, offsetSeconds: 754.25).userInfo.merging(changes) { $1 }
    }

    private func repositoryFile(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path)
    }

    // MARK: Contract

    func testTheGoldenPayloadIsWrittenAndRead() throws {
        let golden = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(Self.golden.utf8), format: nil) as? [String: Any])
        let handoff = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 754.25)
        XCTAssertEqual(handoff.userInfo as NSDictionary, golden as NSDictionary)
        XCTAssertEqual(decode(golden), handoff)
        XCTAssertEqual(Set(handoff.userInfo.keys), ["meetingID", "offsetSeconds", "v"])
    }

    func testTheIPhoneHoldsTheSameContract() throws {
        let tests = repositoryFile("ios/YapCore/Tests/YapCoreTests/YapPlaybackHandoffTests.swift")
        // The npm package ships these tests without the iPhone app.
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tests.path), "no iPhone sources here")
        XCTAssertTrue(try String(contentsOf: tests, encoding: .utf8).contains(Self.golden))
        let codec = repositoryFile("ios/YapCore/Sources/YapCore/YapPlaybackHandoff.swift")
        XCTAssertTrue(try String(contentsOf: codec, encoding: .utf8)
            .contains("activityType = \"\(PlaybackHandoff.activityType)\""))
    }

    func testTheAppBundleDeclaresTheActivity() throws {
        let script = try String(contentsOf: repositoryFile("scripts/build-native.mjs"), encoding: .utf8)
        XCTAssertTrue(script.contains(
            "<key>NSUserActivityTypes</key><array><string>\(PlaybackHandoff.activityType)</string></array>"))
        XCTAssertEqual(Updater.officialTeamID, "R9QFK9NM3Y")
    }

    func testARoundTripThroughAPropertyListKeepsThePlace() throws {
        for offset in [0, 0.05, 61.5, 3599.999, 86_400] {
            let sent = PlaybackHandoff(meetingID: UUID(), offsetSeconds: offset)
            let data = try PropertyListSerialization.data(fromPropertyList: sent.userInfo, format: .binary, options: 0)
            let received = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            XCTAssertEqual(decode(received), sent)
        }
    }

    func testAnythingMalformedIsRefused() {
        XCTAssertNotNil(decode(info()))
        XCTAssertNil(decode(info(), type: "com.yap-dictate.activity.other"))
        XCTAssertNil(decode(nil))
        XCTAssertNil(decode([:]))
        for id in ["", "not-a-uuid", "8f14e45f-ceea-467f-a0e6-3b1c2d4e5f6", "../8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60",
                   "8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60/..", "iphone-8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60"] {
            XCTAssertNil(decode(info(["meetingID": id])), id)
        }
        XCTAssertNil(decode(info(["meetingID": 7])))
        for offset in [-0.001, -.infinity, .infinity, .nan] as [Double] {
            XCTAssertNil(decode(info(["offsetSeconds": offset])), "\(offset)")
        }
        XCTAssertNil(decode(info(["offsetSeconds": "12"])))
        XCTAssertNil(decode(info(["offsetSeconds": true])))
        for version in [0, 2, "1", true] as [Any] {
            XCTAssertNil(decode(info(["v": version])), "\(version)")
        }
        for key in ["meetingID", "offsetSeconds", "v"] {
            var missing = info()
            missing[key] = nil
            XCTAssertNil(decode(missing), key)
        }
    }

    // MARK: Where it leads

    private func session(duration: Double = 600, ambient: Bool = false, encrypted: Bool = false) -> PlaybackHandoff.Session {
        PlaybackHandoff.Session(id: Self.name, durationSeconds: duration, isAmbient: ambient, isEncrypted: encrypted)
    }

    func testThePlaceIsHeldToTheMeetingsLength() {
        let late = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 1e300)
        XCTAssertEqual(late.destination(for: session(), ambientVaultLocked: false), .meeting(id: Self.name, seconds: 600))
        XCTAssertEqual(
            late.destination(for: session(duration: .nan), ambientVaultLocked: false), .meeting(id: Self.name, seconds: 0))
        let inside = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 93.5)
        XCTAssertEqual(inside.destination(for: session(), ambientVaultLocked: false), .meeting(id: Self.name, seconds: 93.5))
        XCTAssertEqual(
            inside.destination(for: session(ambient: true), ambientVaultLocked: false),
            .ambient(id: Self.name, seconds: 93.5))
    }

    func testTheVaultKeepsAmbientMomentsAndOnlyThose() {
        let handoff = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 5)
        XCTAssertEqual(handoff.destination(for: session(ambient: true), ambientVaultLocked: true), .lockedAmbient)
        XCTAssertEqual(
            handoff.destination(for: session(ambient: true, encrypted: true), ambientVaultLocked: false), .lockedAmbient)
        XCTAssertEqual(handoff.destination(for: session(), ambientVaultLocked: true), .meeting(id: Self.name, seconds: 5))
        XCTAssertEqual(handoff.destination(for: nil, ambientVaultLocked: true), .unavailable)
    }

    func testASessionIsFoundOnDisk() throws {
        let handoff = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 5)
        XCTAssertNil(handoff.findSession(root: root))

        let directory = root.appendingPathComponent(Self.name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertNil(handoff.findSession(root: root), "nothing saved in it yet")

        try MeetingStore.saveSummary(record(Self.name), in: directory)
        XCTAssertEqual(handoff.findSession(root: root), session(duration: 2580))

        // Sealed by the vault: known by its envelope, whatever the summary beside it says.
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: directory))
        let sealed = try XCTUnwrap(handoff.findSession(root: root))
        XCTAssertTrue(sealed.isEncrypted)
        XCTAssertEqual(handoff.destination(for: sealed, ambientVaultLocked: false), .lockedAmbient)
    }

    // MARK: Opening it

    private func record(_ id: String) -> MeetingSessionRecord {
        MeetingSessionRecord(
            id: id, title: "t", createdAt: "2026-12-09T12:00:00Z", endedAt: "2026-12-09T12:43:00Z",
            status: .completed, captureMode: .singleMic, languageMode: .auto, durationSeconds: 2580,
            speakerCount: 2, wordCount: 100, asrEngine: "", diarizerEngine: "", previewText: "",
            directoryPath: "/nonexistent/\(id)")
    }

    private func document(_ id: String) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: id, title: "t", createdAt: "", captureMode: .singleMic, speakers: [], segments: [])
    }

    @MainActor
    private func store() -> AppStore {
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(
            sessions: [record("handoff-test")], cues: [], loops: [], snapshot: AmbientRecordingController.Snapshot())
        return store
    }

    @MainActor
    func testTheMeetingOpensAtThePlaceWithoutPlaying() {
        let store = store()
        store.selectedTab = .settings
        store.openHandedOverMeeting(id: "handoff-test", at: 93.5)
        XCTAssertEqual(store.selectedTab, .home)
        XCTAssertEqual(store.selectedMeetingId, "handoff-test")
        XCTAssertEqual(store.pendingMeetingJump?.timestampSeconds, 93.5)
        XCTAssertEqual(store.pendingMeetingJump?.autoplay, false)
    }

    @MainActor
    func testAMeetingAlreadyOpenIsMovedAndStillWaitsForItsAudio() {
        let store = store()
        store.selectedMeetingId = "handoff-test"
        store.applyEarlyFinalizedTranscript(document("handoff-test"))
        store.openHandedOverMeeting(id: "handoff-test", at: 93.5)
        XCTAssertEqual(store.meetingMomentJump?.timestampSeconds, 93.5)
        XCTAssertEqual(store.meetingMomentJump?.autoplay, false)
        XCTAssertEqual(store.pendingMeetingJump, store.meetingMomentJump)

        // Every other jump plays, as before, and leaves nothing pending.
        store.prepareMeetingJump(id: "handoff-test", at: 12)
        XCTAssertEqual(store.meetingMomentJump?.autoplay, true)
        XCTAssertNil(store.pendingMeetingJump)
    }

    @MainActor
    func testTheVeryStartMovesNothing() {
        let store = store()
        store.openHandedOverMeeting(id: "handoff-test", at: 0)
        XCTAssertEqual(store.selectedMeetingId, "handoff-test")
        XCTAssertNil(store.pendingMeetingJump)
        XCTAssertNil(store.meetingMomentJump)
    }
}
