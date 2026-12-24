import XCTest
@testable import YapCore

/// Build 7 with its three parts together: recording from a Live Activity, several Macs and
/// Paired Mac Compute, and photos. What only shows once they meet, and the last findings of
/// their reviews:
///
///   - a private photo is not sent to become a day's cover unless its day was written down;
///   - a locked vault on the Mac holds what is the vault's and nothing else;
///   - a sync that went through is taken in even while Privacy Lock is on;
///   - a photo an earlier build left a `.dayCover` after it stopped being the cover;
///   - packing a dictation's audio stops when its deadline has passed;
///   - photos go to the Primary Sync Mac, under that Mac's token;
///   - a Dynamic Island dictation a paired Mac processed says so.
final class YapBuild7IntegrationTests: XCTestCase {
    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, URL, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild7IntegrationTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.b7i.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, directory, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func moment(
        _ kind: YapVisualMomentKind,
        minutesAgo: Double,
        ocr: String? = nil,
        cover: Bool = false,
        meeting: UUID? = nil
    ) -> YapVisualMoment {
        YapVisualMoment(
            capturedAt: now.addingTimeInterval(-minutesAgo * 60),
            kind: kind,
            meetingId: meeting,
            ocrText: ocr,
            useAsDayCover: cover,
            calendar: utc
        )
    }

    private func bytes(_ count: Int) -> Data {
        Data(repeating: 0x5A, count: count)
    }

