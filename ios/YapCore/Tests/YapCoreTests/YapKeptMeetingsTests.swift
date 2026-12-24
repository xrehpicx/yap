import XCTest
@testable import YapCore

/// Meetings and photos that somebody else shared, among this person's own.
final class YapKeptMeetingsTests: XCTestCase {
    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func session(_ sharedBy: String? = "Maya") -> YapMeetingSession {
        YapMeetingSession(title: "Trip", startedAt: Date(timeIntervalSince1970: 1_790_000_000), isActive: false, sharedBy: sharedBy)
    }

    /// Six hundred turns: more than the timeline of this iPhone has room for.
    func testALongMeetingIsKeptWholeAndApartFromTheTimeline() throws {
        let lock = Lock(), folder = folder(), kept = YapKeptMeetings(directory: folder, isLocked: { lock.isOn }), meeting = session(), own = session(nil)
        let turns = (0..<600).map { YapTranscriptTurn(speaker: "Maya", text: "\($0)", timestamp: meeting.startedAt + Double($0), source: .meeting) }
        try kept.save(turns, for: meeting.id)
        let read = kept.turns(of: [own, meeting])
        XCTAssertEqual(read.map(\.text), (0..<600).map(String.init))
        XCTAssertTrue(read.allSatisfy { $0.sessionId == meeting.id })
        XCTAssertEqual(kept.turns(of: [own]), [])
        let entry = try XCTUnwrap(YapMeetingLibrary.entries(sessions: [meeting], vibes: [], turns: read).first)
        XCTAssertEqual(entry.turns.count, 600)
        XCTAssertEqual(entry.session?.sharedBy, "Maya")
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        kept.sweep(keeping: [])
        XCTAssertEqual(kept.turns(of: [meeting]).count, 600, "no meetings at all may be that they could not be read")
        kept.sweep(keeping: [own])
        XCTAssertEqual(kept.turns(of: [meeting]), [])
    }

    func testNothingIsReadOrKeptUnderTheLock() throws {
        let lock = Lock(), folder = folder(), kept = YapKeptMeetings(directory: folder, isLocked: { lock.isOn }), meeting = session()
        let turns = [YapTranscriptTurn(speaker: "Maya", text: "a secret", source: .meeting)]
        lock.isOn = true
        XCTAssertThrowsError(try kept.save(turns, for: meeting.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        lock.isOn = false
        try kept.save(turns, for: meeting.id)
        lock.isOn = true
        XCTAssertEqual(kept.turns(of: [meeting]), [])
        kept.remove(meeting.id)
        lock.isOn = false
        XCTAssertEqual(kept.turns(of: [meeting]), [])
    }

    func testWhoItIsFromStaysWithItAndOldRecordsAreRead() throws {
        let meeting = session(), again = try JSONDecoder().decode(YapMeetingSession.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(again, meeting)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session(nil))) as? [String: Any])
        XCTAssertNil(record["sharedBy"])
        record["sharedBy"] = nil
        XCTAssertNil(try JSONDecoder().decode(YapMeetingSession.self, from: JSONSerialization.data(withJSONObject: record)).sharedBy)
        let moment = YapVisualMoment(kind: .ambientPhoto, sharedBy: "Maya")
        XCTAssertEqual(try JSONDecoder().decode(YapVisualMoment.self, from: JSONEncoder().encode(moment)).sharedBy, "Maya")
        let own = try JSONEncoder().encode(YapVisualMoment(kind: .ambientPhoto))
        XCTAssertFalse(String(decoding: own, as: UTF8.self).contains("sharedBy"), "one's own records are as they were")
    }
}
