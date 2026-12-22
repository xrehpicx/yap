import Combine
import XCTest
@testable import YapCore

/// Same Place: what an open meeting hands to the user's Mac, when it may, and how fast it is
/// taken back. The Mac's half is `native/Tests/yap-helper-tests/PlaybackHandoffTests.swift`.
final class YapPlaybackHandoffTests: XCTestCase {
    private static let id = UUID(uuidString: "8F14E45F-CEEA-467F-A0E6-3B1C2D4E5F60")!

    /// What crosses between the devices, as a property list. The Mac's tests hold the very
    /// same text, and check that this file does.
    static let golden = #"<plist version="1.0"><dict><key>meetingID</key><string>8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60</string><key>offsetSeconds</key><real>754.25</real><key>v</key><integer>1</integer></dict></plist>"#

    private func decode(_ info: [AnyHashable: Any]?, type: String = YapPlaybackHandoff.activityType) -> YapPlaybackHandoff? {
        YapPlaybackHandoff(activityType: type, userInfo: info)
    }

    private func info(_ changes: [String: Any] = [:]) -> [AnyHashable: Any] {
        YapPlaybackHandoff(meetingID: Self.id, offsetSeconds: 754.25).userInfo.merging(changes) { $1 }
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: - Contract

    func testTheGoldenPayloadIsWrittenAndRead() throws {
        let golden = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(Self.golden.utf8), format: nil) as? [String: Any])
        let handoff = YapPlaybackHandoff(meetingID: Self.id, offsetSeconds: 754.25)
        XCTAssertEqual(handoff.userInfo as NSDictionary, golden as NSDictionary)
        XCTAssertEqual(decode(golden), handoff)
    }

    func testARoundTripThroughAPropertyListKeepsThePlace() throws {
        for offset in [0, 0.05, 61.5, 3599.999, 86_400] {
            let sent = YapPlaybackHandoff(meetingID: UUID(), offsetSeconds: offset)
            let data = try PropertyListSerialization.data(fromPropertyList: sent.userInfo, format: .binary, options: 0)
            let received = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            XCTAssertEqual(decode(received), sent)
        }
    }

    func testThePayloadIsTheIdTheOffsetAndTheVersionAndNothingElse() {
        let payload = YapPlaybackHandoff(meetingID: Self.id, offsetSeconds: 12).userInfo
        XCTAssertEqual(Set(payload.keys), ["meetingID", "offsetSeconds", "v"])
        XCTAssertEqual(payload["meetingID"] as? String, Self.id.uuidString.lowercased())
        XCTAssertEqual(payload["offsetSeconds"] as? Double, 12)
        XCTAssertEqual(payload["v"] as? Int, 1)
    }

    func testAnOffsetIsAlwaysAPlaceInTheMeeting() {
        for offset in [-1, -.infinity, .infinity, .nan, -0.0] as [Double] {
            XCTAssertEqual(YapPlaybackHandoff(meetingID: Self.id, offsetSeconds: offset).offsetSeconds, 0)
        }
    }

    func testAnythingMalformedIsRefused() {
        XCTAssertNotNil(decode(info()))
        XCTAssertNil(decode(info(), type: "com.yap-dictate.activity.other"))
        XCTAssertNil(decode(info(), type: ""))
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

    /// A payload is the three keys and nothing beside them, however well-formed those are.
    func testAPayloadThatCarriesAnythingMoreIsRefused() {
        let extras: [String: Any] = [
            "title": "Board meeting", "transcript": String(repeating: "a", count: 1 << 20),
            "speakers": ["Ana", "Bo"], "summary": "", "V": 1, "": 0
        ]
        for (key, value) in extras {
            XCTAssertNil(decode(info([key: value])), key)
        }
        XCTAssertNil(decode(info(extras)))
        // One in place of another is no better than one more.
        var swapped = info(["title": "Board meeting"])
        swapped["v"] = nil
        XCTAssertNil(decode(swapped))
        var numbered = info()
        numbered[7] = "seven"
        XCTAssertNil(decode(numbered))
    }

    func testAnOversizedIdIsRefused() {
        let id = Self.id.uuidString.lowercased()
        for oversized in [id + id, id + String(repeating: "0", count: 1 << 20), id + " ", " " + id, id + "\0",
                          String(repeating: "a", count: 1 << 20)] {
            XCTAssertNil(decode(info(["meetingID": oversized])), "\(oversized.utf8.count) bytes")
        }
    }

    func testAnOffsetPastTheLongestMeetingIsRefused() {
        XCTAssertEqual(decode(info(["offsetSeconds": 86_400.0]))?.offsetSeconds, 86_400)
        for offset in [86_400.001, 1e9, 1e100, .greatestFiniteMagnitude] as [Double] {
            XCTAssertNil(decode(info(["offsetSeconds": offset])), "\(offset)")
            // It is never sent either.
            XCTAssertEqual(YapPlaybackHandoff(meetingID: Self.id, offsetSeconds: offset).offsetSeconds, 86_400)
        }
    }

    func testNothingIsHandedOverUnderPrivacyLock() {
        let entry = YapMeetingLibrary.localID(Self.id)
        XCTAssertNil(YapPlaybackHandoff(entryID: entry, offsetSeconds: 5, isPrivacyLocked: true))
        XCTAssertEqual(YapPlaybackHandoff(entryID: entry, offsetSeconds: 5, isPrivacyLocked: false)?.meetingID, Self.id)
        // A meeting from the Mac goes by the Mac's own id, and one that is no UUID by none.
        XCTAssertEqual(
            YapPlaybackHandoff(entryID: Self.id.uuidString.lowercased(), offsetSeconds: 5, isPrivacyLocked: false)?.meetingID,
            Self.id)
        XCTAssertNil(YapPlaybackHandoff(entryID: "standup", offsetSeconds: 5, isPrivacyLocked: false))
    }

    // MARK: - Publisher

    @MainActor
    private final class Playhead {
        let position = CurrentValueSubject<Double, Never>(0)
        let playing = CurrentValueSubject<Bool, Never>(false)

        func offer(_ publisher: YapPlaybackHandoffPublisher, _ entryID: String?) {
            publisher.offer(entryID: entryID, positions: position, playing: playing)
        }
    }

    @MainActor
    func testTheOfferFollowsThePlayheadAndSaysNothingElse() throws {
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let publisher = YapPlaybackHandoffPublisher(gate: gate)
        let playhead = Playhead()
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        let activity = try XCTUnwrap(publisher.activity)
        XCTAssertEqual(activity.activityType, YapPlaybackHandoff.activityType)
        XCTAssertTrue(activity.isEligibleForHandoff)
        XCTAssertFalse(activity.isEligibleForSearch)
        XCTAssertFalse(activity.isEligibleForPublicIndexing)
        XCTAssertNil(activity.webpageURL)

        playhead.position.send(93.5)
        publisher.userActivityWillSave(activity)
        XCTAssertEqual(activity.title, "Yap Meeting")
        XCTAssertEqual(Set((activity.userInfo ?? [:]).keys), ["meetingID", "offsetSeconds", "v"])
        XCTAssertEqual(decode(activity.userInfo), YapPlaybackHandoff(meetingID: Self.id, offsetSeconds: 93.5))
        publisher.withdraw()
    }

    @MainActor
    func testASeekAndAPauseAreOfferedAtOnceAndAPlayingStepIsNot() throws {
        let publisher = YapPlaybackHandoffPublisher(gate: YapMeetingPlaybackGate(isLocked: false))
        let playhead = Playhead()
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        let activity = try XCTUnwrap(publisher.activity)

        activity.needsSave = false
        playhead.position.send(0.05)
        XCTAssertFalse(activity.needsSave)
        playhead.position.send(300)
        XCTAssertTrue(activity.needsSave)
        activity.needsSave = false
        playhead.playing.send(true)
        XCTAssertTrue(activity.needsSave)
        activity.needsSave = false
        playhead.playing.send(false)
        XCTAssertTrue(activity.needsSave)
        publisher.withdraw()
    }

    @MainActor
    func testPrivacyLockTakesTheOfferBackInTheSameCall() throws {
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let publisher = YapPlaybackHandoffPublisher(gate: gate)
        let playhead = Playhead()
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        let activity = try XCTUnwrap(publisher.activity)

        gate.setLocked(true)
        XCTAssertNil(publisher.activity)
        // A save the system had already asked for, and a playhead still moving, bring nothing back.
        playhead.position.send(40)
        publisher.userActivityWillSave(activity)
        XCTAssertEqual(activity.userInfo?.count ?? 0, 0)
        // Nor is anything offered while the lock is on.
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        XCTAssertNil(publisher.activity)

        gate.setLocked(false)
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        XCTAssertNotNil(publisher.activity)
        publisher.withdraw()
        XCTAssertNil(publisher.activity)
    }

    /// The system may still ask on behalf of an activity that was taken back. It must not be
    /// given the meeting that is on offer by then.
    @MainActor
    func testAnActivityThatWasTakenBackIsNeverFilledAgain() throws {
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let publisher = YapPlaybackHandoffPublisher(gate: gate)
        let playhead = Playhead()
        playhead.position.send(12)
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        let stale = try XCTUnwrap(publisher.activity)
        XCTAssertEqual(decode(stale.userInfo)?.meetingID, Self.id)

        // Another meeting is on offer.
        let other = UUID()
        playhead.offer(publisher, YapMeetingLibrary.localID(other))
        let active = try XCTUnwrap(publisher.activity)
        XCTAssertFalse(active === stale)
        XCTAssertEqual(stale.userInfo?.count ?? 0, 0, "taken back, it is empty")
        playhead.position.send(300)
        publisher.userActivityWillSave(stale)
        XCTAssertEqual(stale.userInfo?.count ?? 0, 0)
        publisher.userActivityWillSave(active)
        XCTAssertEqual(decode(active.userInfo), YapPlaybackHandoff(meetingID: other, offsetSeconds: 300))

        // One that was never this publisher's, already carrying something, is emptied too.
        let foreign = NSUserActivity(activityType: YapPlaybackHandoff.activityType)
        foreign.userInfo = ["meetingID": "x"]
        publisher.userActivityWillSave(foreign)
        XCTAssertEqual(foreign.userInfo?.count ?? 0, 0)

        // Nothing is on offer, whether the page closed or Privacy Lock came on.
        publisher.withdraw()
        for activity in [stale, active] {
            publisher.userActivityWillSave(activity)
            XCTAssertEqual(activity.userInfo?.count ?? 0, 0)
        }
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        let locked = try XCTUnwrap(publisher.activity)
        gate.setLocked(true)
        publisher.userActivityWillSave(locked)
        XCTAssertEqual(locked.userInfo?.count ?? 0, 0)
    }

    @MainActor
    func testAMeetingThatMayNotBeOfferedReplacesTheOneThatWas() {
        let publisher = YapPlaybackHandoffPublisher(gate: YapMeetingPlaybackGate(isLocked: false))
        let playhead = Playhead()
        playhead.offer(publisher, YapMeetingLibrary.localID(Self.id))
        XCTAssertNotNil(publisher.activity)
        playhead.offer(publisher, nil)
        XCTAssertNil(publisher.activity)
    }

    // MARK: - The Apps

    func testThePageOffersAndWithdraws() throws {
        let page = try source("ios/Yap/Views/MeetingDetailView.swift")
        XCTAssertTrue(page.contains("isPrivacyLocked || entry.isLocked || entry.isRecording ? nil : entry.id"))
        XCTAssertTrue(page.contains("playback.unload()\n                handoff.withdraw()"))
        XCTAssertTrue(page.contains("handoff.withdraw()\n            playback.stop()"))
        // Picked up on an iPhone, a meeting only ever stops what is playing.
        XCTAssertTrue(page.contains(
            ".onContinueUserActivity(YapPlaybackHandoff.activityType) { _ in\n            playback.pause()\n        }"))
    }

    func testBothAppsDeclareTheActivityAndHaveOneTeam() throws {
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(try source("ios/Yap/Info.plist").utf8), format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSUserActivityTypes"] as? [String], [YapPlaybackHandoff.activityType])
        XCTAssertTrue(try source("scripts/build-native.mjs").contains(
            "<key>NSUserActivityTypes</key><array><string>\(YapPlaybackHandoff.activityType)</string></array>"))

        // Handoff only works between apps of one team.
        let project = try source("ios/Yap.xcodeproj/project.pbxproj")
        let teams = Set(project.components(separatedBy: "\n").filter { $0.contains("DEVELOPMENT_TEAM = ") }
            .map { $0.trimmingCharacters(in: .whitespaces) })
        XCTAssertEqual(teams, ["DEVELOPMENT_TEAM = R9QFK9NM3Y;"])
        XCTAssertTrue(try source("native/Sources/yap-helper/Updater.swift").contains("officialTeamID = \"R9QFK9NM3Y\""))
        XCTAssertTrue(try source("bin/yap.js").contains("OFFICIAL_TEAM_ID = 'R9QFK9NM3Y'"))
    }
}
