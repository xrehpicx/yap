import CryptoKit
import Foundation
import XCTest
@testable import YapCore

/// The camera's two surfaces and what comes after the shutter: the page, the hold, the blocks,
/// the lock, what was said, and what is sent to the keyboard.
final class YapVisualCaptureSurfacesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_766_400_000)
    private var folder: URL!
    private var store: YapSharedStore!

    private struct Keys: YapMomentKeyStoring {
        var stored: SymmetricKey? = SymmetricKey(size: .bits256)
        func key(creating: Bool) -> SymmetricKey? { stored }
    }
    private let keys = Keys()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-surfaces-\(UUID().uuidString)")
        store = YapSharedStore(
            customContainerURL: folder.appendingPathComponent("YapShared"),
            customDefaults: try XCTUnwrap(UserDefaults(suiteName: "yap-surfaces-\(UUID().uuidString)")),
            enableDarwinNotifications: false
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private var files: Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.visualMomentsDirectory.path)) ?? []
        return Set(names)
    }

    private func bytes(_ name: String) throws -> Data {
        try Data(contentsOf: store.visualMomentsDirectory.appendingPathComponent(name))
    }

    private func moment(_ kind: YapVisualMomentKind = .whiteboard, caption: String? = nil, text: String? = nil) -> YapVisualMoment {
        YapVisualMoment(capturedAt: now, kind: kind, caption: caption, ocrText: text)
    }

    private func open(_ id: UUID) -> YapMomentAccess {
        var access = YapMomentAccess()
        access.grant(id)
        return access
    }

    // MARK: - To the Keyboard

    func testAChipIsLeftForTheKeyboardAndIsReadBackAsItWas() throws {
        let chip = try XCTUnwrap(YapIncomingChipPayload(text: "  Ship beta Friday\n", source: .liveScan, createdAt: now))
        XCTAssertEqual(chip.text, "Ship beta Friday")
        XCTAssertEqual(chip.kind, .text)
        XCTAssertTrue(store.offerIncomingChip(chip))
        XCTAssertEqual(store.incomingChip(now: now), chip)
        // Another store on the same folder is what the keyboard has.
        let keyboard = YapSharedStore(
            customContainerURL: store.containerURL, customDefaults: UserDefaults(suiteName: UUID().uuidString),
            enableDarwinNotifications: false
        )
        XCTAssertEqual(keyboard.incomingChip(now: now.addingTimeInterval(60)), chip)
        XCTAssertEqual(YapIncomingChipPayload.confirmation, "Ready on your keyboard")
    }

    func testAChipGoesAfterItsTimeOnceUsedAndWhenAnotherComes() throws {
        let first = try XCTUnwrap(YapIncomingChipPayload(text: "one", source: .photo, createdAt: now))
        let second = try XCTUnwrap(YapIncomingChipPayload(text: "two", source: .photo, createdAt: now))
        store.offerIncomingChip(first)
        XCTAssertNotNil(store.incomingChip(now: now.addingTimeInterval(YapIncomingChipPayload.lifetime - 1)))
        XCTAssertNil(store.incomingChip(now: now.addingTimeInterval(YapIncomingChipPayload.lifetime)))
        XCTAssertNil(store.incomingChip(now: now.addingTimeInterval(-3_600)), "from another clock")

        store.offerIncomingChip(second)
        // The keyboard is done with the first, which is not the one there any more.
        store.clearIncomingChip(id: first.id)
        XCTAssertEqual(store.incomingChip(now: now)?.text, "two")
        store.clearIncomingChip(id: second.id)
        XCTAssertNil(store.incomingChip(now: now))
        let left = try Data(contentsOf: store.containerURL.appendingPathComponent(YapSharedStore.incomingChipFilename))
        XCTAssertTrue(left.isEmpty, "nothing of the text stays in the file")
    }

    func testAChipCarriesNothingAKeyboardMustNotType() throws {
        XCTAssertNil(YapIncomingChipPayload(text: " \n\u{7}", source: .liveScan))
        let odd = try XCTUnwrap(YapIncomingChipPayload(text: "a\u{202E}b\u{0}c\r\nd\u{FEFF}", source: .liveScan))
        XCTAssertEqual(odd.text, "abc\nd")
        let long = try XCTUnwrap(YapIncomingChipPayload(text: String(repeating: "x", count: 9_000), source: .photo))
        XCTAssertEqual(long.text.count, YapIncomingChipPayload.maxCharacters)
        // Cleaned again when it is read, and a kind or a source from a newer build is no loss.
        let raw = #"{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","text":"x‮y","kind":"hologram","source":"dream","createdAt":0}"#
        let read = try JSONDecoder().decode(YapIncomingChipPayload.self, from: Data(raw.utf8))
        XCTAssertEqual(read.text, "xy")
        XCTAssertEqual(read.kind, .text)
        XCTAssertEqual(read.source, .photo)
        XCTAssertThrowsError(try JSONDecoder().decode(
            YapIncomingChipPayload.self, from: Data(raw.replacingOccurrences(of: #"x‮y"#, with: " ").utf8)
        ))
    }

    func testScannedTextIsWhatItIsOnlyWhenThatIsAllOfIt() throws {
        XCTAssertEqual(YapScannedText.action(for: "https://yap-dictate.com/beta")?.url?.host, "yap-dictate.com")
        XCTAssertEqual(YapScannedText.kind(of: "https://yap-dictate.com/beta"), .link)
        XCTAssertEqual(YapScannedText.kind(of: "+1 (415) 555-0132"), .phone)
        XCTAssertEqual(YapScannedText.action(for: "+1 (415) 555-0132"), .call(try XCTUnwrap(URL(string: "tel:+14155550132"))))
        XCTAssertEqual(YapScannedText.kind(of: "maya@example.com"), .email)
        XCTAssertNil(YapScannedText.action(for: "See https://yap-dictate.com for more"))
        XCTAssertEqual(YapScannedText.kind(of: "TOTAL $42.10"), .amount)
        XCTAssertEqual(YapScannedText.kind(of: "1.299,00 €"), .amount)
        XCTAssertEqual(YapScannedText.kind(of: "Room 42"), .text)
        // A code can hold any scheme there is, and only the web's is opened.
        for scheme in ["javascript:alert(1)", "yap://settings", "file:///etc/hosts", "WIFI:S:Home;P:secret;;"] {
            XCTAssertNil(YapScannedText.action(for: scheme), scheme)
            XCTAssertEqual(YapScannedText.kind(of: scheme, isBarcode: true), .code)
        }
    }

    // MARK: - The Page

    private func quad(_ points: [(Double, Double)]) throws -> YapPageQuad {
        try XCTUnwrap(YapPageQuad(anyOrder: points.map { YapPagePoint(x: $0.0, y: $0.1) }))
    }

    func testCornersInAnyOrderComeOutClockwiseFromTheTopLeft() throws {
        let points = [(0.1, 0.2), (0.9, 0.15), (0.85, 0.8), (0.12, 0.9)]
        let expected = try quad(points)
        XCTAssertEqual(expected.topLeft, YapPagePoint(x: 0.1, y: 0.2))
        XCTAssertEqual(expected.topRight, YapPagePoint(x: 0.9, y: 0.15))
        XCTAssertEqual(expected.bottomRight, YapPagePoint(x: 0.85, y: 0.8))
        XCTAssertEqual(expected.bottomLeft, YapPagePoint(x: 0.12, y: 0.9))
        XCTAssertEqual(try quad([points[2], points[0], points[3], points[1]]), expected)
        XCTAssertNil(YapPageQuad(anyOrder: [YapPagePoint(x: 0, y: 0)]))
    }

    func testOnlyAPageIsAPage() throws {
        let page = try quad([(0.1, 0.2), (0.9, 0.15), (0.85, 0.8), (0.12, 0.9)])
        XCTAssertTrue(page.isPlausiblePage(imageWidth: 1_600, imageHeight: 1_200))
        XCTAssertFalse(YapPageQuad.full.isPlausiblePage(imageWidth: 1_600, imageHeight: 1_200), "the picture's own edge")
        XCTAssertFalse(try quad([(0.4, 0.4), (0.6, 0.4), (0.6, 0.6), (0.4, 0.6)]).isPlausiblePage(imageWidth: 1, imageHeight: 1), "too small")
        let folded = YapPageQuad(topLeft: page.topLeft, topRight: page.bottomRight, bottomRight: page.topRight, bottomLeft: page.bottomLeft)
        XCTAssertFalse(folded.isConvex)
        XCTAssertFalse(folded.isPlausiblePage(imageWidth: 1, imageHeight: 1))
        XCTAssertFalse(try quad([(0.0, 0.0), (0.9, 0.45), (1.0, 0.6), (0.05, 0.3)]).isPlausiblePage(imageWidth: 1, imageHeight: 1), "from its edge")
        XCTAssertFalse(page.isPlausiblePage(imageWidth: 0, imageHeight: 10))
    }

    func testAPageCountsOnceItHasHeldStillAndNotForOneBadFrame() throws {
        let page = try quad([(0.1, 0.2), (0.9, 0.2), (0.9, 0.8), (0.1, 0.8)])
        func moved(_ by: Double) throws -> YapPageQuad {
            try quad([(0.1 + by, 0.2), (0.9 + by, 0.2), (0.9 + by, 0.8), (0.1 + by, 0.8)])
        }
        var stability = YapPageStability()
        XCTAssertNil(stability.see(page, at: 0))
        XCTAssertNil(stability.see(try moved(0.01), at: 0.2))
        XCTAssertNil(stability.see(page, at: 0.4), "not long enough")
        let settled = try XCTUnwrap(stability.see(try moved(0.01), at: 0.6))
        XCTAssertLessThan(settled.drift(from: page), 0.011, "smoothed")
        // One frame without it changes nothing. Half a second does.
        XCTAssertNotNil(stability.see(nil, at: 0.8))
        XCTAssertNotNil(stability.see(page, at: 1.0))
        XCTAssertNotNil(stability.see(nil, at: 1.3))
        XCTAssertNil(stability.see(nil, at: 1.6))
        // Another page starts over, and one that keeps jumping never settles.
        for step in 0..<20 {
            XCTAssertNil(stability.see(try moved(step.isMultiple(of: 2) ? 0 : 0.08), at: 2 + Double(step) * 0.2))
        }
    }

    func testAPageIsLaidFlatCornerToCorner() throws {
        let page = try quad([(0.12, 0.2), (0.9, 0.1), (0.84, 0.86), (0.14, 0.93)])
        let flat = try XCTUnwrap(YapPagePerspective(to: page))
        for (from, to) in [((0.0, 0.0), page.topLeft), ((1.0, 0.0), page.topRight), ((1.0, 1.0), page.bottomRight), ((0.0, 1.0), page.bottomLeft)] {
            XCTAssertLessThan(flat.point(YapPagePoint(x: from.0, y: from.1)).distance(to: to), 1e-9)
        }
        // The middle of the page is where its diagonals cross, whatever the angle it is seen at.
        let middle = flat.point(YapPagePoint(x: 0.5, y: 0.5))
        func side(_ a: YapPagePoint, _ b: YapPagePoint) -> Double { (b.x - a.x) * (middle.y - a.y) - (b.y - a.y) * (middle.x - a.x) }
        XCTAssertEqual(side(page.topLeft, page.bottomRight), 0, accuracy: 1e-9)
        XCTAssertEqual(side(page.topRight, page.bottomLeft), 0, accuracy: 1e-9)

        let size = try quad([(0.25, 0.25), (0.75, 0.25), (0.75, 0.5), (0.25, 0.5)]).flattenedSize(imageWidth: 4_000, imageHeight: 3_000)
        XCTAssertEqual(size.width, 2_000)
        XCTAssertEqual(size.height, 750)
        let line = YapPagePoint(x: 0.5, y: 0.5)
        XCTAssertNil(YapPagePerspective(to: YapPageQuad(topLeft: line, topRight: line, bottomRight: line, bottomLeft: line)))
    }

    func testAPageSaysWhatItIsByItsShape() {
        XCTAssertEqual(YapCaptureKindPolicy.kind(pageAspect: 16.0 / 9, ordinary: .ambientPhoto), .slide)
        XCTAssertEqual(YapCaptureKindPolicy.kind(pageAspect: 1.4, ordinary: .ambientPhoto), .whiteboard)
        XCTAssertEqual(YapCaptureKindPolicy.kind(pageAspect: 0.71, ordinary: .ambientPhoto), .ambientPhoto)
        XCTAssertEqual(YapCaptureKindPolicy.kind(pageAspect: nil, ordinary: .whiteboard), .whiteboard)
    }

    func testBothPicturesOfAPageAreKeptAndEitherCanBeTheMoment() throws {
        var board = moment(text: "Plan")
        let other = YapVisualMoment.imageFilename(for: UUID())
        board.page = YapVisualPage(quad: .full, otherFilename: other)
        XCTAssertTrue(store.addVisualMoment(board, jpegData: Data("flat".utf8), otherJPEG: Data("whole".utf8)))
        XCTAssertEqual(files, [board.imageFilename, other])
        store.markVisualMomentSynced(board, at: now)

        let original = try XCTUnwrap(store.setVisualMomentFlattened(id: board.id, false))
        XCTAssertEqual(store.visualMomentImageData(for: original), Data("whole".utf8))
        XCTAssertNotEqual(original.imageFilename, board.imageFilename, "whoever drew it by name draws it anew")
        XCTAssertFalse(original.isSyncedToMac)
        XCTAssertNotEqual(original.uploadId, board.uploadId)
        XCTAssertNil(store.setVisualMomentFlattened(id: board.id, false), "it is already")
        let flat = try XCTUnwrap(store.setVisualMomentFlattened(id: board.id, true))
        XCTAssertEqual(store.visualMomentImageData(for: flat), Data("flat".utf8))
        // Neither is swept away with what no record names, and both go with the moment.
        store.pruneVisualMoments()
        XCTAssertEqual(files.count, 2)
        store.deleteVisualMoment(id: board.id)
        XCTAssertEqual(files, [])
        // Without its other picture there is no page to choose.
        XCTAssertTrue(store.addVisualMoment(board, jpegData: Data("flat".utf8)))
        XCTAssertNil(store.loadVisualMoments().first?.page)
    }

    // MARK: - After the Shutter

    func testNothingIsSentWhileThePillIsUp() {
        let held = moment(), free = moment(), beingTakenBack = moment()
        var hold = YapCaptureHold()
        hold.hold(held.id, for: YapCaptureUndo.savedDuration, now: now)
        func sendable(at seconds: TimeInterval) -> [UUID] {
            hold.sendable([held, free, beingTakenBack], waitingRemovals: [beingTakenBack.id], now: now.addingTimeInterval(seconds)).map(\.id)
        }
        XCTAssertEqual(sendable(at: 0), [free.id])
        XCTAssertEqual(sendable(at: YapCaptureUndo.savedDuration), [free.id], "not in the instant the pill goes")
        // The pill never said it was gone: the photo is not kept from the Mac for good.
        XCTAssertEqual(sendable(at: YapCaptureUndo.savedDuration + YapCaptureHold.slack), [held.id, free.id])

        XCTAssertTrue(hold.release(held.id))
        XCTAssertFalse(hold.release(held.id), "sent off once")
        XCTAssertEqual(sendable(at: 0), [held.id, free.id])
        hold.hold(held.id, for: 4, now: now)
        hold.hold(free.id, for: 4, now: now)
        XCTAssertEqual(hold.releaseAll(), [held.id, free.id])
        XCTAssertTrue(hold.isEmpty)
        XCTAssertGreaterThanOrEqual(YapCaptureUndo.uploadDelay, YapCaptureUndo.savedDuration)
    }

    func testUndoAndLockWhileThePillIsUpLeaveNothingToTakeBack() throws {
        let photo = moment(text: "Budget")
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        // Not sent: neither undoing nor locking it asks the Mac for anything.
        XCTAssertFalse(YapVisualMediaRemoval.macMayHave(photo, wasSent: false))
        XCTAssertNotNil(store.lockVisualMoment(id: photo.id, keys: keys))
        XCTAssertEqual(store.pendingVisualMoments(), [], "and from then on it is not sent at all")
    }

    func testATapIsAPhotoAndAHoldIsAClip() {
        var press = YapShutterPress()
        press.began(at: 10)
        XCTAssertNil(press.held(at: 10.1))
        XCTAssertNil(press.moved(up: 200), "nothing to lock yet")
        XCTAssertEqual(press.ended(), .takePhoto)
        XCTAssertNil(press.ended())

        press.began(at: 20)
        XCTAssertEqual(press.held(at: 20 + YapShutterPress.holdDelay), .startClip)
        XCTAssertNil(press.held(at: 21), "once")
        XCTAssertTrue(press.isRecording)
        XCTAssertEqual(press.ended(), .stopClip)
        XCTAssertFalse(press.isRecording)
    }

    func testSlidingUpLocksTheClipAndTheNextTapEndsIt() {
        var press = YapShutterPress()
        press.began(at: 0)
        _ = press.held(at: 1)
        XCTAssertNil(press.moved(up: YapShutterPress.lockDistance - 1))
        XCTAssertEqual(press.moved(up: YapShutterPress.lockDistance), .lockClip)
        XCTAssertNil(press.ended(), "the finger that locked it")
        XCTAssertTrue(press.isLocked)
        press.began(at: 5)
        XCTAssertNil(press.held(at: 9), "a long press ends it like a short one")
        XCTAssertEqual(press.ended(), .stopClip)

        // For VoiceOver, hands-free from the start.
        XCTAssertEqual(press.startLocked(), .startClip)
        XCTAssertNil(press.startLocked())
        press.clipEnded()
        press.began(at: 20)
        XCTAssertEqual(press.ended(), .takePhoto, "the clip ended by itself, and the shutter is a shutter again")
    }

    func testAPressThatIsTakenAwayTakesNothingAndKeepsTheClip() {
        var press = YapShutterPress()
        press.began(at: 0)
        XCTAssertNil(press.cancelled())
        XCTAssertNil(press.ended())
        press.began(at: 1)
        _ = press.held(at: 2)
        XCTAssertEqual(press.cancelled(), .stopClip)
        _ = press.startLocked()
        press.began(at: 5)
        XCTAssertNil(press.cancelled())
        XCTAssertTrue(press.isLocked, "a sheet over the camera does not end a locked clip")
    }

    func testAClipIsSilentUnlessAskedAndAlwaysDuringAMeeting() {
        func sound(_ wants: Bool, meeting: Bool = false, inUse: Bool = false, denied: Bool = false) -> YapClipSound {
            YapClipSound(wantsSound: wants, isMeetingActive: meeting, isMicrophoneInUse: inUse, isMicrophoneDenied: denied)
        }
        XCTAssertEqual(sound(false).track, .pictureOnly(.chosen))
        XCTAssertEqual(sound(false).title, "Silent")
        XCTAssertTrue(sound(false).canToggle)
        XCTAssertEqual(sound(true).track, .sound)
        for wants in [false, true] {
            let meeting = sound(wants, meeting: true, inUse: true)
            XCTAssertEqual(meeting.track, .pictureOnly(.recorderHasMicrophone))
            XCTAssertEqual(meeting.label, "Silent · meeting keeps recording")
            XCTAssertFalse(meeting.canToggle)
            XCTAssertFalse(sound(wants, inUse: true).hasSound)
        }
        XCTAssertEqual(sound(true, denied: true).track, .pictureOnly(.microphoneDenied))
        XCTAssertTrue(sound(false, denied: true).canToggle)
    }

    func testTheSurfacesAndTheirLinks() throws {
        func surface(_ link: String) throws -> YapCameraSurface? { YapCameraSurface(link: try XCTUnwrap(URL(string: link))) }
        XCTAssertEqual(try surface("yap://camera"), .capture)
        XCTAssertEqual(try surface("yap://camera/scan"), .scan)
        XCTAssertEqual(try surface("yap://camera?surface=Scan"), .scan)
        XCTAssertEqual(try surface("yap://camera/other"), .capture)
        XCTAssertNil(try surface("yap://ambient"))
        XCTAssertNil(try surface("https://camera/scan"))
        XCTAssertEqual(YapCameraSurface.capture.after(swipe: -80), .scan)
        XCTAssertEqual(YapCameraSurface.scan.after(swipe: 80), .capture)
        XCTAssertEqual(YapCameraSurface.capture.after(swipe: 80), .capture)
        XCTAssertEqual(YapCameraSurface.scan.after(swipe: 10), .scan)
    }

    @MainActor
    func testARequestForScanIsKeptForTheApp() {
        let requests = YapCameraLaunchRequests()
        requests.open(.scan)
        var opened: [YapCameraSurface] = []
        requests.install { opened.append(requests.requestedSurface) }
        requests.open()
        XCTAssertEqual(opened, [.scan, .capture])
    }

    // MARK: - The Locked Camera's Clips

    func testALockedClipIsNamedLikeAPhotoAndHalfAClipIsNot() throws {
        let file = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: now, meetingId: UUID(), isClip: true)
        XCTAssertTrue(file.fileName.hasSuffix(".mov"))
        XCTAssertEqual(YapLockedCaptureFile(fileName: file.fileName), file)
        XCTAssertNil(YapLockedCaptureFile(fileName: YapLockedCaptureFile.unfinishedClipName()))
        XCTAssertFalse(try XCTUnwrap(YapLockedCaptureFile(fileName: YapLockedCaptureFile(kind: .slide).fileName)).isClip)
    }

    @MainActor
    func testALockedClipGoesItsOwnWayInAndKeepsItsFolderUntilItIsIn() async {
        let photo = YapLockedCaptureFile(kind: .whiteboard, capturedAt: now)
        let clip = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: now.addingTimeInterval(1), isClip: true)
        var onDisk = [photo.fileName, clip.fileName]
        var photos: [UUID] = [], clips: [UUID] = [], handedBack = 0
        let intake = YapLockedCaptureIntake(
            listing: { _ in onDisk },
            take: { _, file in photos.append(file.id); return true },
            remove: { url in onDisk.removeAll { $0 == url.lastPathComponent } },
            handBack: { _ in handedBack += 1 }
        )
        let before = YapLockedCaptureIntake.takeClip
        defer { YapLockedCaptureIntake.takeClip = before }
        YapLockedCaptureIntake.takeClip = nil
        await intake.importSession(at: folder)
        XCTAssertEqual(photos, [photo.id], "a clip is never read into memory as a photo is")
        XCTAssertEqual(onDisk, [clip.fileName])
        XCTAssertEqual(handedBack, 0)

        YapLockedCaptureIntake.takeClip = { _, file in clips.append(file.id); return true }
        await intake.importSession(at: folder)
        XCTAssertEqual(clips, [clip.id])
        XCTAssertEqual(onDisk, [])
        XCTAssertEqual(handedBack, 1)
    }

    // MARK: - Redaction

    private func line(_ text: String, y: Double, height: Double = 0.05, x: Double = 0.1, width: Double = 0.6) -> YapRedactionTarget {
        YapRedactionTarget(kind: .text, rect: YapRedactionRect(x: x, y: y, width: width, height: height), text: text)
    }

    func testABlockIsDrawnToTheLineItIsAbout() {
        let salary = line("Salary 120,000", y: 0.40), next = line("Start Monday", y: 0.50)
        let drawn = YapRedactionRect(x: 0.12, y: 0.41, width: 0.55, height: 0.045)
        let snapped = YapRedactionSnapper.snap(drawn, to: [salary, next])
        XCTAssertGreaterThanOrEqual(snapped.overlap(with: salary.rect), salary.rect.area - 1e-9, "all of the line")
        XCTAssertEqual(snapped.overlap(with: next.rect), 0, accuracy: 1e-9, "and none of the next")
        // Over nothing in particular, or far wider than the line on purpose, it stays.
        let blank = YapRedactionRect(x: 0.1, y: 0.7, width: 0.3, height: 0.1)
        XCTAssertEqual(YapRedactionSnapper.snap(blank, to: [salary, next]), blank)
        let wide = YapRedactionRect(x: 0, y: 0.2, width: 1, height: 0.6)
        let kept = YapRedactionSnapper.snap(wide, to: [salary])
        XCTAssertEqual(kept.y, wide.y, accuracy: 1e-9)
        XCTAssertEqual(kept.maxY, wide.maxY, accuracy: 1e-9)
        // A face gets room for the hair.
        let face = YapRedactionTarget(kind: .face, rect: YapRedactionRect(x: 0.4, y: 0.3, width: 0.1, height: 0.1))
        let block = YapRedactionSnapper.snap(YapRedactionRect(x: 0.41, y: 0.31, width: 0.08, height: 0.08), to: [face])
        XCTAssertLessThan(block.y, face.rect.y)
        XCTAssertGreaterThan(block.area, face.rect.area)
    }

    func testCoveredLinesLeaveTheTextWholeAndTheOthersStay() {
        let lines = [line("Launch plan", y: 0.1), line("Salary 120,000", y: 0.3), line("Ship Friday", y: 0.5)]
        let half = YapRedactionRecipe([YapRedactionRect(x: 0.5, y: 0.3, width: 0.3, height: 0.05)])
        XCTAssertEqual(YapRedactionText.visible(lines, under: half), "Launch plan\nShip Friday")
        // The edge of a block that only grazes a line leaves it.
        let graze = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0.348, width: 1, height: 0.1)])
        XCTAssertEqual(YapRedactionText.visible(lines, under: graze), "Launch plan\nSalary 120,000\nShip Friday")
        XCTAssertNil(YapRedactionText.visible(lines, under: YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 1)])))
    }

    func testARecipeIsInsideThePhotoAndItsPixelsAreRoundedOutward() throws {
        let recipe = YapRedactionRecipe([
            YapRedactionRect(x: -0.1, y: 0.9, width: 0.3, height: 0.3),
            YapRedactionRect(x: 0.5, y: 0.5, width: 0.001, height: 0.001),
            YapRedactionRect(x: .nan, y: 0, width: 1, height: 1),
            YapRedactionRect(x: 0.05, y: 0.92, width: 0.1, height: 0.05),
        ])
        XCTAssertEqual(recipe.rects.count, 1, "outside, a slip, no number, and one under another")
        let pixels = try XCTUnwrap(YapRedactionRect(x: 0.101, y: 0.101, width: 0.1, height: 0.1).pixels(width: 100, height: 100))
        XCTAssertEqual(pixels.x, 9)
        XCTAssertEqual(pixels.width, 13)
        XCTAssertNil(YapRedactionRect(x: 2, y: 2, width: 1, height: 1).pixels(width: 100, height: 100))
        XCTAssertEqual(try JSONDecoder().decode(YapRedactionRecipe.self, from: JSONEncoder().encode(recipe)), recipe)
    }

    func testARedactedPhotoIsTheOneWithBlocksEverywhereAndTheOriginalIsBehindTheLock() throws {
        let photo = moment(.slide, text: "Launch plan\nSalary 120,000")
        store.addVisualMoment(photo, jpegData: Data("original".utf8))
        store.markVisualMomentSynced(
            photo, receipt: YapMediaReceipt(artworkId: "day-2025-12-22", artworkEtag: "e1", dayCoverUpdated: true), at: now
        )
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0.3, width: 1, height: 0.1)])
        let redacted = try XCTUnwrap(store.redactVisualMoment(
            id: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: "Launch plan"
        ))
        XCTAssertEqual(store.visualMomentImageData(for: redacted), Data("blocks".utf8))
        XCTAssertEqual(store.stageVisualMoment(redacted, inTemporary: folder).flatMap { try? Data(contentsOf: $0.url) }, Data("blocks".utf8), "shared")
        XCTAssertNil(store.visualMomentImageData(filename: photo.imageFilename), "the old name leads nowhere")
        let original = try XCTUnwrap(redacted.protection?.original)
        XCTAssertEqual(files, [redacted.imageFilename, original])

        // The text under the blocks is in nothing that is written down.
        XCTAssertEqual(redacted.ocrText, "Launch plan")
        let record = try Data(contentsOf: store.containerURL.appendingPathComponent("yap.shared.visualMoments.v1.json"))
        XCTAssertFalse(String(decoding: record, as: UTF8.self).contains("Salary"))
        XCTAssertFalse(try XCTUnwrap(YapVisualCatchUp.bullet(for: redacted)).contains("Salary"))

        // The Mac gets the new version, told as one, and nothing else.
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [photo.id])
        let upload = YapMediaUploadRequest(moment: redacted, jpegData: Data("blocks".utf8))
        XCTAssertEqual(upload.isRedacted, true)
        XCTAssertEqual(upload.ocrText, "Launch plan")
        XCTAssertNotEqual(upload.id, YapSyncID.string(from: photo.uploadId))
        XCTAssertNil(YapMediaUploadRequest(moment: photo, jpegData: Data()).isRedacted)

        // The original only for an open moment, and never by its name.
        XCTAssertNil(store.unredactedImageData(of: redacted, access: YapMomentAccess()))
        XCTAssertEqual(store.unredactedImageData(of: redacted, access: open(photo.id)), Data("original".utf8))
        XCTAssertNil(store.visualMomentImageData(filename: original))
        XCTAssertNil(store.removeRedaction(id: photo.id, access: YapMomentAccess()))

        // More blocks are painted on the same original.
        let again = try XCTUnwrap(store.redactVisualMoment(id: photo.id, recipe: recipe, flattened: Data("more".utf8), visibleText: nil))
        XCTAssertEqual(again.protection?.original, original)
        XCTAssertNil(again.ocrText)
        store.pruneVisualMoments()
        XCTAssertEqual(files, [again.imageFilename, original])

        let restored = try XCTUnwrap(store.removeRedaction(id: photo.id, access: open(photo.id)))
        XCTAssertEqual(store.visualMomentImageData(for: restored), Data("original".utf8))
        XCTAssertFalse(restored.isRedacted)
        XCTAssertNil(restored.protection)
        XCTAssertEqual(files, [restored.imageFilename])
    }

    func testThePagesOtherPictureIsCoveredWithTheRest() throws {
        var board = moment(text: "Secret")
        board.page = YapVisualPage(quad: .full, otherFilename: YapVisualMoment.imageFilename(for: UUID()))
        store.addVisualMoment(board, jpegData: Data("flat".utf8), otherJPEG: Data("whole".utf8))
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        let redacted = try XCTUnwrap(store.redactVisualMoment(id: board.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil))
        XCTAssertEqual(files.filter { $0.hasSuffix(".jpg") }, [redacted.imageFilename], "no other picture without blocks")
        XCTAssertNil(store.setVisualMomentFlattened(id: board.id, false))
        let restored = try XCTUnwrap(store.removeRedaction(id: board.id, access: open(board.id)))
        XCTAssertEqual(try bytes(try XCTUnwrap(restored.page).otherFilename), Data("whole".utf8))
    }

    // MARK: - The Lock

    func testALockedMomentIsInNothingThatIsReadWithoutFaceID() throws {
        var board = moment(caption: "The offer", text: "Salary 120,000")
        board.useAsDayCover = true
        board.page = YapVisualPage(quad: .full, otherFilename: YapVisualMoment.imageFilename(for: UUID()))
        store.addVisualMoment(board, jpegData: Data("flat".utf8), otherJPEG: Data("whole".utf8))
        let locked = try XCTUnwrap(store.lockVisualMoment(id: board.id, keys: keys, now: now))

        XCTAssertTrue(locked.isLocked)
        XCTAssertEqual(store.loadVisualMoments(), [locked], "read back as it was written")
        XCTAssertNil(locked.caption)
        XCTAssertNil(locked.ocrText)
        XCTAssertFalse(locked.hasText)
        XCTAssertFalse(locked.useAsDayCover)
        XCTAssertFalse(locked.goesToMac)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        XCTAssertNil(YapVisualCatchUp.bullet(for: locked))
        // Whoever draws it by its name, or by the name it had, finds nothing.
        XCTAssertNil(store.visualMomentImageData(for: locked))
        XCTAssertNil(store.visualMomentImageData(for: board))
        XCTAssertFalse(store.hasVisualMomentImage(filename: locked.imageFilename))
        XCTAssertNil(store.stageVisualMoment(locked, inTemporary: folder))
        XCTAssertTrue(files.allSatisfy { $0.hasSuffix(".sealed") }, "\(files)")
        XCTAssertNotEqual(locked.imageFilename, board.imageFilename)
        // Its words are not in the clear in anything Yap wrote.
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: store.containerURL, includingPropertiesForKeys: nil))
        where !url.hasDirectoryPath {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(text.contains("Salary") || text.contains("The offer"), url.lastPathComponent)
        }
        XCTAssertNil(store.lockVisualMoment(id: board.id, keys: keys), "once")
        store.pruneVisualMoments()
        XCTAssertEqual(files.count, 3, "photo, other picture and words are kept")
    }

    func testOnlyAnOpenMomentGivesItsPictureAndItsWords() throws {
        let photo = moment(caption: "The offer", text: "Salary")
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let locked = try XCTUnwrap(store.lockVisualMoment(id: photo.id, keys: keys))
        let other = open(UUID())
        for access in [YapMomentAccess(), other] {
            XCTAssertNil(store.visualMomentImageData(for: locked, access: access))
            XCTAssertEqual(store.words(of: locked, access: access, keys: keys), YapSealedWords())
            XCTAssertNil(store.stageVisualMoment(locked, access: access, inTemporary: folder))
            XCTAssertNil(store.unlockVisualMoment(id: photo.id, access: access, keys: keys))
        }
        let access = open(photo.id)
        XCTAssertEqual(store.visualMomentImageData(for: locked, access: access), Data("photo".utf8))
        XCTAssertEqual(store.words(of: locked, access: access, keys: keys), YapSealedWords(caption: "The offer", ocrText: "Salary"))
        let staged = try XCTUnwrap(store.stageVisualMoment(locked, access: access, inTemporary: folder))
        XCTAssertEqual(staged.url.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: staged.url), Data("photo".utf8))
        staged.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.url.path))

        let back = try XCTUnwrap(store.unlockVisualMoment(id: photo.id, access: access, keys: keys))
        XCTAssertEqual(back.caption, "The offer")
        XCTAssertEqual(back.ocrText, "Salary")
        XCTAssertNil(back.protection)
        XCTAssertEqual(store.visualMomentImageData(for: back), Data("photo".utf8))
        XCTAssertEqual(files, [back.imageFilename])
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [photo.id], "and it may go to the Mac again")
        XCTAssertNotEqual(back.uploadId, photo.uploadId)
    }

    func testClosingAMomentSaysWhatToLetGoOf() {
        let a = UUID(), b = UUID()
        var access = YapMomentAccess()
        access.grant(a)
        access.grant(b)
        XCTAssertEqual(access.close(a), [a])
        XCTAssertEqual(access.close(a), [], "once")
        XCTAssertEqual(access.closeAll(), [b])
        XCTAssertEqual(access, YapMomentAccess())
        var locked = moment()
        XCTAssertTrue(access.allows(locked))
        locked.protection = YapVisualProtection(isLocked: true)
        XCTAssertFalse(access.allows(locked))
        // The decoded picture is dropped by the name it had, which the record no longer has.
        let before = moment()
        var after = before
        after.imageFilename = YapVisualMoment.imageFilename(for: UUID())
        XCTAssertEqual(YapVisualMoment.imageFilenames(removedFrom: [before], in: [after]), [before.imageFilename])
    }

    func testALockThatCannotBeMadeChangesNothing() throws {
        let photo = moment(caption: "Kept")
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        XCTAssertNil(store.lockVisualMoment(id: photo.id, keys: Keys(stored: nil)), "no key, no lock")
        XCTAssertEqual(store.loadVisualMoments(), [photo])
        XCTAssertEqual(files, [photo.imageFilename])
        // Its file is gone: there is nothing to lock.
        try FileManager.default.removeItem(at: store.visualMomentsDirectory.appendingPathComponent(photo.imageFilename))
        XCTAssertNil(store.lockVisualMoment(id: photo.id, keys: keys))
        XCTAssertEqual(store.loadVisualMoments(), [photo])
        XCTAssertEqual(files, [])
    }

    func testTheKeyIsLostAndThePhotoIsNot() throws {
        let photo = moment(caption: "Gone")
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        store.lockVisualMoment(id: photo.id, keys: keys)
        let back = try XCTUnwrap(store.unlockVisualMoment(id: photo.id, access: open(photo.id), keys: Keys()))
        XCTAssertNil(back.caption)
        XCTAssertEqual(store.visualMomentImageData(for: back), Data("photo".utf8))
    }

    func testWordsThatComeLateGoWhereTheOthersAre() throws {
        let photo = moment(caption: "The offer")
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        store.lockVisualMoment(id: photo.id, keys: keys)
        // Straight into the record they are dropped, whoever writes them.
        let written = store.updateVisualMoment(id: photo.id) { $0.ocrText = "Salary"; $0.useAsDayCover = true }
        XCTAssertNil(written?.ocrText)
        XCTAssertEqual(written?.useAsDayCover, false)
        XCTAssertTrue(store.amendSealedWords(of: photo.id, keys: keys) { $0.ocrText = "Salary" })
        let locked = try XCTUnwrap(store.loadVisualMoments().first)
        XCTAssertNil(locked.ocrText)
        XCTAssertEqual(
            store.words(of: locked, access: open(photo.id), keys: keys), YapSealedWords(caption: "The offer", ocrText: "Salary")
        )
        XCTAssertEqual(files.count, 2, "the words before are gone")
    }

    func testAClipIsLockedWithItsPosterAndCountsAsAClipStill() throws {
        let id = UUID()
        var clip = YapVisualMoment(id: id, capturedAt: now, kind: .ambientPhoto)
        clip.video = YapVisualVideo(filename: YapVisualVideo.filename(for: id), durationSeconds: 4, byteCount: 5)
        let movie = folder.appendingPathComponent("movie.mov")
        try Data("movie".utf8).write(to: movie)
        XCTAssertTrue(store.addVisualMoment(clip, posterJPEG: Data("poster".utf8), movieAt: movie))
        let locked = try XCTUnwrap(store.lockVisualMoment(id: id, keys: keys))
        XCTAssertTrue(locked.isVideo)
        XCTAssertTrue(files.allSatisfy { $0.hasSuffix(".sealed") })
        let staged = try XCTUnwrap(store.stageVisualMoment(locked, access: open(id), inTemporary: folder))
        XCTAssertEqual(staged.url.pathExtension, "mov")
        XCTAssertEqual(try Data(contentsOf: staged.url), Data("movie".utf8))
        XCTAssertEqual(store.pruneVisualMoments(maxVideoBytes: 4), [id], "a locked clip takes the room of a clip")
        XCTAssertEqual(files, [])
    }

    func testARedactedPhotoCanBeLockedAndComesBackWithItsBlocks() throws {
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("original".utf8))
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        store.redactVisualMoment(id: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil)
        let locked = try XCTUnwrap(store.lockVisualMoment(id: photo.id, keys: keys))
        XCTAssertEqual(store.visualMomentImageData(for: locked, access: open(photo.id)), Data("blocks".utf8))
        let back = try XCTUnwrap(store.unlockVisualMoment(id: photo.id, access: open(photo.id), keys: keys))
        XCTAssertEqual(back.redaction, recipe)
        XCTAssertEqual(store.visualMomentImageData(for: back), Data("blocks".utf8))
        XCTAssertEqual(store.unredactedImageData(of: back, access: open(photo.id)), Data("original".utf8))
    }

    func testALockThatCannotBeReadIsALock() throws {
        let base = String(decoding: try JSONEncoder().encode(moment(text: "x")), as: UTF8.self).dropLast()
        for odd in [#","protection":7}"#, #","protection":{}}"#, #","protection":{"isLocked":"no","photo":"../../x"}}"#] {
            let read = try JSONDecoder().decode(YapVisualMoment.self, from: Data((base + odd).utf8))
            XCTAssertTrue(read.isLocked, odd)
            XCTAssertNil(read.protection?.photo)
        }
        XCTAssertFalse(try JSONDecoder().decode(YapVisualMoment.self, from: Data((base + "}").utf8)).isLocked)
        XCTAssertTrue(YapVisualProtection.isValidFilename(YapVisualProtection.newFilename()))
        XCTAssertFalse(YapVisualProtection.isValidFilename("../../../../../../../../etc/passwd000.sealed"))
    }

    func testTheMacsCoverOfALockedPhotoIsNotShown() throws {
        let day = YapVibesDates.dayKey(for: now, calendar: .current)
        var photo = moment(.dayCover)
        photo.useAsDayCover = true
        photo.macReceipt = YapMediaReceipt(artworkId: "day-\(day)", artworkEtag: "\"e1\"", dayCoverUpdated: true)
        var entry = YapVibesDay(date: day, title: "Today")
        entry.artworkId = "day-\(day)"
        entry.artworkEtag = "\"e1\""
        var snapshot = YapVibesSnapshot(generatedAt: YapMediaTimestamp.string(from: now))
        snapshot.days = [entry]
        func artwork(_ moment: YapVisualMoment) -> String? {
            YapLocalVibesBuilder.applyingDayCovers(to: snapshot, moments: [moment], privacyLockEnabled: false, now: now)
                .days.first { $0.date == day }?.artworkId
        }
        photo.useAsDayCover = false
        XCTAssertNotNil(artwork(photo))
        photo.protection = YapVisualProtection(isLocked: true)
        XCTAssertNil(artwork(photo))
        photo.protection = nil
        photo.redaction = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 1)])
        XCTAssertNil(artwork(photo), "until the Mac has the one with blocks")
        photo.syncedToMacAt = now
        XCTAssertNotNil(artwork(photo))
    }

    // MARK: - Said Around This

    private func turn(_ offset: TimeInterval, _ text: String, session: UUID? = nil) -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: "Maya", text: text, timestamp: now.addingTimeInterval(offset), sessionId: session)
    }

    func testAPhotoHasWhatWasSaidHalfAMinuteEitherSideOfIt() throws {
        var twice = turn(1, "heard by the Mac as well")
        twice.duplicateOfTurnID = UUID()
        let turns = [turn(31, "too late"), turn(12, "after"), turn(-4, "closest"), turn(-30, "just in"), turn(-31, "too early"), twice, turn(2, "  ")]
        let around = try XCTUnwrap(YapMomentTranscript.around(moment(caption: "Mine"), turns: turns, privacyLockEnabled: false))
        XCTAssertEqual(around.lines.map(\.text), ["just in", "closest", "after"])
        XCTAssertEqual(around.lines.first { $0.id == around.focusedID }?.text, "closest")
        XCTAssertEqual(around.lines.map(\.offset), [-30, -4, 12])
        XCTAssertTrue(around.markers.isEmpty)
        XCTAssertNil(around.seekTime(for: around.lines[0]))
        XCTAssertFalse(around.lines.contains { $0.text.contains("Mine") }, "the caption is not something that was heard")
    }

    func testNothingIsSaidUnderALockOrWhenNothingWas() throws {
        let turns = [turn(0, "secret")]
        var photo = moment()
        XCTAssertNil(YapMomentTranscript.around(photo, turns: turns, privacyLockEnabled: true))
        XCTAssertNil(YapMomentTranscript.around(photo, turns: [turn(90, "later")], privacyLockEnabled: false))
        photo.protection = YapVisualProtection(isLocked: true)
        XCTAssertNil(YapMomentTranscript.around(photo, turns: turns, privacyLockEnabled: false))
        XCTAssertNotNil(YapMomentTranscript.around(photo, turns: turns, privacyLockEnabled: false, isUnlocked: true))
        XCTAssertNil(YapMomentTranscript.around(photo, turns: turns, privacyLockEnabled: true, isUnlocked: true))
    }

    func testASilentClipBorrowsTheMeetingsWordsByTheClock() throws {
        let meeting = UUID()
        var clip = YapVisualMoment(capturedAt: now, kind: .ambientPhoto, meetingId: meeting)
        clip.video = YapVisualVideo(filename: YapVisualVideo.filename(for: clip.id), durationSeconds: 20, hasAudio: false)
        let turns = [
            turn(-10, "Before it.", session: meeting), turn(2, "Here is the plan. We ship on Friday.", session: meeting),
            turn(9, "Fine by me.", session: meeting), turn(5, "from the radio"), turn(25, "After it.", session: meeting),
        ]
        let around = try XCTUnwrap(YapMomentTranscript.around(clip, turns: turns, privacyLockEnabled: false))
        XCTAssertEqual(around.meetingId, meeting)
        XCTAssertEqual(around.lines.map(\.text), ["Before it.", "Here is the plan.", "We ship on Friday.", "Fine by me.", "After it."])
        func said(_ seconds: Double) -> String? {
            around.lines.first { $0.id == around.activeID(at: seconds) }?.text
        }
        XCTAssertEqual(said(0), "Before it.")
        XCTAssertEqual(said(2.1), "Here is the plan.")
        XCTAssertEqual(said(4.5), "We ship on Friday.")
        XCTAssertEqual(said(9), "Fine by me.")
        XCTAssertEqual(around.markers.count, 3, "what was said before and after the clip is no place in it")
        XCTAssertEqual(try XCTUnwrap(around.seekTime(for: around.lines[1])), 2, accuracy: 0.001)
        XCTAssertNil(around.seekTime(for: around.lines[0]))
        XCTAssertNil(around.seekTime(for: around.lines[4]))
        // With nothing from the meeting nearby, whatever was heard.
        let ambient = try XCTUnwrap(YapMomentTranscript.around(clip, turns: [turn(5, "from the radio")], privacyLockEnabled: false))
        XCTAssertNil(ambient.meetingId)
    }

    // MARK: - Zoom

    func testADoubleTapGoesToTheBlockOfTextUnderIt() throws {
        let lines = [
            YapRedactionRect(x: 0.1, y: 0.10, width: 0.3, height: 0.04), YapRedactionRect(x: 0.1, y: 0.15, width: 0.4, height: 0.04),
            YapRedactionRect(x: 0.1, y: 0.60, width: 0.3, height: 0.04),
        ]
        let block = try XCTUnwrap(YapViewerZoom.block(at: YapPagePoint(x: 0.2, y: 0.12), lines: lines))
        XCTAssertEqual(block.x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(block.width, 0.4, accuracy: 1e-9)
        XCTAssertEqual(block.maxY, 0.19, accuracy: 1e-9, "both lines, and not the one far below")
        XCTAssertEqual(YapViewerZoom.scale(for: block, fittedWidth: 1), 0.94 / 0.4, accuracy: 1e-9)
        XCTAssertNil(YapViewerZoom.block(at: YapPagePoint(x: 0.8, y: 0.8), lines: lines))
        let wide = YapRedactionRect(x: 0, y: 0, width: 0.95, height: 0.1)
        XCTAssertEqual(YapViewerZoom.scale(for: wide, fittedWidth: 1), YapViewerZoom.plainScale, "a tap still does something")
        let tiny = YapRedactionRect(x: 0, y: 0, width: 0.01, height: 0.01)
        XCTAssertEqual(YapViewerZoom.scale(for: tiny, fittedWidth: 1), YapViewerZoom.maximumScale)
    }
}