    private let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)

    /// A Mac that answers `POST /v1/media` by what it was sent, and remembers each request.
    private final class MediaMac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var received: [YapMediaUploadRequest] = []
        private var tokens: [String] = []
        private let answer: @Sendable (YapMediaUploadRequest) -> YapHTTPResponse

        init(answer: @escaping @Sendable (YapMediaUploadRequest) -> YapHTTPResponse) {
            self.answer = answer
        }

        var uploads: [YapMediaUploadRequest] {
            lock.lock()
            defer { lock.unlock() }
            return received
        }

        var authorizations: [String] {
            lock.lock()
            defer { lock.unlock() }
            return tokens
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let upload = try JSONDecoder().decode(YapMediaUploadRequest.self, from: request.body)
            record(upload, authorization: request.headers["Authorization"] ?? "")
            return answer(upload)
        }

        private func record(_ upload: YapMediaUploadRequest, authorization: String) {
            lock.lock()
            defer { lock.unlock() }
            received.append(upload)
            tokens.append(authorization)
        }

        /// A Mac that keeps everything it is sent.
        static func keepingEverything() -> MediaMac {
            MediaMac { saved($0) }
        }

        static func saved(_ upload: YapMediaUploadRequest) -> YapHTTPResponse {
            YapHTTPResponse(status: 200, body: Data(#"{"id":"\#(upload.id)","saved":true}"#.utf8))
        }

        static func vaultLocked(_ upload: YapMediaUploadRequest) -> YapHTTPResponse {
            YapHTTPResponse(
                status: 200,
                body: Data(#"{"id":"\#(upload.id)","saved":false,"reason":"vaultLocked","dayCoverUpdated":false}"#.utf8)
            )
        }
    }

    /// One pass as `YapVisualMediaSync.uploadPending` makes it: the batch the planner
    /// hands out, each photo asked about once more before it goes, sent through the store,
    /// and the pass ended when the planner says so. Returns the ids that were sent.
    @discardableResult
    private func runPass(
        _ planner: inout YapVisualUploadPlanner,
        store: YapSharedStore,
        mac: MediaMac,
        at time: Date,
        token: String = "tok"
    ) async -> [UUID] {
        let client = YapVisualMediaClient(transport: mac)
        let pairing = planner.pairingGeneration
        var sent: [UUID] = []
        for moment in planner.batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: time) {
            guard planner.isDue(moment, now: time) else { continue }
            guard let jpeg = store.visualMomentImageData(for: moment), !jpeg.isEmpty else {
                planner.markUnsendable(moment)
                continue
            }
            let before = mac.uploads.count
            let result = await client.upload(moment, jpegData: jpeg, from: store, to: UUID(), candidates: [endpoint], token: token)
            if mac.uploads.count > before {
                sent.append(moment.id)
            }
            if planner.settle(result, for: moment, startedUnder: pairing, in: store, now: time) != .carryOn {
                break
            }
        }
        return sent
    }

    /// The Swift files of the app, with their comments taken out.
    private func appSource(_ path: String) throws -> String {
        // ios/YapCore/Tests/YapCoreTests/<this file> → ios/
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    // MARK: - A Private Cover Is Not Sent Unless Its Day Was Written Down

    func testAPrivateCoverWhoseDayCannotBeWrittenDownIsNotSent() async throws {
        let (store, directory, cleanup) = makeStore()
        defer { cleanup() }
        // A whiteboard with writing on it, chosen as the day's cover: private, and a cover
        // on the Mac the moment it arrives.
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", cover: true)
        XCTAssertTrue(board.isPrivateCoverOnMac)
        XCTAssertTrue(store.addVisualMoment(board, jpegData: bytes(8)))
        // A picture taken to be a cover, on another day: nothing about it is private.
        let view = moment(.dayCover, minutesAgo: 60 * 30, cover: true)
        XCTAssertFalse(view.isPrivateCoverOnMac)
        XCTAssertTrue(store.addVisualMoment(view, jpegData: bytes(8)))

        // The file the days are kept in cannot be written: a folder is in its place.
        let daysFile = directory.appendingPathComponent("yap.shared.privateCoverDays.v1.json")
        try FileManager.default.createDirectory(at: daysFile, withIntermediateDirectories: true)
        try bytes(1).write(to: daysFile.appendingPathComponent("in-the-way"))

        // The store says so, where it used to say nothing.
        XCTAssertFalse(store.savePrivateCoverDayRecords([YapPrivateCoverDay(moment: board)]))
        XCTAssertEqual(store.privateCoverDays(), [])
        XCTAssertFalse(store.isPrivateCoverDayRecorded(for: board))
        XCTAssertThrowsError(try store.mediaUploadRequest(for: board, jpegData: bytes(8))) { error in
            XCTAssertEqual(error as? YapPrivateCoverError, .dayNotRecorded)
        }
        // A photo that is not a private cover has nothing to write down, and still goes.
        XCTAssertNoThrow(try store.mediaUploadRequest(for: view, jpegData: bytes(8)))

        // The pass: the private cover never reaches the Mac. Not a byte of it.
        let mac = MediaMac.keepingEverything()
        let blocked = await YapVisualMediaClient(transport: mac)
            .upload(board, jpegData: bytes(8), from: store, to: UUID(), candidates: [endpoint], token: "tok")
        XCTAssertEqual(blocked.outcome, .transientFailure(reason: YapPrivateCoverError.diagnosticReason))
        XCTAssertNil(blocked.reached)
        XCTAssertEqual(mac.uploads.count, 0)
        // One word for the log, and nothing the photo says.
        XCTAssertEqual(blocked.outcome.diagnosticReason, "private_cover_unrecorded")

        var planner = YapVisualUploadPlanner()
        let sent = await runPass(&planner, store: store, mac: mac, at: now)
        // The other photo went; the private cover was held back, is still pending, and is
        // due again later like anything that failed for now.
        XCTAssertEqual(sent, [view.id])
        XCTAssertEqual(mac.uploads.map(\.id), [view.uploadId.uuidString])
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [board.id])
        XCTAssertEqual(planner.retryDelay(for: store.pendingVisualMoments(), privacyLockEnabled: false, now: now), 4)
        XCTAssertEqual(store.privateCoverDays(), [])

        // The disk is fine again: the day is written down first, and then the photo goes.
        try FileManager.default.removeItem(at: daysFile)
        let later = now.addingTimeInterval(5)
        let pass1 = await runPass(&planner, store: store, mac: mac, at: later)
        XCTAssertEqual(pass1, [board.id])
        XCTAssertEqual(mac.uploads.count, 2)
        XCTAssertEqual(store.privateCoverDays(), [YapPrivateCoverDay(moment: board)])
        XCTAssertTrue(store.isPrivateCoverDayRecorded(for: board))
        XCTAssertEqual(store.pendingVisualMoments(), [])
    }

    func testADayThatIsAlreadyWrittenDownNeedsNoSecondWrite() throws {
        let (store, directory, cleanup) = makeStore()
        defer { cleanup() }
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", cover: true)
        store.addVisualMoment(board, jpegData: bytes(8))
        _ = try store.mediaUploadRequest(for: board, jpegData: bytes(8))
        XCTAssertEqual(store.privateCoverDays(), [YapPrivateCoverDay(moment: board)])

        // The container can no longer be written to. The day is on disk, so the same
        // photo may still go: nothing new has to be recorded for it.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        XCTAssertNoThrow(try store.mediaUploadRequest(for: board, jpegData: bytes(8)))

        // A private cover of another day has a day to write down, and cannot.
        let slide = moment(.slide, minutesAgo: 60 * 26, ocr: "Q3 numbers", cover: true)
        XCTAssertThrowsError(try store.mediaUploadRequest(for: slide, jpegData: bytes(8))) { error in
            XCTAssertEqual(error as? YapPrivateCoverError, .dayNotRecorded)
        }
        XCTAssertEqual(store.privateCoverDays(), [YapPrivateCoverDay(moment: board)])
    }

    // MARK: - A Locked Vault Holds What Is the Vault's, and Nothing Else

    func testAVaultLockedAnswerForADemotedCoverDoesNotStopTheNewCoverInTheSamePass() async throws {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }
        // Yesterday's picture was the day's cover, and the Mac has it.
        let old = moment(.dayCover, minutesAgo: 30, cover: true)
        store.addVisualMoment(old, jpegData: bytes(8))
        store.markVisualMomentSynced(old, at: now)
        XCTAssertEqual(store.pendingVisualMoments(), [])

        // A new picture is taken as the cover of the same day. The old one is the cover
        // no longer: it is a photo like any other now, and the Mac has to hear of both.
        let new = moment(.dayCover, minutesAgo: 2, cover: true)
        XCTAssertEqual(new.dateKey, old.dateKey)
        store.addVisualMoment(new, jpegData: bytes(8))
        let pending = store.pendingVisualMoments()
        XCTAssertEqual(pending.map(\.id), [old.id, new.id], "the one that stopped being the cover goes first")
        XCTAssertEqual(pending.map(\.kind), [.ambientPhoto, .dayCover])
        // And a whiteboard of a meeting, which is not the vault's either.
        let board = moment(.whiteboard, minutesAgo: 10, ocr: "Roadmap", meeting: UUID())
        store.addVisualMoment(board, jpegData: bytes(8))

        // The Mac's Ambient vault is locked: it turns every Ambient photo away, and takes
        // a meeting's whiteboard and a picture chosen as the cover.
        let mac = MediaMac { upload in
            upload.kind == YapVisualMomentKind.ambientPhoto.rawValue ? MediaMac.vaultLocked(upload) : MediaMac.saved(upload)
        }
        var planner = YapVisualUploadPlanner()
        let sent = await runPass(&planner, store: store, mac: mac, at: now)

        // All three were sent in the one pass, and the two the vault does not hold are with
        // the Mac: the new cover among them, straight away and not ten minutes later.
        XCTAssertEqual(sent, [old.id, board.id, new.id])
        XCTAssertEqual(mac.uploads.map(\.kind), ["ambientPhoto", "whiteboard", "dayCover"])
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [old.id])
        let saved = store.loadVisualMoments().filter(\.isSyncedToMac)
        XCTAssertEqual(Set(saved.map(\.id)), [new.id, board.id])
        XCTAssertNil(planner.pausedUntil, "nothing but the vault's own waits")

        // Only the photo that was turned away waits, for ten minutes.
        let held = try XCTUnwrap(store.pendingVisualMoments().first)
        XCTAssertTrue(planner.isHeldByVault(held, now: now.addingTimeInterval(599)))
        XCTAssertEqual(planner.vaultPausedUntil, now.addingTimeInterval(YapVisualUploadPlanner.vaultLockedPause))
        XCTAssertEqual(planner.batch(from: [held], privacyLockEnabled: false, now: now.addingTimeInterval(599)), [])
        XCTAssertNil(planner.retryDelay(for: [held], privacyLockEnabled: false, now: now.addingTimeInterval(599)))
        let pass2 = await runPass(&planner, store: store, mac: mac, at: now.addingTimeInterval(60))
        XCTAssertEqual(pass2, [])
        XCTAssertEqual(mac.uploads.count, 3, "not sent again while it waits")

        // A cover chosen while it waits still goes at once.
        let next = moment(.dayCover, minutesAgo: 60 * 30, cover: true)
        store.addVisualMoment(next, jpegData: bytes(8))
        let pass3 = await runPass(&planner, store: store, mac: mac, at: now.addingTimeInterval(120))
        XCTAssertEqual(pass3, [next.id])

        // Ten minutes on it is tried again.
        XCTAssertFalse(planner.isHeldByVault(held, now: now.addingTimeInterval(601)))
        let pass4 = await runPass(&planner, store: store, mac: mac, at: now.addingTimeInterval(601))
        XCTAssertEqual(pass4, [old.id])
    }

    func testOneVaultLockedAnswerHoldsEveryAmbientPhotoAndNothingElse() async {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }
        let ambient = (0..<4).map { moment(.ambientPhoto, minutesAgo: Double(40 - $0)) }
        let slide = moment(.slide, minutesAgo: 5, ocr: "Agenda", meeting: UUID())
        for item in ambient + [slide] {
            store.addVisualMoment(item, jpegData: bytes(8))
        }
        let mac = MediaMac { upload in
            upload.kind == YapVisualMomentKind.ambientPhoto.rawValue ? MediaMac.vaultLocked(upload) : MediaMac.saved(upload)
        }
        var planner = YapVisualUploadPlanner()

        // The first Ambient photo is turned away. The other three are the vault's too, and
        // are not sent to be turned away one by one. The meeting's slide goes.
        let pass5 = await runPass(&planner, store: store, mac: mac, at: now)
        XCTAssertEqual(pass5, [ambient[0].id, slide.id])
        XCTAssertEqual(mac.uploads.map(\.kind), ["ambientPhoto", "slide"])
        XCTAssertEqual(Set(store.pendingVisualMoments().map(\.id)), Set(ambient.map(\.id)))
        XCTAssertEqual(planner.batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: now), [])
        XCTAssertNil(planner.retryDelay(for: store.pendingVisualMoments(), privacyLockEnabled: false, now: now))

        // Ten minutes on, with the vault still locked: one more is tried, not all four,
        // and it is one that has not been turned away yet.
        let later = now.addingTimeInterval(601)
        let pass6 = await runPass(&planner, store: store, mac: mac, at: later)
        XCTAssertEqual(pass6, [ambient[1].id])
        XCTAssertEqual(mac.uploads.count, 3)
    }

    func testAPhotoTheVaultNeverTakesDoesNotHoldUpTheOnesBehindIt() async {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }
        // The oldest Ambient photo belongs to a session the Mac has sealed for good.
        let sealed = moment(.ambientPhoto, minutesAgo: 50)
        let others = [moment(.ambientPhoto, minutesAgo: 40), moment(.ambientPhoto, minutesAgo: 30)]
        for item in [sealed] + others {
            store.addVisualMoment(item, jpegData: bytes(8))
        }
        let sealedID = sealed.uploadId.uuidString
        let mac = MediaMac { upload in
            upload.id == sealedID ? MediaMac.vaultLocked(upload) : MediaMac.saved(upload)
        }
        var planner = YapVisualUploadPlanner()

        // It goes first, as the oldest, and makes the others wait this once.
        let pass7 = await runPass(&planner, store: store, mac: mac, at: now)
        XCTAssertEqual(pass7, [sealed.id])
        // After that it goes last: the others reach the Mac, and are not behind it forever.
        let later = now.addingTimeInterval(601)
        let pass8 = await runPass(&planner, store: store, mac: mac, at: later)
        XCTAssertEqual(pass8, others.map(\.id) + [sealed.id])
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [sealed.id])
    }

    // MARK: - A Sync That Went Through Counts While Privacy Lock Is On

    func testASyncDuringPrivacyLockLiftsTheAuthSuspensionSoUnlockingSendsAtOnce() throws {
        let item = moment(.whiteboard, minutesAgo: 3)
        var planner = YapVisualUploadPlanner()
        // The Mac refused the token: nothing goes, and no timer runs.
        XCTAssertEqual(planner.record(.unauthorized, for: item, now: now), .stop)
        XCTAssertTrue(planner.isSuspendedForAuth)
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: now), [])

        // Privacy Lock comes on. A sync goes through meanwhile: the Mac took the token.
        // No pass is started under the lock, and the sync is taken in all the same.
        XCTAssertFalse(planner.admit(.afterSync, privacyLockEnabled: true, autoSyncEnabled: true))
        XCTAssertFalse(planner.isSuspendedForAuth)
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: true, now: now), [], "still nothing under the lock")

        // The lock comes off: the photo goes with the pass that follows, not after the
        // next sync.
        XCTAssertTrue(planner.admit(.afterUnlock, privacyLockEnabled: false, autoSyncEnabled: true))
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: now), [item])

        // Without that sync, unlocking alone does not make the token good.
        var refused = YapVisualUploadPlanner()
        refused.record(.unauthorized, for: item, now: now)
        XCTAssertFalse(refused.admit(.afterCapture, privacyLockEnabled: true, autoSyncEnabled: true))
        XCTAssertFalse(refused.admit(.afterEdit, privacyLockEnabled: true, autoSyncEnabled: true))
        XCTAssertFalse(refused.admit(.retry, privacyLockEnabled: true, autoSyncEnabled: true))
        XCTAssertTrue(refused.admit(.afterUnlock, privacyLockEnabled: false, autoSyncEnabled: true))
        XCTAssertTrue(refused.isSuspendedForAuth)
        XCTAssertEqual(refused.batch(from: [item], privacyLockEnabled: false, now: now), [])

        // Automatic sync switched off: a capture, an edit and the lock coming off start
        // nothing. A sync the user asked for does, and so does a retry of a pass under way.
        var manual = YapVisualUploadPlanner()
        for trigger in [YapVisualUploadPlanner.Trigger.afterCapture, .afterEdit, .afterUnlock] {
            XCTAssertFalse(manual.admit(trigger, privacyLockEnabled: false, autoSyncEnabled: false))
        }
        XCTAssertTrue(manual.admit(.afterSync, privacyLockEnabled: false, autoSyncEnabled: false))
        XCTAssertTrue(manual.admit(.retry, privacyLockEnabled: false, autoSyncEnabled: false))

        // The app asks the planner first: no check of Privacy Lock comes before it.
        let sync = try appSource("Yap/Services/YapVisualMediaSync.swift")
        let start = try XCTUnwrap(sync.range(of: "func uploadPendingSoon("))
        let body = sync[start.upperBound...]
        let admitted = try XCTUnwrap(body.range(of: "planner.admit("))
        let firstGuard = try XCTUnwrap(body.range(of: "guard "))
        XCTAssertTrue(firstGuard.lowerBound < admitted.lowerBound)
        XCTAssertEqual(
            body[firstGuard.upperBound..<admitted.upperBound], "planner.admit(",
            "the first thing uploadPendingSoon does is ask the planner"
        )
        XCTAssertTrue(sync.contains("typealias Reason = YapVisualUploadPlanner.Trigger"))
    }

    // MARK: - A Cover an Earlier Build Left a `.dayCover`

    func testALegacyDayCoverThatIsNoLongerTheCoverBecomesAnAmbientPhotoOnLoad() throws {
        let (store, directory, cleanup) = makeStore()
        defer { cleanup() }
        // What an earlier build left behind: a photo taken as a cover whose switch was then
        // turned off, still a `.dayCover`, and marked as sent to the Mac that way.
        let legacy = YapVisualMoment(
            capturedAt: now.addingTimeInterval(-3_600),
            kind: .dayCover,
            useAsDayCover: false,
            syncedToMacAt: now.addingTimeInterval(-3_000),
            calendar: utc
        )
        XCTAssertTrue(legacy.becomesCoverOnMac, "sent as it is, the Mac would make it the cover again")
        // The cover that was chosen in its place, and a whiteboard: both as they should be.
        let cover = moment(.dayCover, minutesAgo: 30, cover: true)
        var sentCover = cover
        sentCover.syncedToMacAt = now.addingTimeInterval(-1_000)
        let board = moment(.whiteboard, minutesAgo: 10, ocr: "Notes")
        store.saveVisualMomentRecords([legacy, sentCover, board])
        let file = directory.appendingPathComponent("yap.shared.visualMoments.v1.json")
        /// The kinds in the file as it is on disk, whatever reads it.
        func kindsOnDisk() throws -> [String] {
            let records = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]
            return try XCTUnwrap(records).compactMap { $0["kind"] as? String }.sorted()
        }
        XCTAssertEqual(try kindsOnDisk(), ["dayCover", "dayCover", "whiteboard"])

        // Read by this build: before anything else sees it, and before the first pass.
        let loaded = store.loadVisualMoments()
        let settled = try XCTUnwrap(loaded.first { $0.id == legacy.id })
        XCTAssertEqual(settled.kind, .ambientPhoto)
        XCTAssertFalse(settled.useAsDayCover)
        XCTAssertFalse(settled.becomesCoverOnMac)
        // The Mac has to hear of it: pending again, as a version it has not seen.
        XCTAssertNil(settled.syncedToMacAt)
        XCTAssertNotEqual(settled.uploadId, legacy.uploadId)
        // The other two are untouched.
        XCTAssertEqual(loaded.first { $0.id == cover.id }, sentCover)
        XCTAssertEqual(loaded.first { $0.id == board.id }, board)

        // The first upload pass sends it as an Ambient photo, and not as a cover.
        let batch = YapVisualUploadPlanner().batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: now)
        XCTAssertEqual(Set(batch.map(\.id)), [legacy.id, board.id])
        let request = try store.mediaUploadRequest(for: settled, jpegData: bytes(8))
        XCTAssertEqual(request.kind, "ambientPhoto")
        XCTAssertFalse(request.useAsDayCover)
        XCTAssertEqual(request.id, settled.uploadId.uuidString)

        // It was written back, so it is settled once: another read, and another process
        // reading the same file, find the same record and nothing to do.
        XCTAssertEqual(try kindsOnDisk(), ["ambientPhoto", "dayCover", "whiteboard"], "only the real cover is one")
        XCTAssertEqual(store.loadVisualMoments(), loaded)
        let other = YapSharedStore(
            customContainerURL: directory,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.b7i.other.\(UUID().uuidString)")!,
            enableDarwinNotifications: false
        )
        XCTAssertEqual(other.loadVisualMoments(), loaded)

        // Settling is the same every time, whoever does it: the new id follows from the old.
        let twice = YapVisualMoment.settlingLegacyCovers([legacy, sentCover, board])
        XCTAssertEqual(twice, YapVisualMoment.settlingLegacyCovers([legacy, sentCover, board]))
        XCTAssertEqual(twice.first { $0.id == legacy.id }, settled)
        XCTAssertEqual(YapVisualMoment.settlingLegacyCovers(twice), twice)
        XCTAssertEqual(YapVisualMoment.settlingLegacyCovers([sentCover, board]), [sentCover, board])
    }

    func testALegacyDayCoverIsSettledWhereTheFileCannotBeWritten() throws {
        let (store, directory, cleanup) = makeStore()
        defer { cleanup() }
        let legacy = YapVisualMoment(
            capturedAt: now.addingTimeInterval(-3_600), kind: .dayCover, useAsDayCover: false, calendar: utc
        )
        store.saveVisualMomentRecords([legacy])
        // Yap Keyboard without Full Access reads the App Group and cannot write to it.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let reader = YapSharedStore(
            customContainerURL: directory,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.b7i.reader.\(UUID().uuidString)")!,
            enableDarwinNotifications: false
        )
        let first = reader.loadVisualMoments()
        XCTAssertEqual(first.map(\.kind), [.ambientPhoto])
        XCTAssertEqual(reader.loadVisualMoments(), first, "the same record every time it is read")
    }

    // MARK: - Packing the Audio Stops at the Deadline

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false

        func set() {
            lock.lock()
            isSet = true
            lock.unlock()
        }

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isSet
        }
    }

    /// Stands in for the encoder: works until it is cancelled, or for five seconds.
    private static func encodeUntilCancelled(started: Flag, sawCancel: Flag, finished: Flag) -> Data? {
        started.set()
        let giveUp = Date().addingTimeInterval(5)
        while Date() < giveUp {
            if Task.isCancelled {
                sawCancel.set()
                finished.set()
                return nil
            }
            usleep(2_000)
        }
        finished.set()
        return Data([1, 2, 3])
    }

    private func wait(for flag: Flag, seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !flag.value, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return flag.value
    }

    func testTheDetachedEncodeIsCancelledWhenTheTaskThatAskedForItIs() async {
        let (started, sawCancel, finished) = (Flag(), Flag(), Flag())
        let parent = Task { () -> Data? in
            await YapComputeAudio.detached {
                Self.encodeUntilCancelled(started: started, sawCancel: sawCancel, finished: finished)
            }
        }
        let didStart = await wait(for: started, seconds: 2)
        XCTAssertTrue(didStart)
        let cancelledAt = Date()
        parent.cancel()
        let value = await parent.value
        XCTAssertNil(value)
        // The work itself was told, and stopped: it did not run on for its five seconds.
        XCTAssertTrue(sawCancel.value)
        XCTAssertTrue(finished.value)
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 2)

        // Left alone, it runs to its end and hands over what it made.
        let whole = await YapComputeAudio.detached { Data([9]) }
        XCTAssertEqual(whole, Data([9]))
        // Cancelled before it began, it does no work at all.
        let ran = Flag()
        let early = Task { () -> Data? in
            await YapComputeAudio.detached {
                ran.set()
                return Data([7])
            }
        }
        early.cancel()
        let nothing = await early.value
        if nothing != nil {
            // The task had already started the work before it was cancelled.
            XCTAssertTrue(ran.value)
        }
    }

    func testTheSharedComputeDeadlineStopsTheEncodeItWasWaitingFor() async throws {
        // What `YapComputeOffloader` does with the encoder it is handed: it waits for it no
        // longer than the time that is left, and cancels it when that time is up.
        let (started, sawCancel, finished) = (Flag(), Flag(), Flag())
        let startedAt = Date()
        let encoded: Data?? = await YapComputeOffloader.within(0.2) {
            await YapComputeAudio.detached {
                Self.encodeUntilCancelled(started: started, sawCancel: sawCancel, finished: finished)
            }
        }
        XCTAssertNil(encoded ?? nil)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2, "the deadline was not waited past")
        XCTAssertTrue(started.value)
        // The detached encoder stopped too, and did not go on working in the background.
        let didFinish = await wait(for: finished, seconds: 2)
        XCTAssertTrue(didFinish)
        XCTAssertTrue(sawCancel.value)

        // The app packs the audio through it, and never with a bare detached task.
        let client = try appSource("Yap/Services/YapMacComputeClient.swift")
        XCTAssertTrue(client.contains("await YapComputeAudio.detached(priority: .userInitiated) {"))
        XCTAssertFalse(client.contains("Task.detached"))
        XCTAssertTrue(client.contains("await Self.encodeOffMainActor(samples16k, as: format)"))
        // The AAC encoder is asked between one second of audio and the next.
        let m4a = try XCTUnwrap(client.range(of: "static func m4a(_ samples: [Float]) -> Data? {"))
        XCTAssertTrue(client[m4a.upperBound...].contains("guard !Task.isCancelled else {"))
    }

    // MARK: - Photos Go to the Primary Sync Mac

    private func pairedState(studio: UUID, book: UUID) -> YapSyncState {
        var state = YapSyncState(deviceId: "iphone-1")
        state.upsertPairedMac(
            YapPairedMac(id: studio, macName: "Mac Studio", lastHost: "studio.local"), makePrimary: true, now: now
        )
        state.upsertPairedMac(
            YapPairedMac(id: book, macName: "MacBook Pro", lastHost: "book.local"), makePrimary: false, now: now
        )
        return state
    }

    func testPhotosUseThePrimarySyncMacsOwnTokenAndAddresses() throws {
        let (studio, book) = (UUID(), UUID())
        var state = pairedState(studio: studio, book: book)
        let tokens = YapInMemoryTokenStore()
        tokens.saveToken("studio-token", for: studio)
        tokens.saveToken("book-token", for: book)
        XCTAssertEqual(state.primaryMac?.id, studio)
        XCTAssertEqual(state.macs.count, 2)

        let away = YapSyncEndpoint(host: "studio.tailnet.ts.net", port: 48_391)
        let access = try XCTUnwrap(state.primaryMacAccess(tokens: tokens, extra: away))
        XCTAssertEqual(access.macID, studio)
        XCTAssertEqual(access.token, "studio-token")
        XCTAssertEqual(access.candidates, state.endpointCandidates(extra: away))
        XCTAssertTrue(access.candidates.contains(YapSyncEndpoint(host: "studio.local")))
        XCTAssertFalse(access.candidates.contains(YapSyncEndpoint(host: "book.local")), "never the compute Mac's")

        // The MacBook is made the primary: its token and its addresses, from then on.
        XCTAssertTrue(state.setPrimarySyncMac(id: book, now: now))
        let switched = try XCTUnwrap(state.primaryMacAccess(tokens: tokens))
        XCTAssertEqual(switched.macID, book)
        XCTAssertEqual(switched.token, "book-token")
        XCTAssertTrue(switched.candidates.contains(YapSyncEndpoint(host: "book.local")))
        XCTAssertFalse(switched.candidates.contains(YapSyncEndpoint(host: "studio.local")))

        // The token an older build kept under one name is not the MacBook's: with its own
        // gone, nothing is sent, and the Mac Studio's is not sent to it in its place.
        tokens.saveToken("legacy-token")
        tokens.deleteToken(for: book)
        XCTAssertNil(state.primaryMacAccess(tokens: tokens))
        XCTAssertNil(state.storedToken(for: try XCTUnwrap(state.primaryMac), in: tokens))

        // Unpaired from the primary: the Mac Studio takes over again, with its own token.
        state.removePairedMac(id: book)
        let successor = try XCTUnwrap(state.primaryMacAccess(tokens: tokens))
        XCTAssertEqual(successor.macID, studio)
        XCTAssertEqual(successor.token, "studio-token")
        // Unpaired from the last one: nothing to send to.
        state.removePairedMac(id: studio)
        XCTAssertFalse(state.isPaired)
        XCTAssertNil(state.primaryMacAccess(tokens: tokens))
    }

    func testAPairingFromAnOlderBuildStillSendsPhotosUnderItsOneToken() throws {
        // One Mac, paired by a build that knew one Mac and kept one token.
        let state = YapSyncState(
            deviceId: "iphone-1",
            endpoint: YapSyncEndpoint(host: "studio.local"),
            macName: "Mac Studio",
            isPaired: true
        )
        let tokens = YapInMemoryTokenStore()
        tokens.saveToken("legacy-token")
        let access = try XCTUnwrap(state.primaryMacAccess(tokens: tokens))
        XCTAssertEqual(access.macID, state.migratedMacID)
        XCTAssertEqual(access.token, "legacy-token")
        XCTAssertEqual(access.candidates, [YapSyncEndpoint(host: "studio.local")])
        // Its own slot wins once it has one.
        tokens.saveToken("own-token", for: state.migratedMacID)
        XCTAssertEqual(state.primaryMacAccess(tokens: tokens)?.token, "own-token")
        XCTAssertNil(YapSyncState(deviceId: "iphone-1").primaryMacAccess(tokens: tokens))
    }

    func testThePairingGenerationFollowsThePrimarySyncMac() async throws {
        let (store, _, cleanup) = makeStore()
        defer { cleanup() }
        let (studio, book) = (UUID(), UUID())
        let item = moment(.whiteboard, minutesAgo: 3, ocr: "Roadmap")
        store.addVisualMoment(item, jpegData: bytes(8))
        var planner = YapVisualUploadPlanner()

        // The first pairing: nothing was sent anywhere yet, so nothing is dropped.
        XCTAssertFalse(planner.primaryMacChanged(from: nil, to: studio))
        XCTAssertEqual(planner.pairingGeneration, 0)
        XCTAssertFalse(planner.primaryMacChanged(from: studio, to: studio))
        XCTAssertEqual(planner.pairingGeneration, 0)

        // The photo is on its way to the Mac Studio when the user unpairs it. With the
        // MacBook paired as well, Yap stays paired: the MacBook is the primary now.
        let underway = planner.pairingGeneration
        let pending = try XCTUnwrap(store.pendingVisualMoments().first)
        XCTAssertTrue(planner.primaryMacChanged(from: studio, to: book))
        XCTAssertEqual(planner.pairingGeneration, underway + 1)
        store.resetVisualMomentSync()

        // The Mac Studio's answer arrives. It is no longer the primary: the answer is
        // dropped, and the photo still has to go to the MacBook, which has none of it.
        let late = YapMediaUploadResult(.saved, receipt: YapMediaReceipt(attachedTo: "meeting"))
        XCTAssertNil(planner.settle(late, for: pending, startedUnder: underway, in: store, now: now))
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])
        XCTAssertNil(store.loadVisualMoments().first?.macReceipt)

        // What the planner knew of the last Mac is gone with it: a vault that was locked
        // there, a photo it refused, a token it would not take.
        var worn = YapVisualUploadPlanner()
        worn.record(.vaultLocked, for: moment(.ambientPhoto, minutesAgo: 9), now: now)
        worn.record(.rejected(reason: "http_413"), for: item, now: now)
        worn.record(.unauthorized, for: item, now: now)
        XCTAssertTrue(worn.primaryMacChanged(from: studio, to: book))
        XCTAssertNil(worn.vaultPausedUntil)
        XCTAssertFalse(worn.isSuspendedForAuth)
        XCTAssertEqual(worn.batch(from: [item], privacyLockEnabled: false, now: now), [item])

        // It goes to the MacBook under the MacBook's token.
        let mac = MediaMac.keepingEverything()
        let pass9 = await runPass(&planner, store: store, mac: mac, at: now, token: "book-token")
        XCTAssertEqual(pass9, [item.id])
        XCTAssertEqual(mac.authorizations, ["Bearer book-token"])
        XCTAssertEqual(store.pendingVisualMoments(), [])

        // The last Mac unpaired: everything is pending for whichever comes next.
        XCTAssertTrue(planner.primaryMacChanged(from: book, to: nil))
        XCTAssertEqual(planner.pairingGeneration, underway + 2)
        // Paired again after the token was refused: photos go as before.
        var refused = YapVisualUploadPlanner()
        refused.record(.unauthorized, for: item, now: now)
        XCTAssertFalse(refused.primaryMacChanged(from: nil, to: studio))
        XCTAssertFalse(refused.isSuspendedForAuth)
    }

    // MARK: - A Dictation a Paired Mac Processed Says So

    func testADynamicIslandDictationAPairedMacProcessedSaysWhichMac() {
        let text = "Ship the integrated build on Friday."
        let studio = YapProcessedBy.mac(
            name: "Mac Studio", asrModel: "Parakeet TDT v3", llmModel: "Gemma 4 E2B (MLX)", polishApplied: true
        )
        XCTAssertEqual(studio, "Mac Studio · Gemma 4 E2B")

        // Copied, nothing pasted anywhere: the title says where the words are, and the
        // line under it which Mac did the work.
        let copied = YapDictationCompletion(outcome: nil, text: text).processed(by: studio)
        XCTAssertEqual(copied.kind, .copied)
        XCTAssertEqual(copied.title, "Copied to Clipboard · 6 words")
        XCTAssertEqual(copied.detail, "Processed on Mac Studio · saved to Yap history")
        XCTAssertEqual(copied.processedOn, "Mac Studio")
        XCTAssertTrue(copied.isSuccess)
        // The banner that opens the Dynamic Island (`AlertConfiguration`).
        let alert = YapLiveActivityAlert(completion: copied)
        XCTAssertEqual(alert.title, "Copied to Clipboard")
        XCTAssertEqual(alert.body, "Processed on Mac Studio · 6 words")

        // Processed on one Mac and pasted on another: both are named, each where it is.
        let pasted = YapDictationCompletion(outcome: .pasted(appName: "Notes", macName: "MacBook Pro"), text: text)
            .processed(by: studio)
        XCTAssertEqual(pasted.kind, .pastedOnMac)
        XCTAssertEqual(pasted.macName, "MacBook Pro")
        XCTAssertEqual(pasted.processedOn, "Mac Studio")
        XCTAssertEqual(pasted.detail, "Processed on Mac Studio · 6 words")
        let pastedAlert = YapLiveActivityAlert(completion: pasted)
        XCTAssertEqual(pastedAlert.title, "Pasted on MacBook Pro")
        XCTAssertEqual(pastedAlert.body, "Processed on Mac Studio · also copied")

        // Typed in by Yap Keyboard.
        let typed = YapDictationCompletion.insertedInKeyboard(text: text).processed(by: studio)
        XCTAssertEqual(typed.detail, "Processed on Mac Studio · 6 words")
        XCTAssertEqual(YapLiveActivityAlert(completion: typed).body, "Processed on Mac Studio · 6 words")

        // This iPhone did the work (no Mac wanted, or none answered in time and Parakeet
        // or Apple Speech took over): the result is what it always was.
        let plain = YapDictationCompletion(outcome: nil, text: text)
        for local in [YapProcessedBy.onDevice(engine: .parakeetLocal), YapProcessedBy.onDevice(engine: .appleOnDevice)] {
            XCTAssertEqual(plain.processed(by: local), plain)
        }
        XCTAssertEqual(plain.processed(by: nil), plain)
        XCTAssertEqual(plain.processed(by: "  "), plain)
        XCTAssertNil(plain.processedOn)
        XCTAssertEqual(YapLiveActivityAlert(completion: plain).body, "Last note copied · 6 words")
        // A result without words says nothing about a Mac.
        XCTAssertEqual(YapDictationCompletion.nothingHeard.processed(by: studio), .nothingHeard)
        XCTAssertEqual(YapDictationCompletion.timedOut.processed(by: studio), .timedOut)
        XCTAssertEqual(
            YapDictationCompletion.meetingSaved(turnCount: 4, duration: 90).processed(by: studio),
            .meetingSaved(turnCount: 4, duration: 90)
        )
    }

    func testPrivacyLockAndThePayloadLimitKeepTheMacsNameOutOfTheResult() throws {
        let text = "Ship the integrated build on Friday."
        let studio = "Raj's Mac Studio · Gemma 4 E2B"
        let copied = YapDictationCompletion(outcome: nil, text: text).processed(by: studio)

        // Under Privacy Lock: that it was copied, and nothing about where it was processed.
        let locked = copied.redactedForPrivacyLock()
        XCTAssertNil(locked.processedOn)
        XCTAssertEqual(locked.title, "Copied")
        XCTAssertFalse(locked.detail.contains("Raj"))
        let lockedAlert = YapLiveActivityAlert(completion: copied, privacyLockEnabled: true)
        XCTAssertEqual(lockedAlert.title, "Copied")
        XCTAssertFalse(lockedAlert.body.contains("Raj"))
        XCTAssertFalse(lockedAlert.body.contains("Processed"))

        // A name of any length is held to a size, and dropped with the other names.
        let long = String(repeating: "Studio ", count: 80)
        let fitted = YapDictationCompletion(outcome: nil, text: text).processed(by: long).fittedToPayload()
        XCTAssertLessThanOrEqual(try XCTUnwrap(fitted.processedOn).utf8.count, YapLiveActivityPayload.maximumNameBytes)
        XCTAssertLessThanOrEqual(fitted.detail.utf8.count, YapLiveActivityPayload.maximumDetailBytes)
        XCTAssertNil(copied.fittedToPayload(keepsNames: false).processedOn)
        let longAlert = YapLiveActivityAlert(completion: YapDictationCompletion(outcome: nil, text: text).processed(by: long))
        XCTAssertLessThanOrEqual(longAlert.body.utf8.count, YapLiveActivityPayload.maximumDetailBytes)

        // It goes through ActivityKit's coding as it is, and a result saved without it
        // (by the widget extension of an earlier build) still reads.
        let coded = try JSONDecoder().decode(YapDictationCompletion.self, from: JSONEncoder().encode(copied))
        XCTAssertEqual(coded, copied)
        let older = #"{"kind":"copied","title":"Copied to Clipboard · 6 words","detail":"Saved to Yap history","wordCount":6}"#
        XCTAssertNil(try JSONDecoder().decode(YapDictationCompletion.self, from: Data(older.utf8)).processedOn)
    }

    func testARecordFirstDictationIsOfferedToAPairedMacInsideTheSharedDeadline() throws {
        // A dictation from the Dynamic Island finishes inside an App Intent, which has
        // twelve seconds for everything. The Macs get half; this iPhone keeps the rest.
        XCTAssertEqual(YapComputeTiming.deadline(inBackground: true), 6)
        XCTAssertEqual(YapComputeTiming.deadline(inBackground: false), 12)
        XCTAssertEqual(YapIslandDictationTiming.finishSafetyCap, 12)
        XCTAssertLessThan(YapComputeTiming.backgroundDeadline, YapIslandDictationTiming.finishSafetyCap)

        let speech = try appSource("Yap/Services/YapSpeechService.swift")
        // Whatever recorded it (record first or live), the audio is offered to a Mac before
        // any model runs here, and the on-device end is what happens when none takes it.
        let stop = try XCTUnwrap(speech.range(of: "func stopDictation(reason: YapCaptureStopReason = .user) {"))
        let onDevice = try XCTUnwrap(speech.range(of: "private func readOnDevice("))
        let stopping = speech[stop.upperBound..<onDevice.lowerBound]
        XCTAssertTrue(stopping.contains("offerToPairedMac(id: id, samples: mode == .idle ? [] : samples) {"))
        XCTAssertTrue(stopping.contains("await self.readOnDevice(id: id, mode: mode, samples: samples, dictation: dictation)"))
        // What was recorded is counted before the Mac is asked, so the saved length is the
        // recording's and not the recording plus the Mac's time.
        let counted = try XCTUnwrap(stopping.range(of: "capturedSamples: samples.count"))
        let offered = try XCTUnwrap(stopping.range(of: "offerToPairedMac(id: id, samples: mode == .idle"))
        XCTAssertTrue(counted.lowerBound < offered.lowerBound)
        // Short of time: in the background, or inside the intent.
        XCTAssertTrue(speech.contains("insideIntent: compute.finishesInsideIntent(),"))
        XCTAssertTrue(speech.contains("inBackground: UIApplication.shared.applicationState != .active,"))
        XCTAssertTrue(speech.contains("case .runOnDevice:\n            return nil"))
        // Yap Keyboard's alone is read by both, and only where this iPhone may read it at all.
        XCTAssertTrue(speech.contains("hedgeAfter: isForKeyboard && fallsBack ? YapComputeTiming.hedgeDelay : nil,"))

        let bridge = try appSource("Yap/Services/YapDictationBridge.swift")
        // The Dynamic Island's dictation is one that finishes inside its intent.
        XCTAssertTrue(bridge.contains("return context.isIsland || context.source == .actionButton"))
        // What a Mac made of it is delivered with the length that was recorded and the
        // Mac's name, and the result the Dynamic Island opens on carries that name.
        XCTAssertTrue(bridge.contains("recordedSeconds: recordedSeconds,\n            processedBy: remote.processedBy"))
        XCTAssertEqual(bridge.components(separatedBy: ".processed(by: processedBy)").count - 1, 3)
        XCTAssertTrue(bridge.contains("let processedBy = item.processedBy"))
    }

    // MARK: - A Photo's Voice Caption Stays on This iPhone

    func testAVoiceCaptionIsReadOnThisIPhoneAndNeverOfferedToAPairedMac() throws {
        // A caption is recorded with the speech service a dictation uses, and a dictation's
        // audio goes to a paired Mac first when Settings → Compute asks for one. A caption
        // must not: nothing of a photo leaves this iPhone while Privacy Lock is on, and what
        // is said about one is part of it.
        let service = try appSource("Yap/Services/YapVisualCaptureService.swift")
        let start = try XCTUnwrap(service.range(of: "func toggleVoiceCaption(for moment: YapVisualMoment) {"))
        let end = try XCTUnwrap(service.range(of: "func finishVoiceCaption() {"))
        let caption = service[start.upperBound..<end.lowerBound]
        XCTAssertTrue(caption.contains("app.speechService.startDictation("))
        XCTAssertTrue(caption.contains("usesPairedMac: false,"))
        // It takes the text and nothing else of what a dictation hands over.
        XCTAssertTrue(caption.contains("onComplete: { [weak self] rawText, _, _ in"))

        let speech = try appSource("Yap/Services/YapSpeechService.swift")
        // Offered by default, which is every dictation; refused before anything else is
        // looked at, and the Mac is not even warmed up for it.
        XCTAssertTrue(speech.contains("usesPairedMac: Bool = true,"))
        let offer = try XCTUnwrap(speech.range(of: "private func offerToPairedMac("))
        let offering = speech[offer.upperBound...]
        let firstGuard = try XCTUnwrap(offering.range(of: "guard "))
        XCTAssertTrue(offering[firstGuard.upperBound...].hasPrefix("active?.usesPairedMac != false,"))
        XCTAssertTrue(speech.contains("if usesPairedMac {\n            pairedMacCompute?.prewarm()\n        }"))
        // The app's own dictations do not ask for it to be switched off, but for those into a note and Murmurs.
        let bridge = try appSource("Yap/Services/YapDictationBridge.swift")
        XCTAssertEqual(bridge.components(separatedBy: "usesPairedMac").count - 1, 1)
        XCTAssertTrue(bridge.contains("usesPairedMac: !isForNote && onMurmur == nil,"))
    }
}
