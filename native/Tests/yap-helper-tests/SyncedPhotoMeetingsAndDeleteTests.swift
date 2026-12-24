import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@testable import yap_helper

/// Photos a paired iPhone took for a meeting on this Mac: how Meetings reads them, what a photo
/// that belongs to a meeting and to Ambient at once is and how each side lets go of it, and how
/// the iPhone takes one back (`DELETE /v1/media/<id>`). Every folder is the test's own.
final class SyncedPhotoMeetingsAndDeleteTests: XCTestCase {
    private var tmp: URL!
    /// 2027-01-15 08:00 UTC.
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let today = "2027-01-15"

    private var media: URL { tmp.appendingPathComponent("SyncedMedia", isDirectory: true) }
    private var meetings: URL { tmp.appendingPathComponent("Meetings", isDirectory: true) }
    private var covers: URL { tmp.appendingPathComponent("home/covers", isDirectory: true) }

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-meeting-photos-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - Fixtures

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func jpeg(width: Int = 96, height: Int = 48) throws -> Data {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            pixels[index * 4] = 200
            pixels[index * 4 + 1] = 120
            pixels[index * 4 + 2] = 40
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// Writes a photo and its sidecar the way the endpoint leaves them, and returns its id.
    @discardableResult
    private func writePhoto(
        id: String = UUID().uuidString, takenAt: Date, kind: PhoneSyncMediaKind = .whiteboard,
        attachedTo: PhoneSyncMediaAttachment = .meeting, sessionId: String? = nil, alsoAmbient: Bool? = nil,
        ambientSessionId: String? = nil, caption: String? = nil, ocr: String? = nil, momentId: String? = nil,
        receivedAt: Date? = nil, deviceId: String? = "IPHONE-1"
    ) throws -> String {
        let day = PhoneSyncVibes.dayKey(for: takenAt, calendar: calendar)
        let directory = media.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let picture = try jpeg()
        XCTAssertTrue(PhoneSyncMediaFiles.write(picture, to: directory.appendingPathComponent("\(id).jpg")))
        let record = PhoneSyncMediaRecord(
            id: id, momentId: momentId, capturedAt: iso(takenAt), receivedAt: iso(receivedAt ?? takenAt),
            kind: kind.rawValue, dateKey: day, caption: caption, ocrText: ocr, attachedTo: attachedTo.rawValue,
            sessionId: sessionId, useAsDayCover: false, mimeType: "image/jpeg", fileName: "\(id).jpg",
            bytes: picture.count, deviceId: deviceId, dayCoverFileName: nil, alsoAttachedToAmbient: alsoAmbient,
            ambientSessionId: ambientSessionId)
        let data = try XCTUnwrap(PhoneSyncMediaFiles.encoded(record))
        XCTAssertTrue(PhoneSyncMediaFiles.write(data, to: directory.appendingPathComponent("\(id).json")))
        return id
    }

    private var dayDirectory: URL { media.appendingPathComponent(today, isDirectory: true) }

    private func sidecar(_ id: String) -> PhoneSyncMediaRecord? {
        PhoneSyncMediaFiles.record(inSidecar: "\(id).json", of: dayDirectory)
    }

    /// The sidecar's own JSON keys, as they are on disk.
    private func sidecarKeys(_ id: String) throws -> Set<String> {
        let data = try Data(contentsOf: dayDirectory.appendingPathComponent("\(id).json"))
        return Set(try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
    }

    private func exists(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: dayDirectory.appendingPathComponent("\(id).json").path)
            || FileManager.default.fileExists(atPath: dayDirectory.appendingPathComponent("\(id).jpg").path)
    }

    /// A finished session on disk that began at `start` and ran for `duration`.
    @discardableResult
    private func writeSession(id: String, start: Date, duration: TimeInterval = 600, isAmbient: Bool) throws -> URL {
        var doc = MeetingTranscriptDocument(
            id: id, title: isAmbient ? "Ambient" : "Design review", createdAt: iso(start),
            endedAt: iso(start.addingTimeInterval(duration)), status: .completed, captureMode: .singleMic,
            languageMode: .auto, speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja", isYou: false)],
            segments: [MeetingSegment(
                id: "s1", speakerId: "S0", speakerLabel: "S0", start: 0, end: 8, text: "Let us look at the board.",
                channel: .mic)],
            metrics: MeetingQualityMetadata(durationSeconds: duration), isPinned: false, isAmbient: isAmbient)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        let dir = meetings.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        try MeetingStore.saveSummary(MeetingStore.summaryRecord(for: doc, directoryPath: dir.path), in: dir)
        return dir
    }

    private func seal(_ directory: URL) throws {
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: directory))
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: directory))
    }

    private func upload(
        at taken: Date, kind: PhoneSyncMediaKind = .whiteboard, meetingId: String? = nil
    ) throws -> PhoneSyncMediaUpload {
        PhoneSyncMediaUpload(
            id: UUID().uuidString, echoedID: "x", momentId: nil, capturedAt: taken, kind: kind, dateKey: nil,
            meetingId: meetingId, caption: nil, ocrText: nil, useAsDayCover: false, format: .jpeg, image: try jpeg())
    }

    private func environment() -> PhoneSyncMediaEnvironment {
        var environment = PhoneSyncMediaEnvironment()
        environment.root = media
        environment.meetingsRoot = meetings
        environment.homeCovers = covers
        environment.ambientVaultLocked = false
        environment.calendar = calendar
        return environment
    }

    private func ambientPhotos(locked: Bool = false, unlocked: String? = nil) -> [AmbientSyncedPhoto] {
        AmbientTimelineStore.loadSyncedPhotos(
            root: media, meetingsRoot: meetings, ambientVaultLocked: locked, unlockedSessionId: unlocked,
            calendar: calendar)
    }

    private func meetingPhotos(_ id: String, locked: Bool = false) -> [AmbientSyncedPhoto] {
        MeetingSyncedPhotos.photos(
            for: id,
            in: MeetingSyncedPhotos.load(root: media, meetingsRoot: meetings, ambientVaultLocked: locked, calendar: calendar))
    }

    // MARK: The endpoint, driven as an iPhone drives it

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private final class Box: @unchecked Sendable {
        var media = PhoneSyncMediaEnvironment()
        private let lock = NSLock()
        private var told: [PhoneSyncMediaRecord] = []
        private var days: [String] = []
        private var asked = 0

        func note(_ record: PhoneSyncMediaRecord) { lock.withLock { told.append(record) } }
        func noteCover(_ day: String) { lock.withLock { days.append(day) } }
        var changes: [PhoneSyncMediaRecord] { lock.withLock { told } }
        var coverChanges: [String] { lock.withLock { days } }
        func nextAsk() -> Int { lock.withLock { asked += 1; return asked } }
    }

    private struct Rig {
        let engine: PhoneSyncEngine
        let box: Box
    }

    private let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391)

    private func makeRig() -> Rig {
        let clock = Clock(t0)
        let box = Box()
        box.media = environment()
        box.media.mediaChanged = { [box] record in box.note(record) }
        box.media.dayCoverChanged = { [box] day in box.noteCover(day) }
        var vibes = PhoneSyncVibesEnvironment()
        vibes.meetingsRoot = meetings
        vibes.historyURL = tmp.appendingPathComponent("history.jsonl")
        vibes.homeCovers = covers
        vibes.ambientCovers = tmp.appendingPathComponent("ambient/covers", isDirectory: true)
        vibes.vibeCovers = tmp.appendingPathComponent("vibes/covers", isDirectory: true)
        vibes.personaURL = tmp.appendingPathComponent("vibe-persona.json")
        vibes.ambientVaultLocked = false
        vibes.calendar = calendar
        let host = PhoneSyncEngine.Host(
            readConfig: { Config() }, applyConfig: { _ in }, historyURL: tmp.appendingPathComponent("history.jsonl"),
            macName: { "Raj’s MacBook Pro" }, fallbackHost: { "192.168.1.20" }, now: { clock.now },
            vibesEnvironment: { vibes })
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("phone-sync-devices.json")),
            stateURL: tmp.appendingPathComponent("phone-sync-state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("Logs/yap/iphone.log")))
        engine.media.environment = { box.media }
        return Rig(engine: engine, box: box)
    }

    private func request(
        _ method: String, _ path: String, token: String? = nil, json: Any? = nil
    ) throws -> PhoneSyncHTTPRequest {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        return PhoneSyncHTTPRequest(
            method: method, path: path, headers: headers,
            body: try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data())
    }

    private func pair(_ rig: Rig, deviceId: String = "IPHONE-1") async throws -> String {
        let code = rig.engine.pairing.begin()
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/pair", json: ["pin": code.pin, "deviceName": "Raj’s iPhone", "deviceId": deviceId]),
            connection: connection)
        XCTAssertEqual(response.status, 200)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        return try XCTUnwrap(object["token"] as? String)
    }

    private func body(id: String = UUID().uuidString, _ changes: [String: Any] = [:]) throws -> [String: Any] {
        var body: [String: Any] = [
            "id": id, "capturedAt": iso(t0.addingTimeInterval(-20)), "kind": "whiteboard",
            "useAsDayCover": false, "mimeType": "image/jpeg", "imageBase64": try jpeg().base64EncodedString(),
        ]
        for (key, value) in changes { body[key] = value }
        return body
    }

    private func post(_ rig: Rig, token: String, _ body: [String: Any]) async throws -> PhoneSyncMediaResponse {
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/media", token: token, json: body), connection: connection)
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        return try JSONDecoder().decode(PhoneSyncMediaResponse.self, from: response.body)
    }

    private func delete(_ rig: Rig, token: String?, _ id: String) async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(to: try request("DELETE", "/v1/media/\(id)", token: token), connection: connection)
    }

    private func settle(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: - 1. Meetings: the meeting being recorded, a saved one, and one deleted

    func testMeetingLoaderReturnsOneMeetingsPicturesOldestFirst() throws {
        let later = try writePhoto(takenAt: t0.addingTimeInterval(-100), kind: .slide, sessionId: "mtg-1", caption: "Pricing")
        let earlier = try writePhoto(takenAt: t0.addingTimeInterval(-400), sessionId: "mtg-1", ocr: "Q3 goals")
        let other = try writePhoto(takenAt: t0.addingTimeInterval(-300), sessionId: "mtg-2")
        // Not a meeting's: kept with nothing, and a picture chosen for a day.
        try writePhoto(takenAt: t0.addingTimeInterval(-250), kind: .ambientPhoto, attachedTo: .ambient)
        try writePhoto(takenAt: t0.addingTimeInterval(-240), kind: .dayCover, attachedTo: .dayCover, sessionId: "mtg-1")
        // An edited photo: only its newest version.
        let moment = UUID().uuidString
        try writePhoto(
            takenAt: t0.addingTimeInterval(-200), sessionId: "mtg-1", caption: "old words", momentId: moment,
            receivedAt: t0.addingTimeInterval(-200))
        let edited = try writePhoto(
            takenAt: t0.addingTimeInterval(-200), sessionId: "mtg-1", caption: "new words", momentId: moment,
            receivedAt: t0.addingTimeInterval(-150))
        // A picture that is a link is not one of this Mac's files.
        let linked = try writePhoto(takenAt: t0.addingTimeInterval(-90), sessionId: "mtg-1")
        let outside = tmp.appendingPathComponent("elsewhere.jpg")
        try jpeg().write(to: outside)
        try FileManager.default.removeItem(at: dayDirectory.appendingPathComponent("\(linked).jpg"))
        try FileManager.default.createSymbolicLink(
            at: dayDirectory.appendingPathComponent("\(linked).jpg"), withDestinationURL: outside)

        let mine = meetingPhotos("mtg-1")
        XCTAssertEqual(mine.map(\.id), [earlier, edited, later])
        XCTAssertEqual(mine.map(\.caption), [nil, "new words", "Pricing"])
        XCTAssertEqual(mine.first?.ocrText, "Q3 goals")
        XCTAssertEqual(mine.map(\.kindLabel), ["Whiteboard", "Whiteboard", "Slide"])
        XCTAssertTrue(mine.allSatisfy { $0.meetingId == "mtg-1" && $0.sessionId == nil })
        XCTAssertEqual(meetingPhotos("MTG-1").count, 3, "identifiers are compared as the endpoint compares them")
        XCTAssertEqual(meetingPhotos("mtg-2").map(\.id), [other])
        XCTAssertEqual(meetingPhotos("mtg-3"), [])
        XCTAssertEqual(MeetingSyncedPhotos.photos(for: nil, in: mine), [])
        XCTAssertEqual(MeetingSyncedPhotos.photos(for: "", in: mine), [])
        XCTAssertEqual(MeetingSyncedPhotos.countLabel(1), "1 photo from iPhone")
        XCTAssertEqual(MeetingSyncedPhotos.countLabel(3), "3 photos from iPhone")
    }

    func testMeetingLoaderLeavesWhatIsAmbientsBehindTheVault() throws {
        let board = try writePhoto(takenAt: t0.addingTimeInterval(-300), sessionId: "mtg-1")
        let both = try writePhoto(
            takenAt: t0.addingTimeInterval(-200), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-1")
        // An Ambient photo is the vault's even when a meeting has it.
        let ambientKind = try writePhoto(takenAt: t0.addingTimeInterval(-100), kind: .ambientPhoto, sessionId: "mtg-1")
        // An Ambient moment that was later made a meeting keeps its photos under its own name.
        let promoted = try writePhoto(
            takenAt: t0.addingTimeInterval(-50), kind: .whiteboard, attachedTo: .ambient, sessionId: "amb-promoted")
        let sealedDir = try writeSession(id: "amb-sealed", start: t0.addingTimeInterval(-900), isAmbient: true)
        try seal(sealedDir)
        try writePhoto(takenAt: t0.addingTimeInterval(-880), kind: .whiteboard, attachedTo: .ambient, sessionId: "amb-sealed")

        XCTAssertEqual(meetingPhotos("mtg-1").map(\.id), [board, both, ambientKind])
        XCTAssertEqual(meetingPhotos("amb-promoted").map(\.id), [promoted])
        XCTAssertEqual(meetingPhotos("amb-sealed"), [], "a sealed moment shows nothing of itself")

        // The vault locked: the meeting keeps its whiteboards, and nothing that is Ambient's.
        XCTAssertEqual(meetingPhotos("mtg-1", locked: true).map(\.id), [board, both])
        XCTAssertEqual(meetingPhotos("amb-promoted", locked: true), [])
    }

    func testPhotoTakenDuringAMeetingReachesTheStoreAsItArrivesAndStaysOnceSaved() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-live", startedAt: t0.addingTimeInterval(-300))
        let store = AppStore(config: Config(), state: DaemonState())
        store.activeMeetingId = "mtg-live"
        XCTAssertEqual(store.meetingPhotos(for: store.activeMeetingId), [])

        let first = UUID().uuidString
        let reply = try await post(rig, token: token, try body(id: first, ["caption": "Architecture"]))
        XCTAssertEqual(reply.attachedTo, "meeting")
        XCTAssertEqual(reply.sessionId, "mtg-live")
        XCTAssertEqual(rig.box.changes.map(\.id), [first], "what tells the app to read again")

        // What the app does when it is told: nothing is reopened, the meeting just has it.
        store.reloadMeetingSyncedMedia(root: media, meetingsRoot: meetings)
        await settle("live photo") { store.meetingPhotos(for: "mtg-live").map(\.id) == [first] }
        XCTAssertEqual(store.meetingPhotos(for: "mtg-live").first?.caption, "Architecture")

        let second = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: second, ["kind": "slide", "capturedAt": iso(t0.addingTimeInterval(-5))]))
        store.reloadMeetingSyncedMedia(root: media, meetingsRoot: meetings)
        await settle("second photo") { store.meetingPhotos(for: "mtg-live").map(\.id) == [first, second] }

        // The meeting stops and is saved under the same identifier: its pictures are still its.
        rig.box.media.activeMeeting = nil
        try writeSession(id: "mtg-live", start: t0.addingTimeInterval(-300), isAmbient: false)
        store.activeMeetingId = nil
        store.reloadMeetingSyncedMedia(root: media, meetingsRoot: meetings)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(store.meetingPhotos(for: "mtg-live").map(\.id), [first, second])
        XCTAssertEqual(store.meetingPhotos(for: "another"), [])

        // With this Mac's real folder, under test, nothing is read at all.
        let untouched = AppStore(config: Config(), state: DaemonState())
        untouched.reloadMeetingSyncedMedia()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(untouched.meetingSyncedMedia, [])
    }

    func testDeletingAMeetingRemovesItsPicturesAndTheCoverMadeFromOne() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        try writeSession(id: "mtg-1", start: t0.addingTimeInterval(-600), isAmbient: false)
        try writeSession(id: "mtg-2", start: t0.addingTimeInterval(-9000), isAmbient: false)

        // A whiteboard of the meeting that is also the day's cover.
        let coverPhoto = UUID().uuidString
        let kept = try await post(rig, token: token, try body(id: coverPhoto, ["meetingId": "mtg-1", "useAsDayCover": true]))
        XCTAssertEqual(kept.sessionId, "mtg-1")
        XCTAssertTrue(kept.dayCoverUpdated)
        let coverFile = try XCTUnwrap(sidecar(coverPhoto)?.dayCoverFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: covers.appendingPathComponent(coverFile).path))

        let slide = try writePhoto(takenAt: t0.addingTimeInterval(-500), kind: .slide, sessionId: "mtg-1")
        let otherMeeting = try writePhoto(takenAt: t0.addingTimeInterval(-8000), sessionId: "mtg-2")
        let ambient = try writePhoto(takenAt: t0.addingTimeInterval(-450), kind: .ambientPhoto, attachedTo: .ambient)
        // Ambient's as well: it stays for Ambient.
        let both = try writePhoto(
            takenAt: t0.addingTimeInterval(-400), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-1",
            caption: "Shared")
        let changesBefore = rig.box.coverChanges.count

        // The meeting is deleted (its folder goes to the Trash), then its photos.
        try FileManager.default.removeItem(at: meetings.appendingPathComponent("mtg-1"))
        let pruned = PhoneSyncMediaFiles.pruneMeeting(id: "mtg-1", environment: rig.box.media)
        XCTAssertEqual(pruned.removedCount, 2)
        XCTAssertEqual(pruned.detachedCount, 1)
        XCTAssertTrue(pruned.withdrewDayCover)
        XCTAssertTrue(pruned.changedMedia)

        XCTAssertFalse(exists(coverPhoto))
        XCTAssertFalse(exists(slide))
        XCTAssertFalse(FileManager.default.fileExists(atPath: covers.appendingPathComponent(coverFile).path))
        XCTAssertNil(
            PhoneSyncMediaDayCover.manifest(dayKey: today, directory: covers)?.versions.first { $0.fileName == coverFile })
        XCTAssertEqual(rig.box.coverChanges.count, changesBefore + 1, "Home is told its cover went")
        XCTAssertNotNil(sidecar(otherMeeting))
        XCTAssertNotNil(sidecar(ambient))

        // What was both is Ambient's alone now, and says nothing of the meeting.
        let handed = try XCTUnwrap(sidecar(both))
        XCTAssertEqual(handed.attachedTo, "ambient")
        XCTAssertEqual(handed.sessionId, "amb-1")
        XCTAssertNil(handed.alsoAttachedToAmbient)
        XCTAssertNil(handed.ambientSessionId)
        XCTAssertEqual(handed.caption, "Shared")
        XCTAssertEqual(meetingPhotos("mtg-1"), [])
        XCTAssertEqual(meetingPhotos("mtg-2").map(\.id), [otherMeeting])
        XCTAssertEqual(Set(ambientPhotos().map(\.id)), [ambient, both])

        // Asked twice, nothing more goes.
        XCTAssertEqual(PhoneSyncMediaFiles.pruneMeeting(id: "mtg-1", environment: rig.box.media), .init())
    }

    private func cover(named fileName: String) -> HomeDayCoverVersion? {
        PhoneSyncMediaDayCover.manifest(dayKey: today, directory: covers)?.versions.first { $0.fileName == fileName }
    }

    func testTheCoverOfAPictureThatIsBothsIsWithheldWithItsAmbientMoment() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-1", startedAt: t0.addingTimeInterval(-300))
        rig.box.media.liveAmbient = .init(id: "amb-1", startedAt: t0.addingTimeInterval(-900))
        let id = UUID().uuidString
        let kept = try await post(rig, token: token, try body(id: id, ["useAsDayCover": true]))
        XCTAssertEqual(kept.attachedTo, "meeting")
        XCTAssertEqual(kept.ambientSessionId, "amb-1")
        let version = try XCTUnwrap(cover(named: try XCTUnwrap(sidecar(id)?.dayCoverFileName)))
        XCTAssertEqual(version.fromAmbient, true)
        XCTAssertEqual(version.ambientSessionId, "amb-1", "the moment, never the meeting")

        func withholds(locked: Bool) -> Bool {
            HomeCoverVault(ambientVaultLocked: locked, meetingsRoot: meetings).withholds(version)
        }
        XCTAssertFalse(withholds(locked: false))
        XCTAssertTrue(withholds(locked: true))
        try seal(try writeSession(id: "amb-1", start: t0.addingTimeInterval(-900), isAmbient: true))
        XCTAssertTrue(withholds(locked: false), "its moment is sealed")

        // A meeting's alone is not Ambient's, and stays with the vault locked.
        rig.box.media.liveAmbient = nil
        let plain = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: plain, ["useAsDayCover": true]))
        let own = try XCTUnwrap(cover(named: try XCTUnwrap(sidecar(plain)?.dayCoverFileName)))
        XCTAssertNil(own.fromAmbient)
        XCTAssertNil(own.ambientSessionId)
        XCTAssertFalse(HomeCoverVault(ambientVaultLocked: true, meetingsRoot: meetings).withholds(own))
    }

    func testTheCoverOfAPictureThatIsBothsLearnsItsMomentAndIsNeverGivenItsMeetings() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-1", startedAt: t0.addingTimeInterval(-300))
        rig.box.media.liveAmbientDraftStartedAt = t0.addingTimeInterval(-40)
        let id = UUID().uuidString
        let kept = try await post(rig, token: token, try body(id: id, ["useAsDayCover": true]))
        XCTAssertEqual(kept.alsoAttachedToAmbient, true)
        XCTAssertNil(kept.ambientSessionId)
        let coverFile = try XCTUnwrap(sidecar(id)?.dayCoverFileName)
        XCTAssertEqual(cover(named: coverFile)?.fromAmbient, true)
        XCTAssertNil(cover(named: coverFile)?.ambientSessionId, "a meeting's name here would keep the moment's out")

        XCTAssertEqual(PhoneSyncMediaFiles.assignSessionId(
            "amb-new", toUnattachedAmbientIn: t0.addingTimeInterval(-100)...t0, root: media, homeCovers: covers), 1)
        XCTAssertEqual(cover(named: coverFile)?.ambientSessionId, "amb-new")
        XCTAssertEqual(sidecar(id)?.sessionId, "mtg-1")
    }

    func testAnAmbientPictureAMeetingKeepsNeverNamesTheMeetingAsItsMoment() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        // Ambient is off, so there is no moment: the picture is Ambient's by its kind alone.
        rig.box.media.activeMeeting = .init(id: "mtg-1", startedAt: t0.addingTimeInterval(-300))
        let id = UUID().uuidString
        let kept = try await post(rig, token: token, try body(id: id, ["kind": "ambientPhoto", "useAsDayCover": true]))
        XCTAssertEqual(kept.attachedTo, "meeting")
        XCTAssertNil(kept.alsoAttachedToAmbient)
        XCTAssertEqual(sidecar(id)?.sessionId, "mtg-1")
        let version = try XCTUnwrap(cover(named: try XCTUnwrap(sidecar(id)?.dayCoverFileName)))
        XCTAssertEqual(version.fromAmbient, true)
        XCTAssertNil(version.ambientSessionId, "a meeting is no Ambient moment")
        XCTAssertTrue(HomeCoverVault(ambientVaultLocked: true, meetingsRoot: meetings).withholds(version))
    }

    func testForgettingAmbientWithdrawsTheCoverOfAPictureItsMeetingKeeps() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let start = t0.addingTimeInterval(-900)
        try writeSession(id: "mtg-1", start: t0.addingTimeInterval(-300), isAmbient: false)
        try writeSession(id: "amb-1", start: start, isAmbient: true)
        rig.box.media.activeMeeting = .init(id: "mtg-1", startedAt: t0.addingTimeInterval(-300))
        rig.box.media.liveAmbient = .init(id: "amb-1", startedAt: start)
        let id = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: id, ["useAsDayCover": true]))
        let coverFile = try XCTUnwrap(sidecar(id)?.dayCoverFileName)

        let result = AmbientTimelineStore.forgetMoment(
            id: "amb-1", span: start...t0, root: meetings, loopsURL: tmp.appendingPathComponent("loops.json"),
            cuesURL: tmp.appendingPathComponent("cues.json"), mediaRoot: media, homeCovers: covers)
        XCTAssertEqual(result.media.removedCount, 0)
        XCTAssertEqual(result.media.detachedCount, 1)
        XCTAssertTrue(result.media.withdrewDayCover, "Home is told")
        XCTAssertNil(cover(named: coverFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: covers.appendingPathComponent(coverFile).path))

        // The meeting has its picture still, and nothing of it says Ambient or cover.
        let record = try XCTUnwrap(sidecar(id))
        XCTAssertEqual(record.sessionId, "mtg-1")
        XCTAssertFalse(record.isAlsoAmbient)
        XCTAssertNil(record.dayCoverFileName)
        XCTAssertFalse(record.useAsDayCover)
        XCTAssertEqual(meetingPhotos("mtg-1").map(\.id), [id])
        XCTAssertEqual(ambientPhotos(), [])
    }

    func testDeletingAMeetingWithdrawsTheCoverOfAPictureItHandsToAmbient() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-1", startedAt: t0.addingTimeInterval(-300))
        rig.box.media.liveAmbient = .init(id: "amb-1", startedAt: t0.addingTimeInterval(-900))
        let id = UUID().uuidString
        let kept = try await post(rig, token: token, try body(id: id, ["useAsDayCover": true]))
        XCTAssertEqual(kept.alsoAttachedToAmbient, true)
        let coverFile = try XCTUnwrap(sidecar(id)?.dayCoverFileName)
        XCTAssertEqual(cover(named: coverFile)?.fromAmbient, true, "kept with the meeting, and Ambient's as well")
        XCTAssertEqual(cover(named: coverFile)?.ambientSessionId, "amb-1")

        rig.box.media.activeMeeting = nil
        let pruned = MeetingSyncedPhotos.forgetMeeting(id: "mtg-1", mediaRoot: media, meetingsRoot: meetings, homeCovers: covers)
        XCTAssertEqual(pruned.removedCount, 0)
        XCTAssertEqual(pruned.detachedCount, 1)
        XCTAssertTrue(pruned.withdrewDayCover)
        let handed = try XCTUnwrap(sidecar(id))
        XCTAssertEqual(handed.attachedTo, "ambient")
        XCTAssertEqual(handed.sessionId, "amb-1")
        XCTAssertNil(handed.dayCoverFileName)
        XCTAssertFalse(handed.useAsDayCover)
        XCTAssertFalse(FileManager.default.fileExists(atPath: covers.appendingPathComponent(coverFile).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dayDirectory.appendingPathComponent("\(id).jpg").path))
    }

    func testDeletingAMeetingNeverReachesTheRealSyncedMediaFolderUnderTest() {
        XCTAssertTrue(TestDataGuard.isRunningUnderXCTest)
        XCTAssertTrue(TestDataGuard.refusesToTouch(PhoneSyncMedia.rootDirectory))
        // Every default names this Mac's real folders: nothing is read, nothing removed.
        XCTAssertEqual(MeetingSyncedPhotos.forgetMeeting(id: "any-meeting"), .init())
        var real = PhoneSyncMediaEnvironment()
        XCTAssertEqual(PhoneSyncMediaFiles.pruneMeeting(id: "any-meeting", environment: real), .init())
        XCTAssertEqual(PhoneSyncMediaFiles.moveMeetingPhotos(from: ["a"], to: "b", environment: real), 0)
        XCTAssertTrue(
            PhoneSyncMediaFiles.takeBack(id: UUID().uuidString, deviceId: "IPHONE-1", environment: real).removed.isEmpty)
        // The test's own folder for photos, the real one for covers: still refused.
        real.root = media
        XCTAssertEqual(PhoneSyncMediaFiles.pruneMeeting(id: "any-meeting", environment: real), .init())
        // And an identifier that could name a path is never looked for.
        XCTAssertEqual(PhoneSyncMediaFiles.pruneMeeting(id: "../Meetings", environment: environment()), .init())
    }

    func testCombinedMeetingKeepsThePicturesOfTheMeetingsItReplaced() throws {
        let a = try writePhoto(takenAt: t0.addingTimeInterval(-900), sessionId: "mtg-a")
        let b = try writePhoto(
            takenAt: t0.addingTimeInterval(-300), kind: .slide, sessionId: "mtg-b", alsoAmbient: true,
            ambientSessionId: "amb-1")
        let other = try writePhoto(takenAt: t0.addingTimeInterval(-200), sessionId: "mtg-c")
        let ambient = try writePhoto(
            takenAt: t0.addingTimeInterval(-100), kind: .ambientPhoto, attachedTo: .ambient, sessionId: "mtg-a")

        XCTAssertEqual(
            PhoneSyncMediaFiles.moveMeetingPhotos(from: ["mtg-a", "mtg-b"], to: "mtg-ab", environment: environment()), 2)
        XCTAssertEqual(meetingPhotos("mtg-ab").map(\.id), [a, b])
        XCTAssertEqual(sidecar(b)?.ambientSessionId, "amb-1", "what Ambient has of it is untouched")
        XCTAssertEqual(sidecar(other)?.sessionId, "mtg-c")
        XCTAssertEqual(sidecar(ambient)?.sessionId, "mtg-a", "only what is kept with a meeting moves")
        XCTAssertEqual(
            PhoneSyncMediaFiles.moveMeetingPhotos(from: ["mtg-c"], to: "../x", environment: environment()), 0)
    }

    @MainActor
    func testMeetingPhotoBarLaysOutWithPicturesAndDrawsNothingWithout() throws {
        let swatch = NSImage(size: NSSize(width: 96, height: 64), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            rect.fill()
            return true
        }
        let photos = (0..<3).map { index in
            AmbientSyncedPhoto(
                id: "P\(index)", momentId: nil, capturedAt: t0.addingTimeInterval(Double(index) * 60), receivedAt: t0,
                kind: index == 1 ? .slide : .whiteboard, dateKey: today, caption: "Board \(index)", ocrText: nil,
                attachedTo: "meeting", sessionId: nil, imageURL: tmp.appendingPathComponent("missing-\(index).jpg"),
                bytes: 10, meetingId: "mtg-1")
        }

        func size<V: View>(_ view: V, name: String) -> CGSize {
            let host = NSHostingView(rootView: view.frame(width: 520))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 200), styleMask: [.borderless], backing: .buffered,
                defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let fitting = host.fittingSize
            if let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"], !folder.isEmpty, fitting.height > 1,
               let rep = host.bitmapImageRepForCachingDisplay(in: NSRect(origin: .zero, size: fitting))
            {
                host.frame = NSRect(origin: .zero, size: fitting)
                host.layoutSubtreeIfNeeded()
                host.cacheDisplay(in: host.bounds, to: rep)
                let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("\(name).png")
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            return fitting
        }

        let with = size(
            MeetingSyncedPhotosBar(photos: photos, previewImages: ["P0": swatch, "P1": swatch, "P2": swatch])
                .padding(12).background(Color(nsColor: .windowBackgroundColor)),
            name: "meeting-photos-bar")
        XCTAssertGreaterThan(with.height, MeetingSyncedPhotosBar.thumbHeight, "the pictures and their heading")
        let without = size(MeetingSyncedPhotosBar(photos: []), name: "meeting-photos-none")
        XCTAssertLessThan(without.height, 2, "no pictures, no row")

        // The two places a meeting shows them: while it is recorded, and once it is saved.
        func window(_ store: AppStore, size: CGSize, name: String) -> NSBitmapImageRep? {
            let host = NSHostingView(rootView: MainWindowView(store: store))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            host.sizingOptions = []
            window.contentView = host
            defer { window.contentView = nil }
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            host.layoutSubtreeIfNeeded()
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
            else { return nil }
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            if let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"], !folder.isEmpty {
                let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("\(name).png")
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            return rep
        }
        func seeded() -> AppStore {
            let store = AppStore(config: Config(), state: DaemonState())
            store.showOnboarding = false
            store.meetingSyncedMedia = photos
            store.meetingPhotoPreviewImages = ["P0": swatch, "P1": swatch, "P2": swatch]
            return store
        }

        let live = seeded()
        live.isRecordingMeeting = true
        live.viewingLiveMeeting = true
        live.activeMeetingId = "mtg-1"
        live.meetingActiveTitle = "Roadmap review"
        live.meetingElapsedSeconds = 138
        XCTAssertEqual(live.meetingPhotos(for: live.activeMeetingId).count, 3)
        XCTAssertNotNil(window(live, size: CGSize(width: 780, height: 520), name: "meeting-photos-live"))

        let saved = seeded()
        let doc = MeetingTranscriptDocument(
            id: "mtg-1", title: "Roadmap review", createdAt: iso(t0), endedAt: iso(t0.addingTimeInterval(600)),
            status: .completed, captureMode: .singleMic, speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja")],
            segments: [MeetingSegment(
                id: "s1", speakerId: "S0", speakerLabel: "S0", start: 2, end: 9, text: "Here is the plan on the board.",
                channel: .mic)],
            metrics: MeetingQualityMetadata(durationSeconds: 600))
        saved.setPreviewMeeting(doc: doc, notes: "")
        XCTAssertEqual(saved.meetingPhotos(for: saved.selectedMeetingId).count, 3)
        XCTAssertNotNil(window(saved, size: CGSize(width: 820, height: 560), name: "meeting-photos-saved"))
    }

    // MARK: - 2. A photo that belongs to a meeting and to Ambient

    func testWhereAPhotoBelongsWhenAMeetingAmbientOrBothAreOn() throws {
        let taken = t0.addingTimeInterval(-20)
        let meeting = PhoneSyncMediaEnvironment.Session(id: "mtg-live", startedAt: t0.addingTimeInterval(-300))
        let episode = PhoneSyncMediaEnvironment.Session(id: "amb-live", startedAt: t0.addingTimeInterval(-900))
        func resolve(_ env: PhoneSyncMediaEnvironment, meetingId: String? = nil, kind: PhoneSyncMediaKind = .whiteboard) throws -> PhoneSyncMediaTarget {
            PhoneSyncMediaTarget.resolve(try upload(at: taken, kind: kind, meetingId: meetingId), environment: env)
        }

        // Only a meeting.
        var env = environment()
        env.activeMeeting = meeting
        XCTAssertEqual(try resolve(env), PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-live"))
        XCTAssertNil(try resolve(env).ambientSession)

        // Only Ambient: its open episode, or none to name yet.
        env = environment()
        env.liveAmbient = episode
        env.ambientListening = true
        XCTAssertEqual(try resolve(env), PhoneSyncMediaTarget(attachment: .ambient, sessionId: "amb-live"))
        env.liveAmbient = nil
        env.liveAmbientDraftStartedAt = t0.addingTimeInterval(-60)
        XCTAssertEqual(try resolve(env), PhoneSyncMediaTarget(attachment: .ambient))

        // Both: the meeting keeps it, and it is Ambient's as well, with the open episode named.
        env = environment()
        env.activeMeeting = meeting
        env.liveAmbient = episode
        let both = PhoneSyncMediaTarget(
            attachment: .meeting, sessionId: "mtg-live", alsoAmbient: true, ambientSessionId: "amb-live")
        XCTAssertEqual(try resolve(env), both)
        XCTAssertEqual(try resolve(env).ambientSession, "amb-live")
        XCTAssertEqual(try resolve(env, meetingId: "mtg-live"), both, "named by the iPhone or found by the time")
        XCTAssertEqual(try resolve(env, meetingId: "MTG-LIVE"), both)

        // Both, the episode still on its first slice: Ambient's, with no moment to name yet.
        env.liveAmbient = nil
        env.liveAmbientDraftStartedAt = t0.addingTimeInterval(-60)
        XCTAssertEqual(
            try resolve(env), PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-live", alsoAmbient: true))

        // Both, Ambient standing aside while the meeting is recorded: on, with no moment open.
        env.liveAmbientDraftStartedAt = nil
        env.ambientListening = true
        XCTAssertEqual(
            try resolve(env), PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-live", alsoAmbient: true))
        env.ambientListening = false
        XCTAssertEqual(try resolve(env), PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-live"))

        // The vault locked: the meeting still has it, and nothing says it is Ambient's.
        env.liveAmbient = episode
        env.ambientListening = true
        env.ambientVaultLocked = true
        XCTAssertEqual(try resolve(env), PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-live"))
        XCTAssertFalse(env.vaultWithholds(try upload(at: taken), at: try resolve(env)), "a whiteboard is the meeting's")
        XCTAssertTrue(
            env.vaultWithholds(try upload(at: taken, kind: .ambientPhoto), at: try resolve(env, kind: .ambientPhoto)),
            "an Ambient photo is the vault's wherever it is kept")

        // A picture chosen for a day is neither's.
        env.ambientVaultLocked = false
        XCTAssertEqual(try resolve(env, kind: .dayCover), PhoneSyncMediaTarget(attachment: .dayCover))

        // A saved meeting and the saved Ambient moment that overheard it.
        try writeSession(id: "mtg-done", start: t0.addingTimeInterval(-600), duration: 620, isAmbient: false)
        let ambientDir = try writeSession(id: "amb-done", start: t0.addingTimeInterval(-700), duration: 720, isAmbient: true)
        env = environment()
        XCTAssertEqual(
            try resolve(env),
            PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-done", alsoAmbient: true, ambientSessionId: "amb-done"))
        // A sealed moment has no claim to it.
        try seal(ambientDir)
        XCTAssertEqual(try resolve(env), PhoneSyncMediaTarget(attachment: .meeting, sessionId: "mtg-done"))
    }

    func testLiveReadSaysAmbientIsOnOnlyWhileTheVaultIsOpen() {
        let meeting = PhoneSyncLiveMeetingSnapshot()
        meeting.update(isRecording: true, sessionID: "mtg-live", startedAt: t0)
        let vault = PhoneSyncLiveFlag(false)
        func read(listening: Bool, locked: Bool = false) -> PhoneSyncMediaEnvironment.Live {
            PhoneSyncMediaEnvironment.Live.read(meeting: meeting, vaultSwitch: vault, episode: {
                .init(vaultLocked: locked, session: nil, draftStartedAt: nil, listening: listening)
            })
        }
        XCTAssertTrue(read(listening: true).ambientListening)
        XCTAssertEqual(read(listening: true).activeMeeting?.id, "mtg-live")
        XCTAssertFalse(read(listening: false).ambientListening)
        XCTAssertFalse(read(listening: true, locked: true).ambientListening)
        vault.set(true)
        XCTAssertFalse(read(listening: true).ambientListening, "the switch says the vault is on")

        // What the store reads again before it writes carries it too.
        var env = environment()
        env.live = { .init(ambientVaultLocked: false, ambientListening: true) }
        XCTAssertTrue(env.current().ambientListening)
        XCTAssertFalse(PhoneSyncMediaEnvironment().ambientListening, "off until the app says otherwise")
    }

    func testPhotoSentWhileBothAreOnIsKeptOnceAndSaysItIsBoths() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-live", startedAt: t0.addingTimeInterval(-300))
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-900))

        let id = UUID().uuidString
        let reply = try await post(rig, token: token, try body(id: id, ["caption": "Roadmap", "ocrText": "Q3 goals"]))
        XCTAssertTrue(reply.saved)
        XCTAssertEqual(reply.attachedTo, "meeting")
        XCTAssertEqual(reply.sessionId, "mtg-live")
        XCTAssertEqual(reply.alsoAttachedToAmbient, true)
        XCTAssertEqual(reply.ambientSessionId, "amb-live")

        let record = try XCTUnwrap(sidecar(id))
        XCTAssertEqual(record.attachedTo, "meeting")
        XCTAssertEqual(record.sessionId, "mtg-live")
        XCTAssertEqual(record.alsoAttachedToAmbient, true)
        XCTAssertEqual(record.ambientSessionId, "amb-live")
        XCTAssertTrue(record.isAlsoAmbient)
        XCTAssertEqual(record.ambientSession, "amb-live")
        XCTAssertEqual(record.meetingSession, "mtg-live")
        XCTAssertEqual(rig.box.changes.map(\.ambientSessionId), ["amb-live"])
        // One file, shown in both.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dayDirectory.path).sorted(), ["\(id).jpg", "\(id).json"])
        XCTAssertEqual(meetingPhotos("mtg-live").map(\.id), [id])
        let inAmbient = ambientPhotos()
        XCTAssertEqual(inAmbient.map(\.id), [id])
        XCTAssertEqual(inAmbient.first?.sessionId, "amb-live", "the Ambient moment, never the meeting")
        XCTAssertEqual(inAmbient.first?.meetingId, "mtg-live")

        // Sent again, it is the same photo, and still both's.
        let again = try await post(rig, token: token, try body(id: id))
        XCTAssertEqual(again.alsoAttachedToAmbient, true)
        XCTAssertEqual(again.ambientSessionId, "amb-live")

        // A photo that belongs to one of them says nothing new: its sidecar is as it always was.
        rig.box.media.liveAmbient = nil
        let meetingOnly = UUID().uuidString
        let plain = try await post(rig, token: token, try body(id: meetingOnly))
        XCTAssertNil(plain.alsoAttachedToAmbient)
        XCTAssertNil(plain.ambientSessionId)
        XCTAssertFalse(try sidecarKeys(meetingOnly).contains("alsoAttachedToAmbient"))
        XCTAssertFalse(try sidecarKeys(meetingOnly).contains("ambientSessionId"))
        XCTAssertTrue(try sidecarKeys(id).isSuperset(of: ["alsoAttachedToAmbient", "ambientSessionId"]))
        let replyKeys = Set(try XCTUnwrap(try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(plain)) as? [String: Any]).keys)
        XCTAssertFalse(replyKeys.contains("alsoAttachedToAmbient"))

        // Only Ambient: kept with Ambient, as before.
        rig.box.media.activeMeeting = nil
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-900))
        let ambientOnly = UUID().uuidString
        let ambient = try await post(rig, token: token, try body(id: ambientOnly, ["kind": "ambientPhoto"]))
        XCTAssertEqual(ambient.attachedTo, "ambient")
        XCTAssertEqual(ambient.sessionId, "amb-live")
        XCTAssertNil(ambient.alsoAttachedToAmbient)
        XCTAssertEqual(sidecar(ambientOnly)?.ambientSession, "amb-live")
        XCTAssertNil(sidecar(ambientOnly)?.meetingSession)
    }

    func testSidecarsWrittenBeforePhotosCouldBelongToBothStillRead() throws {
        // Exactly what an older build wrote: no `alsoAttachedToAmbient`, no `ambientSessionId`.
        let id = UUID().uuidString
        let old: [String: Any] = [
            "version": 1, "id": id, "capturedAt": iso(t0), "receivedAt": iso(t0), "kind": "whiteboard",
            "dateKey": today, "attachedTo": "meeting", "sessionId": "mtg-1", "useAsDayCover": false,
            "mimeType": "image/jpeg", "fileName": "\(id).jpg", "bytes": 10, "deviceId": "IPHONE-1",
        ]
        try FileManager.default.createDirectory(at: dayDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: old).write(to: dayDirectory.appendingPathComponent("\(id).json"))
        try jpeg().write(to: dayDirectory.appendingPathComponent("\(id).jpg"))

        let record = try XCTUnwrap(sidecar(id))
        XCTAssertNil(record.alsoAttachedToAmbient)
        XCTAssertNil(record.ambientSessionId)
        XCTAssertFalse(record.isAlsoAmbient)
        XCTAssertNil(record.ambientSession)
        XCTAssertEqual(record.meetingSession, "mtg-1")
        XCTAssertEqual(meetingPhotos("mtg-1").map(\.id), [id])
        XCTAssertEqual(ambientPhotos(), [], "a meeting's alone is not Ambient's")

        // And an old reply decodes with the new fields simply absent.
        let reply = try JSONDecoder().decode(
            PhoneSyncMediaResponse.self,
            from: Data(#"{"id":"x","saved":true,"attachedTo":"meeting","dayCoverUpdated":false}"#.utf8))
        XCTAssertNil(reply.alsoAttachedToAmbient)

        // A flag with no meeting behind it means nothing: only a meeting's picture can be both's.
        let odd = try writePhoto(
            takenAt: t0, kind: .whiteboard, attachedTo: .dayCover, alsoAmbient: true, ambientSessionId: "amb-1")
        XCTAssertEqual(sidecar(odd)?.isAlsoAmbient, false)
        XCTAssertNil(sidecar(odd)?.ambientSession)
    }

    func testFirstSliceGivesAMeetingsPictureItsAmbientMomentAndLeavesItsMeeting() throws {
        let start = t0.addingTimeInterval(-120)
        let waiting = try writePhoto(takenAt: start.addingTimeInterval(30), sessionId: "mtg-live", alsoAmbient: true)
        let named = try writePhoto(
            takenAt: start.addingTimeInterval(40), sessionId: "mtg-live", alsoAmbient: true, ambientSessionId: "amb-old")
        let meetingOnly = try writePhoto(takenAt: start.addingTimeInterval(50), sessionId: "mtg-live")
        let ambientOnly = try writePhoto(takenAt: start.addingTimeInterval(60), kind: .ambientPhoto, attachedTo: .ambient)
        let outside = try writePhoto(takenAt: start.addingTimeInterval(-600), sessionId: "mtg-live", alsoAmbient: true)

        let assigned = PhoneSyncMediaFiles.assignSessionId(
            "amb-new", toUnattachedAmbientIn: start.addingTimeInterval(-60)...t0, root: media, homeCovers: covers)
        XCTAssertEqual(assigned, 2)

        let joined = try XCTUnwrap(sidecar(waiting))
        XCTAssertEqual(joined.sessionId, "mtg-live", "the meeting keeps it")
        XCTAssertEqual(joined.attachedTo, "meeting")
        XCTAssertEqual(joined.ambientSessionId, "amb-new")
        XCTAssertEqual(joined.alsoAttachedToAmbient, true)
        XCTAssertEqual(sidecar(ambientOnly)?.sessionId, "amb-new")
        XCTAssertEqual(sidecar(named)?.ambientSessionId, "amb-old", "one that names its moment keeps it")
        XCTAssertNil(sidecar(meetingOnly)?.ambientSessionId, "a meeting's alone is never made Ambient's")
        XCTAssertNil(sidecar(meetingOnly)?.alsoAttachedToAmbient)
        XCTAssertNil(sidecar(outside)?.ambientSessionId, "not taken in the episode")

        XCTAssertEqual(meetingPhotos("mtg-live").count, 4)
        XCTAssertEqual(
            Set(ambientPhotos().filter { $0.sessionId == "amb-new" }.map(\.id)), [waiting, ambientOnly])
        // Asked again, nothing is left to name.
        XCTAssertEqual(
            PhoneSyncMediaFiles.assignSessionId(
                "amb-newer", toUnattachedAmbientIn: start.addingTimeInterval(-60)...t0, root: media, homeCovers: covers), 0)
    }

    func testMeetingsPictureWrittenAsTheEpisodeIsNamedIsNotLeftWithoutIt() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let meeting = PhoneSyncMediaEnvironment.Session(id: "mtg-live", startedAt: t0.addingTimeInterval(-300))
        let draft = t0.addingTimeInterval(-40)
        // The episode has no identifier while the photo is being filed, and has one by the time
        // its sidecar is down: the backfill ran in between and could not have found it.
        rig.box.media.live = { [box = rig.box] in
            box.nextAsk() <= 2
                ? .init(ambientVaultLocked: false, activeMeeting: meeting, liveAmbientDraftStartedAt: draft)
                : .init(ambientVaultLocked: false, activeMeeting: meeting, liveAmbient: .init(id: "amb-new", startedAt: draft))
        }
        let id = UUID().uuidString
        let reply = try await post(rig, token: token, try body(id: id))
        XCTAssertEqual(reply.sessionId, "mtg-live")
        XCTAssertEqual(reply.ambientSessionId, "amb-new")
        XCTAssertEqual(sidecar(id)?.sessionId, "mtg-live")
        XCTAssertEqual(sidecar(id)?.ambientSessionId, "amb-new")
        XCTAssertEqual(rig.box.changes.first?.ambientSessionId, "amb-new")
    }

    func testAmbientVaultHidesFromAmbientWhatAMeetingStillShows() throws {
        try writeSession(id: "mtg-1", start: t0.addingTimeInterval(-900), isAmbient: false)
        let sealedDir = try writeSession(id: "amb-sealed", start: t0.addingTimeInterval(-900), isAmbient: true)
        let open = try writePhoto(
            takenAt: t0.addingTimeInterval(-300), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-open",
            caption: "Open")
        let unnamed = try writePhoto(takenAt: t0.addingTimeInterval(-200), sessionId: "mtg-1", alsoAmbient: true)
        let sealed = try writePhoto(
            takenAt: t0.addingTimeInterval(-100), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-sealed")
        let unsafe = try writePhoto(
            takenAt: t0.addingTimeInterval(-50), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "../escape")
        try seal(sealedDir)

        // The vault off: Ambient shows them, but nothing of a sealed moment or of one it cannot look up.
        XCTAssertEqual(Set(ambientPhotos().map(\.id)), [open, unnamed])
        XCTAssertEqual(Set(ambientPhotos(unlocked: "amb-sealed").map(\.id)), [open, unnamed, sealed])

        // The vault locked: Ambient shows none of them. The meeting shows all four.
        XCTAssertEqual(ambientPhotos(locked: true), [])
        XCTAssertEqual(ambientPhotos(locked: true, unlocked: "amb-sealed").map(\.id), [sealed], "only the moment unlocked")
        XCTAssertEqual(ambientPhotos(locked: true, unlocked: "mtg-1"), [], "a meeting's name unlocks nothing of Ambient")
        XCTAssertEqual(meetingPhotos("mtg-1", locked: true).map(\.id), [open, unnamed, sealed, unsafe])

        // A locked moment shows none of its pictures in the timeline either.
        let doc = MeetingTranscriptDocument(
            id: "amb-sealed", title: "Ambient", createdAt: iso(t0.addingTimeInterval(-900)),
            endedAt: iso(t0.addingTimeInterval(-300)), status: .completed, captureMode: .singleMic,
            metrics: MeetingQualityMetadata(durationSeconds: 600), isAmbient: true)
        var record = MeetingStore.summaryRecord(for: doc, directoryPath: sealedDir.path)
        record.isEncrypted = true
        let moment = AmbientTimelineMoment(
            record: record, start: t0.addingTimeInterval(-900), end: t0.addingTimeInterval(-300), openLoops: [])
        let all = ambientPhotos(unlocked: "amb-sealed")
        XCTAssertFalse(
            AmbientTimelineStore.visiblePhotos(all, moments: [moment], unlockedSessionId: nil).contains { $0.id == sealed })
        XCTAssertTrue(
            AmbientTimelineStore.visiblePhotos(all, moments: [moment], unlockedSessionId: "amb-sealed").contains { $0.id == sealed })

        // A catch-up tells of a meeting's whiteboard whatever the vault says: it is the meeting's.
        let turns = PhoneSyncMediaRecap.turns(
            root: media, windowSeconds: 3600, now: t0, ambientLocked: true, meetingsRoot: meetings, calendar: calendar)
        XCTAssertEqual(turns.map(\.text), ["Open"])
        XCTAssertEqual(turns.first?.isAmbient, false)
    }

    func testAmbientForgetLetsGoOfAPictureItsMeetingStillHas() throws {
        let start = t0.addingTimeInterval(-600)
        try writeSession(id: "amb-1", start: start, duration: 540, isAmbient: true)
        try writeSession(id: "mtg-1", start: start, duration: 540, isAmbient: false)

        let named = try writePhoto(
            takenAt: start.addingTimeInterval(60), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-1",
            caption: "Roadmap", ocr: "Q3 goals")
        let unnamed = try writePhoto(takenAt: start.addingTimeInterval(120), sessionId: "mtg-1", alsoAmbient: true)
        let otherMoment = try writePhoto(
            takenAt: start.addingTimeInterval(-4000), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-other")
        // Its meeting is gone: nothing needs it.
        let orphan = try writePhoto(
            takenAt: start.addingTimeInterval(180), sessionId: "mtg-gone", alsoAmbient: true, ambientSessionId: "amb-1")
        // An Ambient photo is Ambient's by what it is.
        let ambientKind = try writePhoto(
            takenAt: start.addingTimeInterval(200), kind: .ambientPhoto, sessionId: "mtg-1", alsoAmbient: true,
            ambientSessionId: "amb-1")
        let ambientOnly = try writePhoto(
            takenAt: start.addingTimeInterval(240), kind: .ambientPhoto, attachedTo: .ambient, sessionId: "amb-1")
        let meetingOnly = try writePhoto(takenAt: start.addingTimeInterval(300), sessionId: "mtg-1")
        XCTAssertEqual(Set(ambientPhotos().filter { $0.sessionId == "amb-1" }.map(\.id)), [named, orphan, ambientKind, ambientOnly])

        let result = AmbientTimelineStore.forgetMoment(
            id: "amb-1", span: start...start.addingTimeInterval(540), root: meetings,
            loopsURL: tmp.appendingPathComponent("loops.json"), cuesURL: tmp.appendingPathComponent("cues.json"),
            mediaRoot: media, homeCovers: covers)
        XCTAssertEqual(result.media.removedCount, 3)
        XCTAssertEqual(result.media.detachedCount, 2)
        XCTAssertTrue(result.media.changedMedia)
        XCTAssertFalse(result.media.withdrewDayCover)

        for id in [orphan, ambientKind, ambientOnly] { XCTAssertFalse(exists(id), "gone, sidecar and all") }
        // The meeting still has its pictures: the file is untouched, and nothing says Ambient.
        for id in [named, unnamed] {
            let record = try XCTUnwrap(sidecar(id))
            XCTAssertEqual(record.attachedTo, "meeting")
            XCTAssertEqual(record.sessionId, "mtg-1")
            XCTAssertNil(record.alsoAttachedToAmbient)
            XCTAssertNil(record.ambientSessionId)
            XCTAssertFalse(try sidecarKeys(id).contains("ambientSessionId"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: dayDirectory.appendingPathComponent("\(id).jpg").path))
        }
        XCTAssertEqual(sidecar(named)?.caption, "Roadmap")
        XCTAssertEqual(sidecar(otherMoment)?.ambientSessionId, "amb-other", "another moment's is not forgotten")
        XCTAssertNotNil(sidecar(meetingOnly))

        // Ambient no longer shows what it forgot. The meeting does.
        XCTAssertEqual(ambientPhotos().map(\.id), [otherMoment])
        XCTAssertEqual(Set(meetingPhotos("mtg-1").map(\.id)), [named, unnamed, otherMoment, meetingOnly])
    }

    func testForgetByTimeDetachesAMeetingsPictureAndForgetsTheRest() throws {
        try writeSession(id: "mtg-1", start: t0.addingTimeInterval(-3000), duration: 3000, isAmbient: false)
        let cutoff = t0.addingTimeInterval(-900)
        let recent = try writePhoto(takenAt: t0.addingTimeInterval(-300), sessionId: "mtg-1", alsoAmbient: true)
        let older = try writePhoto(takenAt: t0.addingTimeInterval(-2000), sessionId: "mtg-1", alsoAmbient: true)
        let live = try writePhoto(takenAt: t0.addingTimeInterval(-200), sessionId: "mtg-recording", alsoAmbient: true)
        let gone = try writePhoto(takenAt: t0.addingTimeInterval(-100), sessionId: "mtg-gone", alsoAmbient: true)

        // The meeting being recorded has its folder already, and counts while it has none too.
        var env = environment()
        env.activeMeeting = .init(id: "mtg-recording", startedAt: t0.addingTimeInterval(-600))
        let pruned = PhoneSyncMediaFiles.prune(since: cutoff, environment: env)
        XCTAssertEqual(pruned, .init(removedCount: 1, detachedCount: 2, withdrewDayCover: false))
        XCTAssertFalse(exists(gone))
        XCTAssertEqual(sidecar(recent)?.isAlsoAmbient, false)
        XCTAssertEqual(sidecar(live)?.isAlsoAmbient, false)
        XCTAssertEqual(sidecar(older)?.isAlsoAmbient, true, "taken before the time being forgotten")
        XCTAssertEqual(ambientPhotos().map(\.id), [older])

        // Pruned results add up.
        XCTAssertEqual(
            pruned.merging(.init(removedCount: 2, detachedCount: 0, withdrewDayCover: true)),
            .init(removedCount: 3, detachedCount: 2, withdrewDayCover: true))
        XCTAssertFalse(PhoneSyncMediaFiles.Pruned().changedMedia)
        XCTAssertTrue(PhoneSyncMediaFiles.Pruned(detachedCount: 1).changedMedia)
    }

    func testRecentContextTellsAnAgentOfAMeetingsPictureThatIsAmbientsToo() throws {
        let now = Date()
        let start = now.addingTimeInterval(-120)
        let id = try writePhoto(
            takenAt: start.addingTimeInterval(30), sessionId: "mtg-live", alsoAmbient: true, ambientSessionId: "amb",
            caption: "Roadmap on the wall")
        try writePhoto(takenAt: start.addingTimeInterval(40), sessionId: "mtg-live", caption: "Only the meeting’s")
        let doc = MeetingTranscriptDocument(
            id: "amb", title: "Ambient", createdAt: ISO8601DateFormatter().string(from: start),
            captureMode: .singleMic, speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja")],
            segments: [MeetingSegment(
                id: "s1", speakerId: "S0", speakerLabel: "S0", start: 5, end: 9, text: "look at the board", channel: .mic)])
        // What the controller hands the bridge: the open episode's photos, read from the folder.
        let photos = AmbientTimelineStore.loadSyncedPhotos(
            root: media, meetingsRoot: meetings, ambientVaultLocked: false, calendar: .current
        ).filter { $0.sessionId == "amb" }
        XCTAssertEqual(photos.map(\.id), [id])

        let url = tmp.appendingPathComponent("recent.md")
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photos, now: now, to: url)
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(written.contains("Roadmap on the wall"))
        XCTAssertFalse(written.contains("Only the meeting"))
    }

    // MARK: - 3. `DELETE /v1/media/<id>`

    func testDeleteNeedsAPairedIPhone() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let id = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: id, ["caption": "Secret plan"]))

        let anonymous = try await delete(rig, token: nil, id)
        XCTAssertEqual(anonymous.status, 401)
        XCTAssertEqual(anonymous.headers["WWW-Authenticate"], "Bearer")
        let stranger = try await delete(rig, token: String(repeating: "a", count: 64), id)
        XCTAssertEqual(stranger.status, 401)
        let malformedToken = try await delete(rig, token: "not-a-token", id)
        XCTAssertEqual(malformedToken.status, 401)
        // Not even whether the identifier is one is said to a stranger.
        let strangerBadID = try await delete(rig, token: nil, "..%2F..%2Fetc")
        XCTAssertEqual(strangerBadID.status, 401)
        let strangerOtherMethod = await rig.engine.respond(
            to: try request("GET", "/v1/media/\(id)"), connection: connection)
        XCTAssertEqual(strangerOtherMethod.status, 401)

        // A web page is refused even with a good token.
        var browser = try request("DELETE", "/v1/media/\(id)", token: token)
        browser.headers["origin"] = "https://example.com"
        let refused = await rig.engine.respond(to: browser, connection: connection)
        XCTAssertEqual(refused.status, 403)
        XCTAssertNotNil(sidecar(id), "nothing was removed for any of them")

        // The socket says the same from the headers alone, before it reads on.
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice("/v1/media/\(id)"))
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice("/v1/media/anything/at/all"))
        XCTAssertEqual(rig.engine.refusalBeforeBody(for: try request("DELETE", "/v1/media/\(id)"))?.status, 401)
        XCTAssertNil(rig.engine.refusalBeforeBody(for: try request("DELETE", "/v1/media/\(id)", token: token)))
        XCTAssertEqual(rig.engine.refusalBeforeBody(for: browser)?.status, 403)

        // An iPhone that was unpaired takes nothing back.
        XCTAssertTrue(rig.engine.devices.unpair(deviceId: "IPHONE-1"))
        let unpaired = try await delete(rig, token: token, id)
        XCTAssertEqual(unpaired.status, 401)
        XCTAssertNotNil(sidecar(id))
        XCTAssertEqual(rig.box.changes.count, 1, "only the photo being kept was ever told of")
    }

    func testDeleteRefusesAnythingThatIsNotExactlyAnIdentifier() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let id = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: id))

        let bad = [
            "", "abc", "..", "../\(id)", "\(id)/..", "\(id)/extra", "\(id).json", "\(id)%00", "\(id)\u{0}",
            "%2E%2E%2F\(id)", "..%2F..%2FMeetings", "\(today)/\(id)", String(id.dropLast()), id + "0",
            id.replacingOccurrences(of: "-", with: ""), id.replacingOccurrences(of: "-", with: "/"),
            " \(id)", "\(id) ", "{\(id)}",
        ]
        for name in bad {
            let response = await rig.engine.respond(
                to: try request("DELETE", "/v1/media/\(name)", token: token), connection: connection)
            XCTAssertEqual(response.status, 400, "refused: \(name.debugDescription)")
        }
        XCTAssertNotNil(sidecar(id), "nothing was removed")
        XCTAssertNil(PhoneSyncMedia.itemID(inPath: "/v1/media"))
        XCTAssertNil(PhoneSyncMedia.itemID(inPath: "/v1/mediax/\(id)"))
        XCTAssertNil(PhoneSyncMedia.itemID(inPath: "/v1/media/\(id)/"))
        XCTAssertEqual(PhoneSyncMedia.itemID(inPath: "/v1/media/\(id.lowercased())"), id)
        XCTAssertFalse(PhoneSyncMedia.isItemPath("/v1/media"))

        // Any other method on a photo's path is not one this endpoint has.
        for method in ["GET", "POST", "PUT"] {
            let response = await rig.engine.respond(
                to: try request(method, "/v1/media/\(id)", token: token, json: try body()), connection: connection)
            XCTAssertEqual(response.status, 405, method)
            XCTAssertEqual(response.headers["Allow"], "DELETE")
        }
        // And `DELETE` on the collection is not a way to remove everything.
        let everything = await rig.engine.respond(to: try request("DELETE", "/v1/media", token: token), connection: connection)
        XCTAssertEqual(everything.status, 405)
        XCTAssertEqual(everything.headers["Allow"], "POST")
        XCTAssertNotNil(sidecar(id))

        // The request line an iPhone sends is read whole by the socket, with no body announced.
        var accumulator = PhoneSyncHTTPAccumulator()
        let parsed = accumulator.append(Data("DELETE /v1/media/\(id) HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8))
        guard case .request(let wire) = parsed else { return XCTFail("not read as a request: \(parsed)") }
        XCTAssertEqual(wire.method, "DELETE")
        XCTAssertEqual(wire.path, "/v1/media/\(id)")
        XCTAssertEqual(wire.body.count, 0)
        let overTheWire = await rig.engine.respond(to: wire, connection: connection)
        XCTAssertEqual(overTheWire.status, 200)
        XCTAssertNil(sidecar(id))
    }

    func testDeleteRemovesThePhotoItsSidecarAndItsDayCoverAndTellsTheApp() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-600))
        let id = UUID().uuidString
        let kept = try await post(rig, token: token, try body(id: id, [
            "kind": "ambientPhoto", "useAsDayCover": true, "caption": "Secret plan", "ocrText": "Launch on Friday",
        ]))
        XCTAssertTrue(kept.dayCoverUpdated)
        let coverFile = try XCTUnwrap(sidecar(id)?.dayCoverFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: covers.appendingPathComponent(coverFile).path))
        let other = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: other, ["kind": "ambientPhoto"]))
        let toldBefore = rig.box.changes.count
        let coversBefore = rig.box.coverChanges.count

        // Lowercase, as some clients write a UUID: it is the same photo.
        let response = try await delete(rig, token: token, id.lowercased())
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(String(decoding: response.body, as: UTF8.self), #"{"deleted":true,"ok":true}"#)
        XCTAssertEqual(try JSONDecoder().decode(PhoneSyncMediaDeleteResponse.self, from: response.body), .init())
        // Nothing of the photo is in the answer.
        let said = String(decoding: response.body, as: UTF8.self)
        for secret in ["Secret", "Launch", id, ".jpg", coverFile] { XCTAssertFalse(said.contains(secret)) }

        XCTAssertFalse(exists(id), "sidecar and picture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: covers.appendingPathComponent(coverFile).path))
        XCTAssertNil(
            PhoneSyncMediaDayCover.manifest(dayKey: today, directory: covers)?.versions.first { $0.fileName == coverFile })
        XCTAssertNotNil(sidecar(other), "the next photo is untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dayDirectory.path), "its day still holds a photo")

        // The app is told: Home's cover, and everything that shows photos or writes `recent.md`.
        XCTAssertEqual(rig.box.coverChanges.count, coversBefore + 1)
        XCTAssertEqual(rig.box.coverChanges.last, today)
        XCTAssertEqual(rig.box.changes.count, toldBefore + 1)
        let told = try XCTUnwrap(rig.box.changes.last)
        XCTAssertEqual(told.id, id)
        XCTAssertTrue(PhoneSyncMediaFiles.isAmbientCapture(told), "so `recent.md` is written again")
        XCTAssertEqual(told.ambientSession, "amb-live")
        XCTAssertEqual(ambientPhotos().map(\.id), [other])

        // Asked again, or for something never kept: not found, and nobody is told.
        let again = try await delete(rig, token: token, id)
        XCTAssertEqual(again.status, 404)
        let unknown = try await delete(rig, token: token, UUID().uuidString)
        XCTAssertEqual(unknown.status, 404)
        XCTAssertFalse(String(decoding: unknown.body, as: UTF8.self).contains("deleted"))
        XCTAssertEqual(rig.box.changes.count, toldBefore + 1)

        // The last photo of a day takes its empty folder with it.
        let last = try await delete(rig, token: token, other)
        XCTAssertEqual(last.status, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dayDirectory.path))
        XCTAssertEqual(rig.box.coverChanges.count, coversBefore + 1, "it was no day's cover")
    }

    func testDeleteFindsAPhotoByTheVersionSentOrByThePhotosOwnIdentifier() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-live", startedAt: t0.addingTimeInterval(-600))

        // By the moment's own identifier, which is what the iPhone asks with second.
        let moment = UUID().uuidString
        let version = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: version, ["momentId": moment]))
        let byMoment = try await delete(rig, token: token, moment)
        XCTAssertEqual(byMoment.status, 200)
        XCTAssertFalse(exists(version))

        // By the version sent: every other version of the same photo goes with it.
        let photo = UUID().uuidString
        let sent = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: sent, ["momentId": photo]))
        // A version left behind by a save that was cut short before it replaced the old one.
        let stale = try writePhoto(
            takenAt: t0.addingTimeInterval(-30), sessionId: "mtg-live", momentId: photo,
            receivedAt: t0.addingTimeInterval(-30))
        // Sent before `momentId` existed: under the photo's own identifier.
        let original = try writePhoto(id: photo, takenAt: t0.addingTimeInterval(-40), sessionId: "mtg-live")
        let unrelated = try writePhoto(takenAt: t0.addingTimeInterval(-50), sessionId: "mtg-live", momentId: UUID().uuidString)
        let told = rig.box.changes.count
        let byVersion = try await delete(rig, token: token, sent)
        XCTAssertEqual(byVersion.status, 200)
        for id in [sent, stale, original] { XCTAssertFalse(exists(id), "every version of the undone photo") }
        XCTAssertNotNil(sidecar(unrelated))
        XCTAssertEqual(rig.box.changes.count, told + 3)
        XCTAssertEqual(meetingPhotos("mtg-live").map(\.id), [unrelated])

        // Another iPhone's photo is not this one's to take back, by either name.
        let theirsMoment = UUID().uuidString
        let theirs = try writePhoto(
            takenAt: t0.addingTimeInterval(-10), sessionId: "mtg-live", momentId: theirsMoment, deviceId: "IPHONE-2")
        let unsigned = try writePhoto(takenAt: t0.addingTimeInterval(-9), sessionId: "mtg-live", deviceId: nil)
        for name in [theirs, theirsMoment, unsigned] {
            let response = try await delete(rig, token: token, name)
            XCTAssertEqual(response.status, 404)
        }
        XCTAssertNotNil(sidecar(theirs))
        XCTAssertNotNil(sidecar(unsigned))
        // The iPhone that sent it can.
        let second = try await pair(rig, deviceId: "IPHONE-2")
        let own = try await delete(rig, token: second, theirsMoment)
        XCTAssertEqual(own.status, 200)
        XCTAssertFalse(exists(theirs))
    }

    func testDeleteOfAPhotoThatIsBothsTakesItFromTheMeetingAndFromAmbient() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-live", startedAt: t0.addingTimeInterval(-300))
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-900))
        let id = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: id))
        XCTAssertEqual(meetingPhotos("mtg-live").map(\.id), [id])
        XCTAssertEqual(ambientPhotos().map(\.id), [id])

        let response = try await delete(rig, token: token, id)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(meetingPhotos("mtg-live"), [])
        XCTAssertEqual(ambientPhotos(), [])
        let told = try XCTUnwrap(rig.box.changes.last)
        XCTAssertEqual(told.meetingSession, "mtg-live")
        XCTAssertEqual(told.ambientSession, "amb-live")
    }

    func testDeleteFollowsNoLinkAndReachesNothingOutsideItsFolder() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let elsewhere = tmp.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

        // A sidecar that is a link to a real one somewhere else is not this endpoint's.
        let linkedSidecar = UUID().uuidString
        try writePhoto(id: linkedSidecar, takenAt: t0.addingTimeInterval(-60), sessionId: "mtg-1")
        let realSidecar = elsewhere.appendingPathComponent("\(linkedSidecar).json")
        try FileManager.default.moveItem(at: dayDirectory.appendingPathComponent("\(linkedSidecar).json"), to: realSidecar)
        try FileManager.default.createSymbolicLink(
            at: dayDirectory.appendingPathComponent("\(linkedSidecar).json"), withDestinationURL: realSidecar)
        let viaLink = try await delete(rig, token: token, linkedSidecar)
        XCTAssertEqual(viaLink.status, 404)
        XCTAssertTrue(FileManager.default.fileExists(atPath: realSidecar.path), "what the link points at is untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dayDirectory.appendingPathComponent("\(linkedSidecar).jpg").path))

        // A picture that is a link: the link goes with its sidecar, and what it points at stays.
        let linkedPicture = UUID().uuidString
        try writePhoto(id: linkedPicture, takenAt: t0.addingTimeInterval(-50), sessionId: "mtg-1")
        let precious = elsewhere.appendingPathComponent("precious.jpg")
        try jpeg().write(to: precious)
        try FileManager.default.removeItem(at: dayDirectory.appendingPathComponent("\(linkedPicture).jpg"))
        try FileManager.default.createSymbolicLink(
            at: dayDirectory.appendingPathComponent("\(linkedPicture).jpg"), withDestinationURL: precious)
        let pictureLink = try await delete(rig, token: token, linkedPicture)
        XCTAssertEqual(pictureLink.status, 200)
        XCTAssertFalse(exists(linkedPicture))
        XCTAssertTrue(FileManager.default.fileExists(atPath: precious.path), "never deleted through a link")

        // A sidecar that names a picture somewhere else is not one the endpoint wrote.
        let reaching = UUID().uuidString
        try writePhoto(id: reaching, takenAt: t0.addingTimeInterval(-40), sessionId: "mtg-1")
        var forged = try XCTUnwrap(sidecar(reaching))
        forged.fileName = "../../elsewhere/precious.jpg"
        try XCTUnwrap(PhoneSyncMediaFiles.encoded(forged)).write(to: dayDirectory.appendingPathComponent("\(reaching).json"))
        let forgedReply = try await delete(rig, token: token, reaching)
        XCTAssertEqual(forgedReply.status, 404)
        XCTAssertTrue(FileManager.default.fileExists(atPath: precious.path))

        // A sidecar that names a day cover outside the covers folder: the photo goes, that file stays.
        let coverReach = UUID().uuidString
        try writePhoto(id: coverReach, takenAt: t0.addingTimeInterval(-30), sessionId: "mtg-1")
        var reachingCover = try XCTUnwrap(sidecar(coverReach))
        reachingCover.dayCoverFileName = "../../elsewhere/precious.jpg"
        try XCTUnwrap(PhoneSyncMediaFiles.encoded(reachingCover))
            .write(to: dayDirectory.appendingPathComponent("\(coverReach).json"))
        let coverReply = try await delete(rig, token: token, coverReach)
        XCTAssertEqual(coverReply.status, 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: precious.path))

        // A day's folder that is a link to another folder is not looked in at all.
        let foreign = UUID().uuidString
        let foreignDay = elsewhere.appendingPathComponent("2027-01-10", isDirectory: true)
        try FileManager.default.createDirectory(at: foreignDay, withIntermediateDirectories: true)
        let record = PhoneSyncMediaRecord(
            id: foreign, momentId: nil, capturedAt: iso(t0), receivedAt: iso(t0), kind: "whiteboard",
            dateKey: "2027-01-10", caption: nil, ocrText: nil, attachedTo: "meeting", sessionId: "mtg-1",
            useAsDayCover: false, mimeType: "image/jpeg", fileName: "\(foreign).jpg", bytes: 10, deviceId: "IPHONE-1",
            dayCoverFileName: nil)
        try XCTUnwrap(PhoneSyncMediaFiles.encoded(record)).write(to: foreignDay.appendingPathComponent("\(foreign).json"))
        try jpeg().write(to: foreignDay.appendingPathComponent("\(foreign).jpg"))
        try FileManager.default.createSymbolicLink(
            at: media.appendingPathComponent("2027-01-10"), withDestinationURL: foreignDay)
        let foreignReply = try await delete(rig, token: token, foreign)
        XCTAssertEqual(foreignReply.status, 404)
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignDay.appendingPathComponent("\(foreign).jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignDay.appendingPathComponent("\(foreign).json").path))
    }

    func testDeleteWorksWhileTheAmbientVaultIsLocked() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-600))
        let id = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: id, ["kind": "ambientPhoto", "caption": "Private"]))
        // Kept with a moment that has since been sealed.
        let sealedDir = try writeSession(id: "amb-sealed", start: t0.addingTimeInterval(-3000), isAmbient: true)
        try seal(sealedDir)
        let sealed = try writePhoto(
            takenAt: t0.addingTimeInterval(-2900), kind: .ambientPhoto, attachedTo: .ambient, sessionId: "amb-sealed")

        // The vault is locked now: nothing Ambient is taken or told of.
        rig.box.media.ambientVaultLocked = true
        rig.box.media.liveAmbient = nil
        let declined = try await post(rig, token: token, try body(["kind": "ambientPhoto"]))
        XCTAssertFalse(declined.saved)
        XCTAssertEqual(declined.reason, PhoneSyncMedia.vaultLockedReason)
        XCTAssertEqual(ambientPhotos(locked: true), [])

        // Taking a photo back says nothing about it, so the vault is not asked.
        let response = try await delete(rig, token: token, id)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(String(decoding: response.body, as: UTF8.self), #"{"deleted":true,"ok":true}"#)
        XCTAssertFalse(exists(id))
        let sealedReply = try await delete(rig, token: token, sealed)
        XCTAssertEqual(sealedReply.status, 200)
        XCTAssertNil(sidecar(sealed))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sealedDir.path), "the sealed moment itself is untouched")

        // The live vault, read on the store's own queue, changes nothing either.
        rig.box.media.ambientVaultLocked = false
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-600))
        let third = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: third, ["kind": "ambientPhoto"]))
        rig.box.media.live = { .init(ambientVaultLocked: true) }
        let lockedLive = try await delete(rig, token: token, third)
        XCTAssertEqual(lockedLive.status, 200)
        XCTAssertFalse(exists(third))
    }

    func testAPhotoTakenBackLeavesTheMeetingBeingRecordedAtOnce() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.box.media.activeMeeting = .init(id: "mtg-live", startedAt: t0.addingTimeInterval(-300))
        let store = AppStore(config: Config(), state: DaemonState())
        let kept = UUID().uuidString
        let undone = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: kept))
        _ = try await post(rig, token: token, try body(id: undone, ["capturedAt": iso(t0.addingTimeInterval(-5))]))
        store.reloadMeetingSyncedMedia(root: media, meetingsRoot: meetings)
        await settle("both shown") { store.meetingPhotos(for: "mtg-live").map(\.id) == [kept, undone] }

        // Undo on the iPhone: the app is told, reads again, and the picture is gone.
        let told = rig.box.changes.count
        let response = try await delete(rig, token: token, undone)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(rig.box.changes.count, told + 1)
        store.reloadMeetingSyncedMedia(root: media, meetingsRoot: meetings)
        await settle("taken back") { store.meetingPhotos(for: "mtg-live").map(\.id) == [kept] }
    }

    func testTakingBackAndGivingASessionNeverBringAPhotoBack() throws {
        // A first slice's backfill and an iPhone's Undo at the same moment, many times over.
        let start = t0.addingTimeInterval(-120)
        var ids: [String] = []
        for index in 0..<24 {
            ids.append(try writePhoto(
                takenAt: start.addingTimeInterval(Double(index)), sessionId: "mtg-live", alsoAmbient: true))
        }
        let env = environment()
        let span = start.addingTimeInterval(-60)...t0
        let (root, coverFolder) = (media, covers)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.race", attributes: .concurrent)
        for id in ids {
            group.enter()
            queue.async {
                _ = PhoneSyncMediaFiles.takeBack(id: id, deviceId: "IPHONE-1", environment: env)
                group.leave()
            }
            group.enter()
            queue.async {
                PhoneSyncMediaFiles.assignSessionId(
                    "amb-new", toUnattachedAmbientIn: span, root: root, homeCovers: coverFolder)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        for id in ids { XCTAssertFalse(exists(id), "taken back stays taken back") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dayDirectory.path))
    }

    // MARK: - 4. What the Ambient Vault keeps off Home, and what `recent.md` stops telling

    private func png(width: Int = 64, height: Int = 32) throws -> Data {
        let picture = try jpeg(width: width, height: height)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func coverVersion(
        _ version: Int, day: String, fromAmbient: Bool? = nil, session: String? = nil, caption: String = ""
    ) throws -> HomeDayCoverVersion {
        let name = "home-\(day)-\(LocalImageGenerator.landscapeCoverCacheVersion)-v\(version).png"
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        try png().write(to: covers.appendingPathComponent(name))
        return HomeDayCoverVersion(
            version: version, fileName: name, aesthetic: .default, wordsThen: 200, daypart: .afternoon,
            reason: fromAmbient == true ? "photo" : "milestone", captionLine: caption,
            updatedAt: t0.addingTimeInterval(Double(version)), fromAmbient: fromAmbient, ambientSessionId: session)
    }

    /// Writes a day's manifest whose cover is the last of `versions`.
    private func writeCovers(day: String, _ versions: [HomeDayCoverVersion]) {
        var manifest = HomeDayCoverManifest(dayKey: day)
        manifest.versions = versions
        manifest.activeVersion = versions.last?.version
        HomeDayCoverEvolution.saveManifest(manifest, directory: covers)
    }

    private func vault(locked: Bool, sealing: Set<String> = []) -> HomeCoverVault {
        HomeCoverVault(ambientVaultLocked: locked, sealingSessionIds: sealing, meetingsRoot: meetings)
    }

    private func cover(_ day: String, _ vault: HomeCoverVault) -> (version: Int, listed: [Int])? {
        HomeDayCoverEvolution.cachedCover(forDayKey: day, directory: covers, vault: vault)
            .map { ($0.entry.version, $0.manifest.versions.map(\.version)) }
    }

    func testHomeCoverThatIsAnAmbientPhotoIsNotReadWhileTheVaultIsLocked() throws {
        // A drawn cover, then a photo from an Ambient moment that became the day's cover.
        writeCovers(day: today, [
            try coverVersion(1, day: today, caption: "drawn"),
            try coverVersion(2, day: today, fromAmbient: true, session: "amb-1", caption: "Secret whiteboard"),
        ])
        try writeSession(id: "amb-1", start: t0.addingTimeInterval(-900), isAmbient: true)

        let open = try XCTUnwrap(cover(today, vault(locked: false)))
        XCTAssertEqual(open.version, 2)
        XCTAssertEqual(open.listed, [1, 2])

        // Locked: the cover cached before the lock is not the one read after it. The day falls
        // back to the drawn one, and the photo is not among the versions that can be picked.
        let found = try XCTUnwrap(
            HomeDayCoverEvolution.cachedCover(forDayKey: today, directory: covers, vault: vault(locked: true)))
        XCTAssertEqual(found.entry.version, 1)
        XCTAssertEqual(found.manifest.versions.map(\.version), [1])
        XCTAssertEqual(found.manifest.currentEntry?.version, 1)
        XCTAssertTrue(found.url.lastPathComponent.hasSuffix("-v1.png"))
        XCTAssertFalse(found.manifest.versions.contains { $0.captionLine.contains("Secret") })

        // A day that has nothing but the photo shows no cover at all.
        let only = "2027-01-14"
        writeCovers(day: only, [try coverVersion(1, day: only, fromAmbient: true)])
        XCTAssertNotNil(cover(only, vault(locked: false)))
        XCTAssertNil(cover(only, vault(locked: true)))

        // A photo chosen for the day that is no Ambient moment's stays, vault or not.
        let chosen = "2027-01-13"
        writeCovers(day: chosen, [try coverVersion(1, day: chosen), try coverVersion(2, day: chosen, caption: "holiday")])
        XCTAssertEqual(cover(chosen, vault(locked: true))?.version, 2)
        XCTAssertEqual(cover(chosen, vault(locked: true))?.listed, [1, 2])

        // Nothing on disk was changed by looking: unlocked again, the photo is the cover again.
        XCTAssertEqual(cover(today, vault(locked: false))?.version, 2)
    }

    func testHomeCoverOfASealedMomentIsNotReadWhileOtherCoversAre() throws {
        writeCovers(day: today, [
            try coverVersion(1, day: today),
            try coverVersion(2, day: today, fromAmbient: true, session: "amb-open"),
            try coverVersion(3, day: today, fromAmbient: true, session: "amb-sealed"),
        ])
        try writeSession(id: "amb-open", start: t0.addingTimeInterval(-1800), isAmbient: true)
        let sealed = try writeSession(id: "amb-sealed", start: t0.addingTimeInterval(-900), isAmbient: true)
        XCTAssertEqual(cover(today, vault(locked: false))?.version, 3)

        // Sealed on disk, the vault switch off: its photo is withheld, the other moment's is not.
        try seal(sealed)
        let after = try XCTUnwrap(cover(today, vault(locked: false)))
        XCTAssertEqual(after.version, 2)
        XCTAssertEqual(after.listed, [1, 2])

        // A moment being sealed this instant is withheld before its seal is on disk.
        let sealing = try XCTUnwrap(cover(today, vault(locked: false, sealing: ["amb-open"])))
        XCTAssertEqual(sealing.version, 1)
        XCTAssertEqual(sealing.listed, [1])

        // A manifest that names no real session is not given the benefit of the doubt.
        let odd = "2027-01-12"
        writeCovers(day: odd, [try coverVersion(1, day: odd, fromAmbient: true, session: "../elsewhere")])
        XCTAssertNil(cover(odd, vault(locked: false)))

        // The fallback is a cover that is still on disk.
        try FileManager.default.removeItem(at: covers.appendingPathComponent(try coverVersion(2, day: today).fileName))
        XCTAssertEqual(cover(today, vault(locked: false))?.version, 1)
    }

    @MainActor
    func testStoreClearsAnAmbientHomeCoverAtOnceWhenItsMomentIsSealedOrTheVaultLocks() async throws {
        let day = HomeDayCoverEvolution.dayKey(for: Date())
        writeCovers(day: day, [
            try coverVersion(1, day: day),
            try coverVersion(2, day: day, fromAmbient: true, session: "amb-1", caption: "Secret whiteboard"),
        ])
        let moment = try writeSession(id: "amb-1", start: Date().addingTimeInterval(-900), isAmbient: true)
        var config = Config()
        config.ambientEncryptWithSecureEnclave = false
        let store = AppStore(config: config, state: DaemonState())
        store.homeCoverRoots = (covers, meetings)

        store.refreshCachedHomeCover()
        await settle("the photo is Home's cover") { store.homeCoverManifest?.currentEntry?.version == 2 }
        XCTAssertNotNil(store.homeCoverImage)
        XCTAssertNotNil(store.homeCoverBackdrop)

        // The moment is being sealed: gone before this returns, with nothing read from disk.
        let revision = store.homeCoverRevision
        store.ambientMomentsWillSeal(["amb-1"])
        XCTAssertNil(store.homeCoverManifest)
        XCTAssertNil(store.homeCoverImage)
        XCTAssertNil(store.homeCoverBackdrop)
        XCTAssertGreaterThan(store.homeCoverRevision, revision, "History's day covers are read again too")
        // What is read next is the drawn cover, though the seal is not yet on disk.
        await settle("the drawn cover") { store.homeCoverManifest?.currentEntry?.version == 1 }
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.version), [1])
        XCTAssertNotNil(store.homeCoverBackdrop)

        // Sealed: still the drawn one, and a later read for any reason does not bring it back.
        try seal(moment)
        store.ambientMomentsDidSeal(["amb-1"])
        store.refreshCachedHomeCover()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.version), [1])

        // Opened again (Decrypt all): the photo may be the cover again.
        try FileManager.default.removeItem(at: AmbientVault.envelopeURL(in: moment))
        store.recheckHomeCoverAgainstVault()
        await settle("shown again") { store.homeCoverManifest?.currentEntry?.version == 2 }

        // "Lock existing" seals every unsealed moment: every Ambient photo cover leaves at once.
        store.ambientMomentsWillSeal(nil)
        XCTAssertNil(store.homeCoverManifest)
        XCTAssertNil(store.homeCoverImage)
        XCTAssertNil(store.homeCoverBackdrop)
        store.ambientMomentsDidSeal(nil)
        await settle("shown again") { store.homeCoverManifest?.currentEntry?.version == 2 }

        // The Ambient Vault is switched on. The store's own config still says off, as it does
        // when the switch is changed outside Settings: what the app says is what counts, now
        // and for every later read.
        guard AmbientVault.isHardwareAvailable else { return }
        store.recheckHomeCoverAgainstVault(ambientVaultOn: true)
        XCTAssertNil(store.homeCoverManifest)
        XCTAssertNil(store.homeCoverImage)
        XCTAssertNil(store.homeCoverBackdrop)
        await settle("the drawn cover") { store.homeCoverManifest?.currentEntry?.version == 1 }
        store.refreshCachedHomeCover()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.version), [1], "a later read is held to the lock too")
        XCTAssertTrue(store.homeCoverVault().ambientVaultLocked)

        store.recheckHomeCoverAgainstVault(ambientVaultOn: false)
        await settle("unlocked") { store.homeCoverManifest?.currentEntry?.version == 2 }
    }

    @MainActor
    func testStoreKeepsAHomeCoverThatIsNotAmbientsWhenTheVaultLocks() async throws {
        let day = HomeDayCoverEvolution.dayKey(for: Date())
        writeCovers(day: day, [try coverVersion(1, day: day), try coverVersion(2, day: day, caption: "holiday")])
        let store = AppStore(config: Config(), state: DaemonState())
        store.homeCoverRoots = (covers, meetings)
        store.refreshCachedHomeCover()
        await settle("loaded") { store.homeCoverManifest?.currentEntry?.version == 2 }
        let image = store.homeCoverImage

        store.recheckHomeCoverAgainstVault(ambientVaultOn: true)
        XCTAssertEqual(store.homeCoverManifest?.currentEntry?.version, 2, "not cleared, not even for a frame")
        XCTAssertTrue(store.homeCoverImage === image)
        XCTAssertNotNil(store.homeCoverBackdrop)
        store.ambientMomentsWillSeal(nil)
        XCTAssertEqual(store.homeCoverManifest?.currentEntry?.version, 2)
        store.ambientMomentsDidSeal(nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.version), [1, 2])
        XCTAssertNotNil(store.homeCoverImage)
    }

    /// While the vault withholds the day's own cover, the cover on screen is an older version.
    /// Taking that one back (or one that could only be picked) is a change to the day all the
    /// same: Home and History are told, and stop showing it before anything is read again.
    @MainActor
    func testTakingBackTheCoverShownInPlaceOfAWithheldOneLeavesHomeAndHistoryAtOnce() async throws {
        let day = HomeDayCoverEvolution.dayKey(for: Date())
        let rig = makeRig()
        let token = try await pair(rig)
        // Two photos chosen as the day's cover, then one from an Ambient moment that is sealed.
        let older = UUID().uuidString
        let newer = UUID().uuidString
        let secret = UUID().uuidString
        for (id, caption) in [(older, "Holiday"), (newer, "Harbour")] {
            let kept = try await post(rig, token: token, try body(id: id, [
                "kind": "dayCover", "useAsDayCover": true, "dateKey": day, "caption": caption,
            ]))
            XCTAssertTrue(kept.dayCoverUpdated)
        }
        rig.box.media.liveAmbient = .init(id: "amb-1", startedAt: t0.addingTimeInterval(-600))
        let ambient = try await post(rig, token: token, try body(id: secret, [
            "kind": "ambientPhoto", "useAsDayCover": true, "dateKey": day, "caption": "Secret whiteboard",
        ]))
        XCTAssertTrue(ambient.dayCoverUpdated)
        try seal(try writeSession(id: "amb-1", start: t0.addingTimeInterval(-600), isAmbient: true))

        func record(_ id: String) -> PhoneSyncMediaRecord? {
            PhoneSyncMediaFiles.record(inSidecar: "\(id).json", of: media.appendingPathComponent(day, isDirectory: true))
        }
        func onDisk() -> HomeDayCoverManifest? { PhoneSyncMediaDayCover.manifest(dayKey: day, directory: covers) }
        let olderFile = try XCTUnwrap(record(older)?.dayCoverFileName)
        let newerFile = try XCTUnwrap(record(newer)?.dayCoverFileName)
        let secretFile = try XCTUnwrap(record(secret)?.dayCoverFileName)
        // On disk the day's cover is the Ambient photo. What may be shown is the newest other one.
        XCTAssertEqual(onDisk()?.currentEntry?.fileName, secretFile)
        XCTAssertEqual(onDisk()?.versions.map(\.fileName), [olderFile, newerFile, secretFile])
        let open = vault(locked: false)
        XCTAssertEqual(
            HomeDayCoverEvolution.cachedCover(forDayKey: day, directory: covers, vault: open)?.entry.fileName, newerFile)

        let store = AppStore(config: Config(), state: DaemonState())
        store.homeCoverRoots = (covers, meetings)
        store.refreshCachedHomeCover()
        await settle("the newest cover that is not withheld") {
            store.homeCoverManifest?.currentEntry?.fileName == newerFile
        }
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.fileName), [olderFile, newerFile])
        let shownPath = try XCTUnwrap(store.homeCoverBackdrop?.imagePath)
        XCTAssertEqual(URL(fileURLWithPath: shownPath).lastPathComponent, newerFile)
        // What a History day header holds for that day: the same cover, the same versions.
        let history = (path: shownPath, manifest: store.homeCoverManifest)

        // 1. A version that is not on screen, only in the picker, is taken back by the iPhone.
        var told = rig.box.coverChanges.count
        let first = try await delete(rig, token: token, older)
        XCTAssertEqual(first.status, 200)
        XCTAssertEqual(rig.box.coverChanges.count, told + 1, "the day changed, though its cover on disk did not")
        XCTAssertEqual(rig.box.coverChanges.last, day)
        XCTAssertEqual(onDisk()?.versions.map(\.fileName), [newerFile, secretFile])
        XCTAssertEqual(onDisk()?.currentEntry?.fileName, secretFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: covers.appendingPathComponent(olderFile).path))
        // History: the header keeps its cover and stops listing the version that is gone.
        guard case .cover(let listed) = HomeDayCoverEvolution.remaining(
            shownPath: history.path, manifest: history.manifest, directory: covers)
        else { return XCTFail("the cover shown is still on disk") }
        XCTAssertEqual(listed?.versions.map(\.fileName), [newerFile])
        // Home: the same, before this returns, and the picture is not cleared for a frame.
        var revision = store.homeCoverRevision
        let image = store.homeCoverImage
        store.homeDayCoversChanged()
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.fileName), [newerFile])
        XCTAssertTrue(store.homeCoverImage === image)
        XCTAssertNotNil(store.homeCoverBackdrop)
        XCTAssertGreaterThan(store.homeCoverRevision, revision, "History's day covers are read again")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.homeCoverManifest?.currentEntry?.fileName, newerFile)
        XCTAssertEqual(store.homeCoverManifest?.versions.map(\.fileName), [newerFile])

        // 2. The cover on screen itself is taken back. It was never the manifest's own cover.
        told = rig.box.coverChanges.count
        let taken = PhoneSyncMediaFiles.takeBack(id: newer, deviceId: "IPHONE-1", environment: rig.box.media)
        XCTAssertEqual(taken.removed.map(\.id), [newer])
        XCTAssertEqual(taken.coverDays, [day])
        XCTAssertFalse(FileManager.default.fileExists(atPath: shownPath))
        XCTAssertEqual(onDisk()?.versions.map(\.fileName), [secretFile], "the Ambient photo is not touched")
        // History: nothing of the header's cover may stay.
        XCTAssertEqual(
            HomeDayCoverEvolution.remaining(shownPath: history.path, manifest: listed, directory: covers), .nothing)
        XCTAssertNil(HomeDayCoverEvolution.cachedCover(forDayKey: day, directory: covers, vault: open))
        // Home: gone before this returns, and nothing read afterwards brings a cover back.
        XCTAssertNotNil(store.homeCoverImage, "nothing has told the store yet")
        revision = store.homeCoverRevision
        store.homeDayCoversChanged()
        XCTAssertNil(store.homeCoverManifest)
        XCTAssertNil(store.homeCoverImage)
        XCTAssertNil(store.homeCoverBackdrop)
        XCTAssertGreaterThan(store.homeCoverRevision, revision)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(store.homeCoverManifest)
        XCTAssertNil(store.homeCoverImage)
        XCTAssertNil(store.homeCoverBackdrop)

        // The same through the endpoint: the app is told of the day when the shown one goes.
        let again = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: again, [
            "kind": "dayCover", "useAsDayCover": true, "dateKey": day, "caption": "Harbour",
        ]))
        // A photo that becomes the cover is the manifest's own: the Ambient one is chosen again.
        let secretVersion = try XCTUnwrap(onDisk()?.versions.first { $0.fileName == secretFile }?.version)
        XCTAssertTrue(HomeDayCoverEvolution.selectVersion(secretVersion, dayKey: day, directory: covers))
        XCTAssertEqual(onDisk()?.currentEntry?.fileName, secretFile)
        told = rig.box.coverChanges.count
        let last = try await delete(rig, token: token, again)
        XCTAssertEqual(last.status, 200)
        XCTAssertEqual(Array(rig.box.coverChanges.dropFirst(told)), [day])

        // A photo with no cover made from it changes no day.
        let plain = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: plain, ["dateKey": day]))
        told = rig.box.coverChanges.count
        XCTAssertEqual(
            PhoneSyncMediaFiles.takeBack(id: plain, deviceId: "IPHONE-1", environment: rig.box.media).coverDays, [])
        XCTAssertEqual(rig.box.coverChanges.count, told)
    }

    /// An Ambient session as `recent.md` is written from it: `spokeAgo` seconds ago, or silent.
    private func ambientDocument(_ id: String, now: Date, spokeAgo: TimeInterval?) -> MeetingTranscriptDocument {
        let start = now.addingTimeInterval(-3600)
        let segments = spokeAgo.map { ago in
            [MeetingSegment(
                id: "s1", speakerId: "S0", speakerLabel: "S0", start: 3600 - ago - 4, end: 3600 - ago,
                text: "look at the board", channel: .mic)]
        } ?? []
        return MeetingTranscriptDocument(
            id: id, title: "Ambient", createdAt: ISO8601DateFormatter().string(from: start),
            captureMode: .singleMic, speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja")], segments: segments)
    }

    /// What the controller hands the bridge: one moment's photos, read from the folder as it is.
    private func photosOnDisk(of session: String) -> [AmbientSyncedPhoto] {
        AmbientTimelineStore.loadSyncedPhotos(
            root: media, meetingsRoot: meetings, ambientVaultLocked: false, calendar: .current
        ).filter { $0.sessionId == session }
    }

    func testTakingBackTheOnlyPhotoOfAPhotoOnlyEpisodeRemovesRecentContext() throws {
        let now = Date()
        let url = tmp.appendingPathComponent("recent.md")
        let id = try writePhoto(
            takenAt: now.addingTimeInterval(-40), kind: .whiteboard, attachedTo: .ambient, sessionId: "amb",
            caption: "Salary bands", ocr: "L5 240k")
        // Nothing said in the window: twenty minutes ago, and not at all.
        for doc in [ambientDocument("amb", now: now, spokeAgo: 20 * 60), ambientDocument("amb", now: now, spokeAgo: nil)] {
            AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb"), now: now, to: url)
            let written = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(written.contains("Salary bands"))
            XCTAssertTrue(written.contains("L5 240k"))
            XCTAssertFalse(written.contains("look at the board"), "out of the window")
        }

        // The iPhone takes it back. The same refresh now has nothing to tell: the file goes,
        // it is not left as it was until it expires.
        let taken = PhoneSyncMediaFiles.takeBack(id: id, deviceId: "IPHONE-1", environment: environment())
        XCTAssertEqual(taken.removed.map(\.id), [id])
        XCTAssertEqual(photosOnDisk(of: "amb"), [])
        AmbientAgentContextBridge.updateRecentContext(
            from: ambientDocument("amb", now: now, spokeAgo: nil), photos: photosOnDisk(of: "amb"), now: now, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // And when the words have left the window as well.
        try Data("- **[Whiteboard]** (2:00 PM): Salary bands — L5 240k\n".utf8).write(to: url)
        AmbientAgentContextBridge.updateRecentContext(
            from: ambientDocument("amb", now: now, spokeAgo: 20 * 60), photos: [], now: now, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // Nothing to tell and nothing written before: nothing is made.
        AmbientAgentContextBridge.updateRecentContext(
            from: ambientDocument("amb", now: now, spokeAgo: nil), photos: [], now: now, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRecentContextDropsAPhotoTakenBackWhileItsEpisodeStillSpeaks() throws {
        let now = Date()
        let url = tmp.appendingPathComponent("recent.md")
        let doc = ambientDocument("amb", now: now, spokeAgo: 60)
        let gone = try writePhoto(
            takenAt: now.addingTimeInterval(-40), kind: .slide, attachedTo: .ambient, sessionId: "amb",
            caption: "Layoff list", ocr: "Names follow")
        try writePhoto(
            takenAt: now.addingTimeInterval(-30), kind: .whiteboard, attachedTo: .ambient, sessionId: "amb",
            caption: "Sprint board")
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb"), now: now, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Layoff list"))

        XCTAssertEqual(
            PhoneSyncMediaFiles.takeBack(id: gone, deviceId: "IPHONE-1", environment: environment()).removed.count, 1)
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb"), now: now, to: url)
        let after = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(after.contains("Layoff list"))
        XCTAssertFalse(after.contains("Names follow"))
        XCTAssertFalse(after.contains("[Slide]"))
        XCTAssertTrue(after.contains("Sprint board"))
        XCTAssertTrue(after.contains("look at the board"))
    }

    func testRecentContextWrittenForAClosedMomentIsRemovedOnlyWhenItTellsOfThatMomentsPhotos() throws {
        let now = Date()
        let url = tmp.appendingPathComponent("recent.md")
        let doc = ambientDocument("amb-closed", now: now, spokeAgo: 60)
        try writePhoto(
            takenAt: now.addingTimeInterval(-40), attachedTo: .ambient, sessionId: "amb-closed", caption: "Salary bands")

        // Words only: there is no photo in it to be stale about.
        AmbientAgentContextBridge.updateRecentContext(from: doc, now: now, to: url)
        XCTAssertFalse(AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: "amb-closed", at: url))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        // With a photo: another moment's photo does not touch it, its own removes it.
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb-closed"), now: now, to: url)
        XCTAssertFalse(AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: "amb-other", at: url))
        XCTAssertFalse(AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: "amb", at: url), "not a prefix of it either")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Salary bands"))
        XCTAssertTrue(AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: "amb-closed", at: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // No file: nothing to do.
        XCTAssertFalse(AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: "amb-closed", at: url))
        // A file that cannot be read as what was written is not trusted to be clean.
        try Data([0xFF, 0xFE, 0x00, 0xD8]).write(to: url)
        XCTAssertTrue(AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: "amb-closed", at: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDeleteRemovesRecentContextThatStillToldOfAPhotoFromAMomentThatHasClosed() async throws {
        // The app's own wiring: whatever changes a photo of Ambient's is told to the controller.
        let url = tmp.appendingPathComponent("agent/recent.md")
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: meetings, cuesURL: tmp.appendingPathComponent("cues.json"),
                loopsURL: tmp.appendingPathComponent("loops.json"), mediaRoot: media, homeCoversDir: covers,
                agentContextURL: url))
        let rig = makeRig()
        rig.box.media.mediaChanged = { [box = rig.box] record in
            box.note(record)
            guard PhoneSyncMediaFiles.isAmbientCapture(record) else { return }
            controller.refreshAgentContextForSyncedMedia(record)
        }
        let token = try await pair(rig)

        // The moment closed two minutes ago. No episode is open: nothing can write the file again.
        let now = Date()
        let doc = ambientDocument("amb-closed", now: now, spokeAgo: 120)
        let secret = try writePhoto(
            takenAt: now.addingTimeInterval(-150), kind: .whiteboard, attachedTo: .ambient, sessionId: "amb-closed",
            caption: "Salary bands", ocr: "L5 240k")
        let elsewhere = try writePhoto(
            takenAt: now.addingTimeInterval(-7200), attachedTo: .ambient, sessionId: "amb-this-morning")
        let ofMeeting = try writePhoto(takenAt: now.addingTimeInterval(-100), sessionId: "mtg-1")
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb-closed"), now: now, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("L5 240k"))

        // Another photo arrives for that moment. It is not in the file, and nothing in the file
        // is untrue: the file stays, and so does what an agent can read of the moment.
        let arrived = try writePhoto(
            takenAt: now.addingTimeInterval(-110), attachedTo: .ambient, sessionId: "amb-closed", caption: "Later")
        let arrivedRecord = try XCTUnwrap(PhoneSyncMediaFiles.record(
            inSidecar: "\(arrived).json",
            of: media.appendingPathComponent(PhoneSyncVibes.dayKey(for: now.addingTimeInterval(-110), calendar: calendar))))
        XCTAssertTrue(PhoneSyncMediaFiles.isKept(arrivedRecord, in: media))
        controller.refreshAgentContextForSyncedMedia(arrivedRecord)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("L5 240k"))

        // Photos that are not in it are taken back: it stays as it is.
        for other in [elsewhere, ofMeeting] {
            let response = try await delete(rig, token: token, other)
            XCTAssertEqual(response.status, 200)
        }
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Salary bands"))

        // The one it tells of is taken back: its caption and what was read in it are gone at
        // once, not when the file would have expired.
        let response = try await delete(rig, token: token, secret)
        XCTAssertEqual(response.status, 200)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(rig.box.changes.map(\.id), [elsewhere, ofMeeting, secret])
        XCTAssertFalse(PhoneSyncMediaFiles.isKept(try XCTUnwrap(rig.box.changes.last), in: media))

        // A meeting that was that moment is deleted, and its photos with it: the same.
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb-closed"), now: now, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Later"))
        controller.refreshAgentContextForRemovedMedia(ofSession: "amb-other")
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        controller.refreshAgentContextForRemovedMedia(ofSession: "amb-closed")
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testANewerVersionTellsOfTheAmbientVersionItReplaced() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let moment = UUID().uuidString
        // The first version was kept with a moment that has since closed.
        let first = try writePhoto(
            takenAt: t0.addingTimeInterval(-20), kind: .whiteboard, attachedTo: .ambient, sessionId: "amb-closed",
            caption: "Salary bands", momentId: moment, receivedAt: t0.addingTimeInterval(-19))
        // A meeting's own picture that is replaced was never Ambient's: nobody is told of it.
        let meetingMoment = UUID().uuidString
        let meetingFirst = try writePhoto(
            takenAt: t0.addingTimeInterval(-20), sessionId: "mtg-1", momentId: meetingMoment,
            receivedAt: t0.addingTimeInterval(-19))
        rig.box.media.liveAmbient = .init(id: "amb-live", startedAt: t0.addingTimeInterval(-10))

        let second = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: second, ["momentId": moment, "caption": "Board"]))
        XCTAssertFalse(exists(first))
        // Told of both, the one that went first: its caption is no longer the photo's, and
        // whoever told of it (`recent.md`) can see that it is gone.
        let told = rig.box.changes
        XCTAssertEqual(told.map(\.id), [first, second])
        XCTAssertEqual(told.first?.ambientSession, "amb-closed")
        XCTAssertFalse(PhoneSyncMediaFiles.isKept(told[0], in: media))
        XCTAssertTrue(PhoneSyncMediaFiles.isKept(told[1], in: media))

        rig.box.media.liveAmbient = nil
        rig.box.media.activeMeeting = .init(id: "mtg-1", startedAt: t0.addingTimeInterval(-600))
        let meetingSecond = UUID().uuidString
        _ = try await post(rig, token: token, try body(id: meetingSecond, ["momentId": meetingMoment]))
        XCTAssertFalse(exists(meetingFirst))
        XCTAssertEqual(rig.box.changes.map(\.id), [first, second, meetingSecond])
    }

    func testOfflineForgetLeavesNoPhotoInRecentContext() throws {
        let now = Date()
        let url = tmp.appendingPathComponent("recent.md")
        try writeSession(id: "amb-1", start: now.addingTimeInterval(-600), duration: 300, isAmbient: true)
        let id = try writePhoto(
            takenAt: now.addingTimeInterval(-500), attachedTo: .ambient, sessionId: "amb-1", caption: "Salary bands")
        AmbientAgentContextBridge.updateRecentContext(
            from: ambientDocument("amb-1", now: now, spokeAgo: 400), photos: photosOnDisk(of: "amb-1"), now: now, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Salary bands"))

        AmbientOfflineForget.run(
            window: .lastHour, now: now, root: meetings, loopsURL: tmp.appendingPathComponent("loops.json"),
            cuesURL: tmp.appendingPathComponent("cues.json"), agentContextURL: url, mediaRoot: media, homeCovers: covers)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(photosOnDisk(of: "amb-1").map(\.id).filter { $0 == id }, [])
    }

    func testSwitchingTheVaultOnLeavesNoRecentContextBehindAndLetsNoneBeWritten() throws {
        let now = Date()
        let url = tmp.appendingPathComponent("recent.md")
        defer { AmbientAgentContextBridge.setAmbientVaultOn(false, at: url) }
        let doc = ambientDocument("amb", now: now, spokeAgo: 60)
        try writePhoto(
            takenAt: now.addingTimeInterval(-40), attachedTo: .ambient, sessionId: "amb", caption: "Salary bands")
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb"), now: now, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Salary bands"))

        // The app's switch goes on: what was told before it does not wait to expire.
        AmbientAgentContextBridge.setAmbientVaultOn(true, at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        // A writer whose own settings have not caught up writes nothing, words or photos.
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb"), now: now, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        // And a file that turned up some other way does not survive its next refresh.
        try Data("- **[Photo]** (2:00 PM): Salary bands\n".utf8).write(to: url)
        AmbientAgentContextBridge.updateRecentContext(from: doc, now: now, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // Switched off again: nothing comes back by itself, and the next refresh writes as before.
        AmbientAgentContextBridge.setAmbientVaultOn(false, at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        AmbientAgentContextBridge.updateRecentContext(from: doc, photos: photosOnDisk(of: "amb"), now: now, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Salary bands"))
    }

    func testDeletingAMeetingSaysWhichAmbientMomentsLostAPhoto() throws {
        try writeSession(id: "mtg-1", start: t0.addingTimeInterval(-600), isAmbient: false)
        // A meeting's own picture, and an Ambient moment's that was made this meeting.
        try writePhoto(takenAt: t0.addingTimeInterval(-300), sessionId: "mtg-1")
        let plain = MeetingSyncedPhotos.forgetMeeting(id: "mtg-1", mediaRoot: media, meetingsRoot: meetings, homeCovers: covers)
        XCTAssertEqual(plain.removedCount, 1)
        XCTAssertEqual(plain.removedAmbientSessions, [], "no Ambient moment told of it")

        try writePhoto(takenAt: t0.addingTimeInterval(-200), attachedTo: .ambient, sessionId: "mtg-1")
        // One that is Ambient's as well is handed over, not removed: Ambient still has it.
        let both = try writePhoto(
            takenAt: t0.addingTimeInterval(-100), sessionId: "mtg-1", alsoAmbient: true, ambientSessionId: "amb-1")
        let pruned = MeetingSyncedPhotos.forgetMeeting(id: "mtg-1", mediaRoot: media, meetingsRoot: meetings, homeCovers: covers)
        XCTAssertEqual(pruned.removedCount, 1)
        XCTAssertEqual(pruned.detachedCount, 1)
        XCTAssertEqual(pruned.removedAmbientSessions, ["mtg-1"])
        XCTAssertEqual(sidecar(both)?.sessionId, "amb-1")
        XCTAssertEqual(
            PhoneSyncMediaFiles.Pruned(removedAmbientSessions: ["a"]).merging(.init(removedAmbientSessions: ["b"]))
                .removedAmbientSessions, ["a", "b"])
    }
}