/// How the app is put together around the models above, read off its source: what cannot be run
/// without a camera, Face ID or a Mac.
final class YapVisualCaptureSurfacesWiringTests: XCTestCase {
    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The file without its comments.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(_ code: String, _ opening: String, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), "\(opening) is missing", line: line)
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex, depth > 0 {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            index = code.index(after: index)
        }
        return String(code[start.lowerBound..<index])
    }

    private func assertInOrder(_ parts: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                XCTFail("\(part) is missing, or comes too early", line: line)
                return
            }
            from = found.upperBound
        }
    }

    func testThereIsNoModeToChooseAndTheHardwareButtonsAreOnlyAShutter() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let decks = try code("Yap/Views/YapCameraDecks.swift")
        for gone in ["YapCameraMode", "setMedia", "camera_media_", "camera_mode_", "sessionPreset = .photo"] {
            XCTAssertFalse(camera.contains(gone) || decks.contains(gone), gone)
        }
        XCTAssertTrue(decks.contains("camera_surface_"))
        // Only while nothing is over the viewfinder, and off again as anything comes up.
        let clear = try block(camera, "private var isViewfinderClear: Bool {")
        for part in ["viewing == nil", "!isScanningPages", "surface == .capture", "scenePhase == .active"] {
            XCTAssertTrue(clear.contains(part), part)
        }
        XCTAssertTrue(camera.contains("isShutterEnabled: isViewfinderClear"))
        XCTAssertTrue(camera.contains("?.isEnabled = isShutterEnabled"))
        XCTAssertTrue(try block(camera, ".onChange(of: isViewfinderClear) { _, isClear in").contains("shutter(.cancelled)"))
        // One handler for both kinds of press: none of them is a mode switch.
        XCTAssertFalse(camera.contains("secondary:"))
    }

    func testTheViewfinderBlinksOnceTheCameraHasTakenThePhotoOn() throws {
        for path in ["Yap/Views/YapCameraCaptureView.swift", "YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"] {
            XCTAssertTrue(try code(path).contains("willBeginCaptureFor resolvedSettings"), path)
        }
        let shoot = try block(try code("Yap/Views/YapCameraCaptureView.swift"), "private func shoot() {")
        assertInOrder(["camera.capturePhoto {", "YapHaptics.light()", "shutterFlash = true", "} _: { data in"], in: shoot)
    }

    func testAHoldSetsNothingUpAndAMeetingsMicrophoneIsNeverTouched() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let start = try block(camera, "func startRecording(_ completion: @escaping (YapRecordedClip?) -> Void) {")
        for setUp in ["beginConfiguration", "addOutput", "sessionPreset", "attach("] {
            XCTAssertFalse(start.contains(setUp), setUp)
        }
        XCTAssertTrue(try block(camera, "private func connect(_ device: AVCaptureDevice) -> State? {").contains("clips.attach(to: session, track: sessionTrack)"))
        XCTAssertTrue(camera.contains("@AppStorage(\"yap.camera.clipSound\") private var wantsClipSound = false"))
        let locked = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        for text in [camera, locked] {
            XCTAssertFalse(text.contains("AVAudioSession"))
            XCTAssertFalse(text.contains(".audio"))
        }
        XCTAssertTrue(locked.contains("mic.slash.fill"))
        XCTAssertTrue(locked.contains("Saved · opens after unlock"))
    }

    func testThePhotoWaitsForItsPillBeforeTheMacAndPhotos() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let capture = try block(service, "        undoFor: TimeInterval? = nil\n    ) async -> YapVisualMoment? {")
        // Held before it is in the store, where a pass that is running would find it.
        assertInOrder(["holdCapture(moment.id, for: undoFor)", "store.addVisualMoment(", "if !hold.isHeld(moment.id) {", "saveToPhotos("], in: capture)
        let release = try block(service, "func releaseCapture(_ id: UUID) {")
        // As it is by then, and not as it was taken.
        assertInOrder(["hold.release(id)", "!current.isLocked", "store.visualMomentImageData(for: current)", "saveToPhotos(", "uploadPendingSoon("], in: release)

        let sync = try code("Yap/Services/YapVisualMediaSync.swift")
        XCTAssertEqual(sync.components(separatedBy: "store.pendingVisualMoments()").count - 1, 1, "asked in one place")
        XCTAssertTrue(try block(sync, "private func sendable() -> [YapVisualMoment] {").contains("captureHold().sendable(store.pendingVisualMoments(), waitingRemovals: waiting)"))
    }

    func testLockingLetsGoOfEverythingAtOnceAndTakesItBackFromTheMac() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        assertInOrder([
            "YapMomentAuthenticator.isAvailable", "store.lockVisualMoment(", "access.close(", "cancelPhotoSave(",
            "images.forget(filename: current.imageFilename)", "mediaSync.deleteRemote(moment: current)", "mediaSync.callBack(", "reload()",
        ], in: try block(service, "func lock(_ moment: YapVisualMoment) -> Bool {"))
        XCTAssertTrue(try block(service, "func openLocked(_ moment: YapVisualMoment, reason: String = \"Open this locked moment.\") async -> Bool {")
            .contains("guard await YapMomentAuthenticator.authenticate(reason) else { return false }"))
        XCTAssertEqual(service.components(separatedBy: "access.grant(").count - 1, 1, "Face ID is the only way in")
        // Off the screen, and under Privacy Lock, none stays open.
        assertInOrder(["UIApplication.didEnterBackgroundNotification", "self.closeLockedMoments()"], in: service)

        let page = try code("Yap/Views/YapVisualMomentViews.swift")
        let evict = try block(page, "private func evict() {")
        for part in ["player?.pause()", "player = nil", "dropStagedCopy()", "image = nil", "letGoOfWords()"] {
            XCTAssertTrue(evict.contains(part), part)
        }
        XCTAssertTrue(try block(page, ".onChange(of: isOpen) { _, isOpen in").contains("evict()"))
        let locked = try block(try code("Yap/Views/YapMomentViewer.swift"), "struct YapLockedMomentView: View {")
        XCTAssertFalse(locked.contains("blur"))
        XCTAssertFalse(locked.contains("Image(uiImage"))
        for path in ["Yap/Views/YapMomentViewer.swift", "Yap/Views/YapVisualMomentViews.swift", "Yap/Services/YapMomentAuthenticator.swift"] {
            XCTAssertFalse(try code(path).lowercased().contains("encrypt"), "\(path) promises more than the lock is")
        }
    }

    func testBlocksArePaintedSolidAndTheMosaicIsOnlyOnScreen() throws {
        let vision = try code("Yap/Services/YapPageVision.swift")
        let paint = try block(vision, "static func paint(_ recipe: YapRedactionRecipe, on image: CGImage) -> CGImage? {")
        XCTAssertTrue(paint.contains("CGColor(red: 0, green: 0, blue: 0, alpha: 1)"))
        XCTAssertTrue(paint.contains("setBlendMode(.copy)"))
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        XCTAssertFalse(service.contains("mosaic"))
        let redact = try block(service, "func redact(_ moment: YapVisualMoment, with recipe: YapRedactionRecipe) async -> Bool {")
        assertInOrder(["YapPageVision.paint(", "YapRedactionText.visible(", "store.redactVisualMoment(", "mediaSync.deleteRemote(moment: current)"], in: redact)
        XCTAssertTrue(try code("Yap/Views/YapVisualMomentViews.swift").contains("isLiveTextEnabled: redacting == nil"))
    }

    func testNothingClaimsToTypeIntoAnotherApp() throws {
        for path in ["Yap/Views/YapScanSurfaceView.swift", "Yap/Views/YapVisualMomentViews.swift", "Yap/Views/YapMomentViewer.swift"] {
            let text = try code(path)
            XCTAssertFalse(text.contains("Inserted") || text.contains("\"Insert"), path)
        }
        let scan = try code("Yap/Views/YapScanSurfaceView.swift")
        XCTAssertTrue(scan.contains("YapIncomingChipPayload.confirmation"))
        // Nothing on Scan is kept but by its one button.
        XCTAssertFalse(scan.contains("visual.capture("))
        XCTAssertTrue(scan.contains("recognizedDataTypes: [.text(), .barcode()]"))
        XCTAssertTrue(scan.contains("DataScannerViewController.isSupported"))
        XCTAssertTrue(scan.contains("DataScannerViewController.isAvailable"))
    }

    func testTheNewFilesAreTheAppsAloneAndTheExtensionsLinkNoCameraFramework() throws {
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        for file in ["YapPageVision", "YapMomentAuthenticator", "YapMomentViewer", "YapScanSurfaceView", "YapScanTextIntent"] {
            // Defined once, and compiled into one target.
            XCTAssertEqual(project.components(separatedBy: "/* \(file).swift in Sources */").count - 1, 2, file)
        }
        // What every extension links is Foundation's.
        let folder = ios.appendingPathComponent("YapCore/Sources/YapCore/VisualCapture")
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let imports = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
                .components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertTrue(Set(imports).isSubset(of: ["import Foundation", "import CryptoKit", "import Security"]), "\(name): \(imports)")
        }
        let locked = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        for framework in ["VisionKit", "Vision", "CoreML", "ARKit", "YapVision", "LocalAuthentication"] {
            XCTAssertFalse(locked.contains("import \(framework)\n"), framework)
        }
    }
}
